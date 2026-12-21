import {
  buildIndex,
  callIdToLabel,
  callKey,
  callPhase,
  callsOf,
  computeCommitment,
  contractFeedReader,
  findProofRound,
  formatDuration,
  formatTimestamp,
  outcomeName,
  proofOfCallAbi,
  syncEvents,
  targetTime,
  voidReasonName,
  type OnchainCall,
  type OutcomeName,
  type SnapshotStore,
} from '@proof-of-call/core';
import { encodeFunctionData, formatEther, type Address, type Hex } from 'viem';
import type { Ctx } from '../context.js';
import { readCall } from '../reads.js';
import { escalationFor, type AlertInput, type Alerter } from './alerts.js';
import type { KeeperConfig, PublisherConfig } from './config.js';
import { describeError, type Logger } from './log.js';
import {
  expectExpired,
  expectRevealed,
  TxUnconfirmedError,
  TxVerificationError,
  type NonceQueue,
} from './nonceQueue.js';
import { OpeningUnreadableError, type OpeningStore } from './openingStore.js';

/**
 * One keeper cycle: find the open calls of the configured publishers, reveal the ones that are due, escalate the ones
 * that stay unrevealed as their deadline approaches, and expire the ones that are past it.
 *
 * The cycle is stateless and idempotent. What is open is decided by the chain (getCall), never by the opening
 * store's bookkeeping; every transaction is dry-run with eth_call first and only sent when the dry run succeeds; a
 * failure on one call never stops the others. Run it again five minutes later and it picks up where the chain is.
 */
export interface KeeperDeps {
  ctx: Ctx;
  config: KeeperConfig;
  /** Opening store per publisher, keyed by the lower-case publisher address. */
  stores: ReadonlyMap<string, OpeningStore>;
  /** null: observe only (`--dry-run`). Dry runs still happen; nothing is sent. */
  queue: NonceQueue | null;
  alerter: Alerter;
  log: Logger;
  /** Event cache of the read layer (the state directory), or null to scan from the deploy block every cycle. */
  cache: SnapshotStore | null;
  /** This machine's clock in unix seconds. */
  wallNow: () => bigint;
}

export type CallAction =
  | 'not_due'
  | 'revealed'
  | 'would_reveal'
  | 'waiting_for_round'
  | 'opening_missing'
  | 'opening_unreadable'
  | 'opening_mismatch'
  | 'dry_run_failed'
  | 'sender_blocked'
  | 'tx_unconfirmed'
  | 'tx_failed'
  | 'settled_elsewhere'
  | 'expired'
  | 'would_expire'
  | 'error';

export interface CallResult {
  strategy: string;
  publisher: Address;
  callId: Hex;
  label: string | null;
  phase: 'waiting' | 'revealable' | 'expirable';
  action: CallAction;
  target: bigint;
  revealBy: bigint;
  outcome?: OutcomeName;
  voidReason?: string;
  tx?: Hex;
  reason?: string;
}

export interface CycleReport {
  chainNow: bigint;
  headBlock: bigint;
  dryRun: boolean;
  results: CallResult[];
  counts: Partial<Record<CallAction, number>>;
  /** Why nothing was sent this cycle, when that is the case. */
  senderBlocked: string | null;
  alerts: number;
}

interface Candidate {
  strategy: PublisherConfig;
  callId: Hex;
  label: string | null;
  call: OnchainCall;
}

/** Shared by one cycle: once the sender is known to be stuck, nothing more is sent behind it. */
interface Cycle {
  deps: KeeperDeps;
  chainNow: bigint;
  /** The later of chain time and this machine's clock: deadlines are judged pessimistically. */
  alertNow: bigint;
  senderBlocked: string | null;
}

const HOUR = 3600n;
const name = (c: Candidate) => c.label ?? c.callId;
const incident = (code: string, c: Candidate) => `${code}:${callKey(c.strategy.address, c.callId)}`;

function storeOf(deps: KeeperDeps, strategy: PublisherConfig): OpeningStore {
  const store = deps.stores.get(strategy.address.toLowerCase());
  if (!store) throw new Error(`no opening store for ${strategy.name}`);
  return store;
}

function openingKey(deps: KeeperDeps, c: Candidate) {
  return {
    chainId: deps.ctx.network.chainId,
    contract: deps.ctx.contract,
    publisher: c.strategy.address,
    callId: c.callId,
  };
}

function callFields(
  c: Candidate,
  now: bigint,
): Pick<AlertInput, 'strategy' | 'publisher' | 'callId' | 'label'> & {
  revealBy: string;
  secondsLeft: number;
} {
  return {
    strategy: c.strategy.name,
    publisher: c.strategy.address,
    callId: c.callId,
    label: c.label,
    revealBy: formatTimestamp(c.call.revealBy),
    secondsLeft: Number(c.call.revealBy - now),
  };
}

function resultOf(c: Candidate, phase: CallResult['phase'], action: CallAction, more: Partial<CallResult> = {}) {
  const result: CallResult = {
    strategy: c.strategy.name,
    publisher: c.strategy.address,
    callId: c.callId,
    label: c.label,
    phase,
    action,
    target: targetTime(c.call),
    revealBy: c.call.revealBy,
    ...more,
  };
  return result;
}

/** Open calls come from two sides: Sealed events without a settlement, and openings the store holds. */
async function findCandidates(deps: KeeperDeps): Promise<{ candidates: Candidate[]; headBlock: bigint }> {
  const { ctx, config, log } = deps;
  const sync = await syncEvents(ctx.client, ctx.network, deps.cache);
  const index = buildIndex(sync.events);
  for (const anomaly of index.anomalies) log.warn('event_anomaly', { anomaly });

  const found = new Map<string, { strategy: PublisherConfig; callId: Hex }>();
  for (const strategy of config.publishers) {
    const records = callsOf(index, strategy.address);
    const settled = new Set<string>();
    for (const r of records) {
      if (r.revealed || r.expired) settled.add(r.key);
      else found.set(r.key, { strategy, callId: r.callId });
    }
    // The store is a second source: a call whose Sealed event the RPC failed to return is still found here.
    for (const key of storeOf(deps, strategy).keys()) {
      if (
        key.chainId !== ctx.network.chainId ||
        key.contract.toLowerCase() !== ctx.contract.toLowerCase() ||
        key.publisher.toLowerCase() !== strategy.address.toLowerCase()
      ) {
        continue;
      }
      const k = callKey(key.publisher, key.callId);
      if (!settled.has(k) && !found.has(k)) found.set(k, { strategy, callId: key.callId });
    }
    // And the contract's own counter tells us whether the event scan saw every seal of this publisher.
    try {
      const card = await ctx.client.readContract({
        address: ctx.contract,
        abi: proofOfCallAbi,
        functionName: 'scorecard',
        args: [strategy.address],
        blockNumber: sync.headBlock,
      });
      if (card.sealedCalls !== BigInt(records.length)) {
        await deps.alerter.raise(
          {
            code: 'event_scan_incomplete',
            severity: 'high',
            strategy: strategy.name,
            publisher: strategy.address,
            message: `${strategy.name}: the contract counts ${card.sealedCalls} sealed calls but the event scan found ${records.length}; the RPC is dropping events`,
          },
          { key: `event_scan_incomplete:${strategy.address.toLowerCase()}`, repeat: HOUR },
        );
      }
    } catch (err) {
      log.warn('completeness_check_skipped', { strategy: strategy.name, error: describeError(err) });
    }
  }

  const candidates: Candidate[] = [];
  for (const { strategy, callId } of found.values()) {
    const call = await readCall(ctx, strategy.address, callId);
    candidates.push({ strategy, callId, label: callIdToLabel(callId), call });
  }
  // Nearest deadline first: if the cycle is cut short, the calls with the most time left are the ones that wait.
  candidates.sort((a, b) => (a.call.revealBy < b.call.revealBy ? -1 : a.call.revealBy > b.call.revealBy ? 1 : 0));
  return { candidates, headBlock: sync.headBlock };
}

/** Balance and backlog of the sending EOA. Returns why nothing may be sent, or null. */
async function checkSender(cycle: Cycle): Promise<string | null> {
  const { deps } = cycle;
  const { queue, ctx, config } = deps;
  if (!queue) return null;
  const address = queue.address;
  const [balance, gasPrice, mined, pending] = await Promise.all([
    ctx.client.getBalance({ address }),
    ctx.client.getGasPrice(),
    ctx.client.getTransactionCount({ address, blockTag: 'latest' }),
    ctx.client.getTransactionCount({ address, blockTag: 'pending' }),
  ]);
  const floor = config.minSenderBalance ?? gasPrice * 300_000n * 10n;
  if (balance < floor) {
    await deps.alerter.raise(
      {
        code: 'sender_low_balance',
        severity: 'high',
        message: `the keeper's sender ${address} holds ${formatEther(balance)} QIE, below ${formatEther(floor)}; top it up or reveals will stop`,
        details: { sender: address, balance: formatEther(balance), floor: formatEther(floor) },
      },
      { key: `sender_low_balance:${address.toLowerCase()}`, repeat: 6n * HOUR },
    );
  }
  if (pending > mined) {
    // A transaction of an earlier cycle is still unmined. Anything sent now would only queue up behind it.
    const reason = `${pending - mined} earlier transaction(s) of ${address} are still pending (nonce ${mined})`;
    await deps.alerter.raise(
      {
        code: 'sender_backlog',
        severity: 'high',
        message: `${reason}; nothing is sent until they are mined or replaced (docs/KEEPER.md, "Stuck sender")`,
        details: { sender: address, minedNonce: mined, pendingNonce: pending },
      },
      { key: `sender_backlog:${address.toLowerCase()}`, repeat: HOUR },
    );
    return reason;
  }
  return null;
}

/** After a failed or unconfirmed transaction: what does the chain say about the call now? */
async function afterTxError(cycle: Cycle, c: Candidate, phase: CallResult['phase'], err: unknown): Promise<CallResult> {
  if (err instanceof TxUnconfirmedError) {
    cycle.senderBlocked = `transaction ${err.hash} (nonce ${err.nonce}) is unconfirmed`;
    return resultOf(c, phase, 'tx_unconfirmed', { tx: err.hash, reason: describeError(err) });
  }
  const now = await readCall(cycle.deps.ctx, c.strategy.address, c.callId);
  if (now.outcome !== 0) return resultOf(c, phase, 'settled_elsewhere', { outcome: outcomeName(now.outcome) });
  return resultOf(c, phase, 'tx_failed', {
    reason: describeError(err),
    ...(err instanceof TxVerificationError ? { tx: err.hash } : {}),
  });
}

async function tryReveal(cycle: Cycle, c: Candidate): Promise<CallResult> {
  const { deps, chainNow } = cycle;
  const { ctx, queue } = deps;
  const phase = 'revealable';
  let opening;
  try {
    opening = storeOf(deps, c.strategy).get(openingKey(deps, c));
  } catch (err) {
    if (!(err instanceof OpeningUnreadableError)) throw err;
    return resultOf(c, phase, 'opening_unreadable', { reason: err.message });
  }
  if (!opening) return resultOf(c, phase, 'opening_missing', { reason: 'the store has no opening for this call' });
  if (computeCommitment(opening) !== c.call.commitment) {
    return resultOf(c, phase, 'opening_mismatch', {
      reason: 'the stored opening does not hash to the commitment sealed on chain',
    });
  }

  // The two rounds the contract will prove: the first at or after the seal, the first at or after the target.
  const reader = contractFeedReader(ctx.client, opening.feed);
  const maxGap = BigInt(c.call.maxGap);
  const waiting = (what: string, until: bigint) =>
    resultOf(c, phase, 'waiting_for_round', {
      reason: `no oracle round after the ${what} yet; a stall proof becomes valid at ${formatTimestamp(until)}`,
    });
  const entry = await findProofRound(reader, c.call.sealedAt, maxGap, chainNow);
  if (entry.kind === 'wait') return waiting('seal', entry.until);
  const exit = await findProofRound(reader, targetTime(c.call), maxGap, chainNow);
  if (exit.kind === 'wait') return waiting('target', exit.until);

  const args = [
    opening.publisher,
    opening.callId,
    opening.feed,
    opening.direction,
    opening.salt,
    entry.roundId,
    exit.roundId,
  ] as const;
  let expected: number;
  try {
    const dryRun = await ctx.client.simulateContract({
      address: ctx.contract,
      abi: proofOfCallAbi,
      functionName: 'reveal',
      args,
      account: queue?.address ?? c.strategy.address,
    });
    expected = dryRun.result;
  } catch (err) {
    return resultOf(c, phase, 'dry_run_failed', { reason: describeError(err) });
  }
  if (!queue) return resultOf(c, phase, 'would_reveal', { outcome: outcomeName(expected) });
  if (cycle.senderBlocked) return resultOf(c, phase, 'sender_blocked', { reason: cycle.senderBlocked });

  try {
    const sent = await queue.send(
      {
        chainId: ctx.network.chainId,
        to: ctx.contract,
        data: encodeFunctionData({ abi: proofOfCallAbi, functionName: 'reveal', args }),
      },
      expectRevealed(ctx.contract, opening.publisher, opening.callId),
    );
    return resultOf(c, phase, 'revealed', {
      outcome: outcomeName(sent.result.outcome),
      voidReason: voidReasonName(sent.result.voidReason),
      tx: sent.hash,
    });
  } catch (err) {
    return afterTxError(cycle, c, phase, err);
  }
}

async function tryExpire(cycle: Cycle, c: Candidate): Promise<CallResult> {
  const { deps } = cycle;
  const { ctx, queue } = deps;
  const phase = 'expirable';
  const args = [c.strategy.address, c.callId] as const;
  try {
    await ctx.client.simulateContract({
      address: ctx.contract,
      abi: proofOfCallAbi,
      functionName: 'expire',
      args,
      account: queue?.address ?? c.strategy.address,
    });
  } catch (err) {
    return resultOf(c, phase, 'dry_run_failed', { reason: describeError(err) });
  }
  if (!queue) return resultOf(c, phase, 'would_expire');
  if (cycle.senderBlocked) return resultOf(c, phase, 'sender_blocked', { reason: cycle.senderBlocked });
  try {
    const sent = await queue.send(
      {
        chainId: ctx.network.chainId,
        to: ctx.contract,
        data: encodeFunctionData({ abi: proofOfCallAbi, functionName: 'expire', args }),
      },
      expectExpired(ctx.contract, c.strategy.address, c.callId),
    );
    return resultOf(c, phase, 'expired', { outcome: 'EXPIRED', tx: sent.hash });
  } catch (err) {
    return afterTxError(cycle, c, phase, err);
  }
}

/** Actions after which a due call is still unrevealed for a reason somebody should look at. */
const BLOCKED: readonly CallAction[] = [
  'opening_missing',
  'opening_unreadable',
  'opening_mismatch',
  'dry_run_failed',
  'sender_blocked',
  'tx_unconfirmed',
  'tx_failed',
  'error',
];

async function handleRevealable(cycle: Cycle, c: Candidate): Promise<CallResult> {
  const { deps, alertNow } = cycle;
  let result: CallResult;
  try {
    result = await tryReveal(cycle, c);
  } catch (err) {
    result = resultOf(c, 'revealable', 'error', { reason: describeError(err) });
  }
  if (result.action === 'revealed' || result.action === 'settled_elsewhere') return result;

  if (BLOCKED.includes(result.action)) {
    await deps.alerter.raise(
      {
        code: 'reveal_blocked',
        severity: 'warning',
        ...callFields(c, alertNow),
        message: `${name(c)} (${c.strategy.name}) is due but was not revealed: ${result.action}${result.reason ? ` (${result.reason})` : ''}`,
        details: { reason: result.action },
      },
      { key: incident(`reveal_blocked:${result.action}`, c), repeat: HOUR },
    );
  }
  // Still unrevealed, whatever the reason (even a quiet feed): escalate as the deadline comes closer.
  const escalation = escalationFor(alertNow, targetTime(c.call), c.call.revealBy);
  if (escalation) {
    const left = c.call.revealBy - alertNow;
    await deps.alerter.raise(
      {
        code: escalation.code,
        severity: escalation.severity,
        ...callFields(c, alertNow),
        message: `${name(c)} (${c.strategy.name}) must be revealed within ${formatDuration(left)} (by ${formatTimestamp(c.call.revealBy)}) or it expires as a MISS; state: ${result.action}${result.reason ? ` (${result.reason})` : ''}`,
        details: { reason: result.action },
      },
      { key: incident(escalation.code, c), repeat: escalation.repeat },
    );
  }
  return result;
}

async function handleExpirable(cycle: Cycle, c: Candidate): Promise<CallResult> {
  const { deps, alertNow } = cycle;
  await deps.alerter.raise(
    {
      code: 'call_past_deadline',
      severity: 'critical',
      ...callFields(c, alertNow),
      message: `${name(c)} (${c.strategy.name}) was not revealed by ${formatTimestamp(c.call.revealBy)}: it can only be expired and counts as a MISS`,
    },
    { key: incident('call_past_deadline', c), repeat: null },
  );
  let result: CallResult;
  try {
    result = await tryExpire(cycle, c);
  } catch (err) {
    result = resultOf(c, 'expirable', 'error', { reason: describeError(err) });
  }
  if (BLOCKED.includes(result.action)) {
    await deps.alerter.raise(
      {
        code: 'expire_blocked',
        severity: 'warning',
        ...callFields(c, alertNow),
        message: `${name(c)} (${c.strategy.name}) is past its deadline but was not expired: ${result.action}${result.reason ? ` (${result.reason})` : ''}`,
        details: { reason: result.action },
      },
      { key: incident(`expire_blocked:${result.action}`, c), repeat: HOUR },
    );
  }
  return result;
}

async function handleWaiting(cycle: Cycle, c: Candidate): Promise<CallResult> {
  const { deps, alertNow } = cycle;
  // Checked by file name only: an opening is not decrypted before its call is due.
  if (!storeOf(deps, c.strategy).has(openingKey(deps, c))) {
    await deps.alerter.raise(
      {
        code: 'opening_missing',
        severity: 'high',
        ...callFields(c, alertNow),
        message: `${name(c)} (${c.strategy.name}) is sealed on chain but the opening store has no opening for it; without one it expires as a MISS`,
      },
      { key: incident('opening_missing', c), repeat: 6n * HOUR },
    );
  }
  return resultOf(c, 'waiting', 'not_due');
}

export async function runCycle(deps: KeeperDeps): Promise<CycleReport> {
  const { ctx, config, log } = deps;
  const head = await ctx.client.getBlock({ blockTag: 'latest' });
  const chainNow = head.timestamp;
  const wall = deps.wallNow();
  const cycle: Cycle = { deps, chainNow, alertNow: wall > chainNow ? wall : chainNow, senderBlocked: null };
  const raisedBefore = deps.alerter.count;

  if (wall - chainNow > config.maxHeadAge) {
    await deps.alerter.raise(
      {
        code: 'chain_head_stale',
        severity: 'high',
        message: `the latest block of ${ctx.network.name} (${head.number}) is ${formatDuration(wall - chainNow)} old: the RPC is behind or the chain has stopped`,
        details: { block: Number(head.number), ageSeconds: Number(wall - chainNow) },
      },
      { key: 'chain_head_stale', repeat: HOUR },
    );
  }
  cycle.senderBlocked = await checkSender(cycle);

  const { candidates, headBlock } = await findCandidates(deps);
  const results: CallResult[] = [];
  for (const c of candidates) {
    const phase = callPhase(c.call, chainNow);
    if (phase === 'unknown' || phase === 'settled') continue; // a ghost opening, or settled since the event scan
    const result =
      phase === 'waiting'
        ? await handleWaiting(cycle, c)
        : phase === 'revealable'
          ? await handleRevealable(cycle, c)
          : await handleExpirable(cycle, c);
    results.push(result);
    if (result.action !== 'not_due') {
      log[BLOCKED.includes(result.action) ? 'warn' : 'info']('call', { ...result });
    }
  }

  const counts: Partial<Record<CallAction, number>> = {};
  for (const r of results) counts[r.action] = (counts[r.action] ?? 0) + 1;
  const report: CycleReport = {
    chainNow,
    headBlock,
    dryRun: deps.queue === null,
    results,
    counts,
    senderBlocked: cycle.senderBlocked,
    alerts: deps.alerter.count - raisedBefore,
  };
  log.info('cycle_done', {
    chainTime: formatTimestamp(chainNow),
    headBlock,
    dryRun: report.dryRun,
    open: results.length,
    counts,
    alerts: report.alerts,
    senderBlocked: report.senderBlocked,
  });
  return report;
}
