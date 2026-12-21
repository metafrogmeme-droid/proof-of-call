import {
  assertFeedFresh,
  callIdToLabel,
  computeCommitment,
  contractFeedReader,
  feedFor,
  formatTimestamp,
  labelToCallId,
  proofOfCallAbi,
  randomSalt,
  revealByFor,
  StaleFeedError,
  type Asset,
  type Direction,
} from '@proof-of-call/core';
import { encodeFunctionData, getAddress, type Hex } from 'viem';
import type { Ctx } from '../context.js';
import { readCall, readDefaults } from '../reads.js';
import type { PublisherConfig } from './config.js';
import { describeError, type Logger } from './log.js';
import { expectSealed, TxUnconfirmedError, type NonceQueue } from './nonceQueue.js';
import type { OpeningStore, StoredOpening } from './openingStore.js';

/**
 * Unattended sealing for a strategy's sealer service, built so that a seal can never again drift from the records:
 *
 *  1. stale-feed guard: no seal when the feed's latest round is older than `maxFeedAge` (30 min by default);
 *  2. the opening is written to the encrypted store before anything is sent;
 *  3. the transaction goes through the sealer EOA's nonce queue;
 *  4. the call only counts as sealed once the receipt carries the matching Sealed event. Otherwise this throws, the
 *     opening stays `prepared`, and the daily reconciliation reports it as a ghost if the seal never lands.
 *
 * Nothing about the asset or the direction is logged: they stay secret until the reveal.
 */
export interface SealDeps {
  ctx: Ctx;
  strategy: PublisherConfig;
  store: OpeningStore;
  /** The nonce queue of the strategy's own sealer EOA. */
  queue: NonceQueue;
  log: Logger;
  wallNow: () => bigint;
}

export interface KeeperSealOptions {
  asset: Asset;
  direction: Direction;
  /** seconds */
  horizon: bigint;
  /** e.g. "S3-0012"; omit to take the strategy's next free number. */
  label?: string | undefined;
  /** seconds after target + maxGap */
  revealWindow: bigint;
  /** seconds */
  maxFeedAge: bigint;
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

async function nextLabel(deps: SealDeps): Promise<{ label: string; callId: Hex }> {
  const { ctx, strategy, store } = deps;
  const numbered = new RegExp(`^${escapeRegExp(strategy.prefix)}-(\\d+)$`);
  let n = 1;
  for (const key of store.keys()) {
    if (key.chainId !== ctx.network.chainId || getAddress(key.publisher) !== getAddress(strategy.address)) continue;
    const m = numbered.exec(callIdToLabel(key.callId) ?? '');
    if (m?.[1]) n = Math.max(n, Number(m[1]) + 1);
  }
  for (let tries = 0; tries < 1000; tries++, n++) {
    const label = `${strategy.prefix}-${String(n).padStart(4, '0')}`;
    const callId = labelToCallId(label);
    const key = { chainId: ctx.network.chainId, contract: ctx.contract, publisher: strategy.address, callId };
    if (!store.has(key) && (await readCall(ctx, strategy.address, callId)).sealedAt === 0n) return { label, callId };
  }
  throw new Error(`could not find a free ${strategy.prefix} label`);
}

export async function sealCall(deps: SealDeps, o: KeeperSealOptions): Promise<StoredOpening> {
  const { ctx, strategy, store, queue, log } = deps;
  const { network } = ctx;
  const publisher = getAddress(strategy.address);
  if (getAddress(queue.address) !== publisher) {
    throw new Error(`the sealer of ${strategy.name} is ${publisher}, but the signer is ${queue.address}`);
  }
  if (!network.feedsVerified) throw new Error(`the ${network.name} feed addresses are not verified; refusing to seal`);
  const feed = feedFor(network, o.asset);

  const [head, defaults] = await Promise.all([ctx.client.getBlock({ blockTag: 'latest' }), readDefaults(ctx)]);
  const chainNow = head.timestamp;
  const wall = deps.wallNow();
  try {
    // Judged against the later clock, so that an RPC serving an old head cannot make an old round look fresh.
    await assertFeedFresh(
      contractFeedReader(ctx.client, feed.address),
      wall > chainNow ? wall : chainNow,
      o.maxFeedAge,
    );
  } catch (err) {
    if (err instanceof StaleFeedError) {
      // The reason names no feed: which asset a strategy wanted to seal stays private.
      log.warn('seal_skipped_stale_feed', { strategy: strategy.name, reason: err.freshness.reason });
    }
    throw err;
  }
  const allowed = await ctx.client.readContract({
    address: ctx.contract,
    abi: proofOfCallAbi,
    functionName: 'isFeedAllowedAt',
    args: [feed.address, chainNow],
  });
  if (!allowed) throw new Error(`${feed.pair} (${feed.address}) is not on the ProofOfCall allowlist`);

  let label: string;
  let callId: Hex;
  if (o.label !== undefined) {
    if (!new RegExp(`^${escapeRegExp(strategy.prefix)}-\\d{1,12}$`).test(o.label)) {
      throw new Error(`${strategy.name} seals under ${strategy.prefix}-<number>, not "${o.label}"`);
    }
    label = o.label;
    callId = labelToCallId(label);
    if (store.has({ chainId: network.chainId, contract: ctx.contract, publisher, callId }))
      throw new Error(`call ${label} is already in the opening store`);
    if ((await readCall(ctx, publisher, callId)).sealedAt !== 0n)
      throw new Error(`call ${label} is already sealed on chain`);
  } else {
    ({ label, callId } = await nextLabel(deps));
  }

  const salt = randomSalt();
  const commitment = computeCommitment({
    chainId: network.chainId,
    contract: ctx.contract,
    publisher,
    callId,
    feed: feed.address,
    direction: o.direction,
    salt,
  });
  const revealBy = revealByFor(chainNow, o.horizon, defaults.maxGap, o.revealWindow);
  const args = [callId, commitment, o.horizon, revealBy] as const;
  await ctx.client.simulateContract({
    address: ctx.contract,
    abi: proofOfCallAbi,
    functionName: 'seal',
    args,
    account: publisher,
  });

  const prepared: StoredOpening = {
    chainId: network.chainId,
    contract: ctx.contract,
    publisher,
    callId,
    feed: feed.address,
    direction: o.direction,
    salt,
    label,
    commitment,
    horizon: o.horizon.toString(),
    revealBy: revealBy.toString(),
    createdAt: new Date(Number(wall) * 1000).toISOString(),
    state: 'prepared',
  };
  store.put(prepared); // on disk, encrypted, before anything is sent

  let sent;
  try {
    sent = await queue.send(
      {
        chainId: network.chainId,
        to: ctx.contract,
        data: encodeFunctionData({ abi: proofOfCallAbi, functionName: 'seal', args }),
      },
      expectSealed(ctx.contract, publisher, callId, commitment),
    );
  } catch (err) {
    if (err instanceof TxUnconfirmedError) store.put({ ...prepared, sealTx: err.hash });
    log.error('seal_not_confirmed', { strategy: strategy.name, label, callId, error: describeError(err) });
    throw new Error(
      `${label} is NOT sealed (${describeError(err)}). Do not record it as a live call; its opening stays in the store and reconciliation will report it.`,
      { cause: err },
    );
  }

  const sealed: StoredOpening = {
    ...prepared,
    state: 'sealed',
    sealTx: sent.hash,
    sealedAt: sent.result.sealedAt.toString(),
  };
  store.put(sealed);
  log.info('sealed', {
    strategy: strategy.name,
    label,
    callId,
    tx: sent.hash,
    sealedAt: formatTimestamp(sent.result.sealedAt),
    target: formatTimestamp(sent.result.sealedAt + o.horizon),
    revealBy: formatTimestamp(sent.result.revealBy),
  });
  return sealed;
}
