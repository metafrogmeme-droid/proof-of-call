import { resolve } from 'node:path';
import {
  ASSETS,
  callIdToLabel,
  computeCommitment,
  contractFeedReader,
  DEFAULT_REVEAL_WINDOW,
  feedFreshness,
  formatTimestamp,
  parseDirection,
  parseDuration,
  parseHorizon,
  type Asset,
  type NetworkKey,
} from '@proof-of-call/core';
import { getAddress } from 'viem';
import { openNetwork, type Ctx } from '../context.js';
import { CheckFailedError, UsageError } from '../errors.js';
import type { Io } from '../io.js';
import { Alerter, commandSink } from '../keeper/alerts.js';
import { findPublisher, loadKeeperConfig, outsideRepo, type KeeperConfig } from '../keeper/config.js';
import { describeError, jsonLine, jsonLogger, Redactor, type Logger } from '../keeper/log.js';
import { NonceQueue } from '../keeper/nonceQueue.js';
import { OpeningStore, StoreKey } from '../keeper/openingStore.js';
import { runReconcile } from '../keeper/reconcile.js';
import { runCycle, type KeeperDeps } from '../keeper/run.js';
import { sealCall } from '../keeper/seal.js';
import { KeystoreSender } from '../keeper/senders.js';
import { StateDir, type KeeperState } from '../keeper/state.js';
import type { Vault } from '../vault.js';

/** `poc keeper <subcommand>`: the unattended side of the CLI. Output is JSON lines; nothing ever prompts. */
export interface KeeperCli {
  network?: string | undefined;
  rpc?: string | undefined;
  deployments?: string | undefined;
  config?: string | undefined;
  dryRun: boolean;
  loop?: string | undefined;
  out?: string | undefined;
  publisher?: string | undefined;
  asset?: string | undefined;
  direction?: string | undefined;
  horizon?: string | undefined;
  label?: string | undefined;
  revealWindow?: string | undefined;
  maxFeedAge?: string | undefined;
  /** Unlocks the publisher's laptop vault (interactive); only used by import-vault. */
  openVault: () => Promise<Vault>;
}

const wallNow = () => BigInt(Math.floor(Date.now() / 1000));

function need(value: string | undefined, flag: string): string {
  if (value === undefined || value.length === 0) throw new UsageError(`missing --${flag}`);
  return value;
}

function networkOf(cli: KeeperCli): NetworkKey {
  const value = need(cli.network, 'network');
  if (value === 'testnet' || value === 'mainnet' || value === 'local') return value;
  throw new UsageError('--network must be testnet, mainnet or local');
}

function assetOf(value: string): Asset {
  const asset = ASSETS.find((a) => a === value.toUpperCase());
  if (!asset) throw new UsageError(`--asset must be one of ${ASSETS.join(', ')}`);
  return asset;
}

interface Keeper {
  ctx: Ctx;
  config: KeeperConfig;
  deps: KeeperDeps;
  log: Logger;
  stateDir: StateDir;
  state: KeeperState;
}

/** Loads the config, connects, and opens the stores. Refuses a config written for another chain or contract. */
async function openKeeper(cli: KeeperCli, io: Io, withSender: boolean): Promise<Keeper> {
  const network = networkOf(cli);
  const config = loadKeeperConfig(resolve(need(cli.config, 'config')));
  const ctx = await openNetwork({ network, rpc: cli.rpc, deploymentsDir: cli.deployments });
  if (config.chainId !== ctx.network.chainId || getAddress(config.contract) !== getAddress(ctx.contract)) {
    throw new Error(
      `the keeper config is for chain ${config.chainId}, contract ${config.contract}; --network ${network} is chain ${ctx.network.chainId}, contract ${ctx.contract}`,
    );
  }
  const redactor = new Redactor();
  const log = jsonLogger((line) => {
    io.out(line);
  }, redactor);
  const keys = new Map<string, StoreKey>();
  const stores = new Map<string, OpeningStore>();
  for (const p of config.publishers) {
    const key = keys.get(p.keyFile) ?? StoreKey.load(p.keyFile);
    keys.set(p.keyFile, key);
    stores.set(
      p.address.toLowerCase(),
      new OpeningStore(p.store, key, (salt) => {
        redactor.add(salt);
      }),
    );
  }
  const stateDir = new StateDir(config.stateDir);
  const state = stateDir.load();
  const alerter = new Alerter(
    { chainId: ctx.network.chainId, contract: ctx.contract },
    config.alertCommands.map((argv) => commandSink(argv)),
    state.alerts,
    log,
    redactor,
    wallNow,
  );
  let queue: NonceQueue | null = null;
  if (withSender) {
    if (!config.sender) throw new Error('the keeper config has no "sender" (or pass --dry-run to only observe)');
    const sender = await KeystoreSender.open(config.sender, config.sender.address, ctx.rpcUrl);
    queue = new NonceQueue(ctx.client, sender, { receiptTimeoutMs: config.receiptTimeoutMs });
  }
  const deps: KeeperDeps = { ctx, config, stores, queue, alerter, log, cache: stateDir.eventCache(), wallNow };
  return { ctx, config, deps, log, stateDir, state };
}

function sleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((done) => {
    if (signal.aborted) {
      done();
      return;
    }
    const timer = setTimeout(done, ms);
    signal.addEventListener(
      'abort',
      () => {
        clearTimeout(timer);
        done();
      },
      { once: true },
    );
  });
}

async function run(cli: KeeperCli, io: Io): Promise<void> {
  let intervalMs: number | null = null;
  if (cli.loop !== undefined) {
    const seconds = parseDuration(cli.loop);
    if (seconds < 60n) throw new UsageError('--loop: at least 1m (5m to 10m is the intended range)');
    intervalMs = Number(seconds) * 1000;
  }
  const keeper = await openKeeper(cli, io, !cli.dryRun);
  const { deps, log, stateDir, state } = keeper;
  const release = stateDir.lock(); // one keeper per state directory: two would fight over the sender's nonce
  const stop = new AbortController();
  const onSignal = () => {
    stop.abort();
  };
  process.once('SIGINT', onSignal);
  process.once('SIGTERM', onSignal);
  log.info('keeper_started', {
    network: keeper.ctx.network.name,
    contract: keeper.ctx.contract,
    publishers: keeper.config.publishers.map((p) => `${p.name} ${p.prefix}- ${p.address}`),
    sender: deps.queue?.address ?? null,
    dryRun: deps.queue === null,
    loopSeconds: intervalMs === null ? null : intervalMs / 1000,
  });
  try {
    for (;;) {
      let failure: unknown;
      try {
        const report = await runCycle(deps);
        stateDir.heartbeat({
          at: new Date().toISOString(),
          chainTime: formatTimestamp(report.chainNow),
          dryRun: report.dryRun,
          open: report.results.length,
          counts: report.counts,
          alerts: report.alerts,
        });
      } catch (err) {
        failure = err;
        log.error('cycle_failed', { error: describeError(err) });
        await deps.alerter.raise(
          { code: 'keeper_cycle_failed', severity: 'high', message: `the keeper cycle failed: ${describeError(err)}` },
          { key: 'keeper_cycle_failed', repeat: 3600n },
        );
      }
      stateDir.merge(state);
      if (intervalMs === null) {
        if (failure !== undefined)
          throw new Error(`keeper cycle failed: ${describeError(failure)}`, { cause: failure });
        return;
      }
      await sleep(intervalMs, stop.signal);
      if (stop.signal.aborted) return;
    }
  } finally {
    process.off('SIGINT', onSignal);
    process.off('SIGTERM', onSignal);
    release();
  }
}

async function reconcileCommand(cli: KeeperCli, io: Io): Promise<void> {
  const keeper = await openKeeper(cli, io, false);
  try {
    const report = await runReconcile(keeper.deps);
    if (report.actionable > 0) {
      throw new CheckFailedError(`reconciliation: ${report.actionable} finding(s) need action (see the lines above)`);
    }
  } finally {
    keeper.stateDir.merge(keeper.state);
  }
}

async function sealCommand(cli: KeeperCli, io: Io): Promise<void> {
  // Validate every argument before any key is touched.
  const options = {
    asset: assetOf(need(cli.asset, 'asset')),
    direction: parseDirection(need(cli.direction, 'direction')),
    horizon: parseHorizon(need(cli.horizon, 'horizon')),
    label: cli.label,
    revealWindow: cli.revealWindow ? parseDuration(cli.revealWindow) : DEFAULT_REVEAL_WINDOW,
  };
  const ref = need(cli.publisher, 'publisher');
  const keeper = await openKeeper(cli, io, false);
  const strategy = findPublisher(keeper.config, ref);
  if (!strategy.sealer) throw new Error(`the keeper config has no "sealer" keystore for ${strategy.name}`);
  const store = keeper.deps.stores.get(strategy.address.toLowerCase());
  if (!store) throw new Error(`no opening store for ${strategy.name}`);
  const sender = await KeystoreSender.open(strategy.sealer, strategy.address, keeper.ctx.rpcUrl);
  const queue = new NonceQueue(keeper.ctx.client, sender, { receiptTimeoutMs: keeper.config.receiptTimeoutMs });
  await sealCall(
    { ctx: keeper.ctx, strategy, store, queue, log: keeper.log, wallNow },
    { ...options, maxFeedAge: cli.maxFeedAge ? parseDuration(cli.maxFeedAge) : keeper.config.feedMaxAge },
  );
}

/** Exit code 0 when every feed is fresh, 3 when one is stale: a gate for sealer services written in any language. */
async function feedCheck(cli: KeeperCli, io: Io): Promise<void> {
  const maxAge = parseDuration(cli.maxFeedAge ?? '30m');
  const only = cli.asset === undefined ? null : assetOf(cli.asset);
  const ctx = await openNetwork({ network: networkOf(cli), rpc: cli.rpc, deploymentsDir: cli.deployments });
  const chainNow = (await ctx.client.getBlock({ blockTag: 'latest' })).timestamp;
  const wall = wallNow();
  const now = wall > chainNow ? wall : chainNow;
  const stale: string[] = [];
  for (const feed of ctx.network.feeds) {
    if (only !== null && feed.asset !== only) continue;
    let line: Record<string, unknown>;
    try {
      const f = feedFreshness(await contractFeedReader(ctx.client, feed.address).latest(), now, maxAge);
      line = {
        fresh: f.fresh,
        ...(f.fresh ? {} : { reason: f.reason, detail: f.detail }),
        roundId: f.roundId,
        updatedAt: formatTimestamp(f.updatedAt),
        ageSeconds: f.age,
      };
    } catch (err) {
      line = { fresh: false, reason: 'unreadable', detail: describeError(err) };
    }
    if (line.fresh !== true) stale.push(feed.asset);
    io.out(
      jsonLine({
        event: 'feed',
        asset: feed.asset,
        pair: feed.pair,
        feed: feed.address,
        maxAgeSeconds: maxAge,
        ...line,
      }),
    );
  }
  if (stale.length > 0) throw new CheckFailedError(`stale feed: ${stale.join(', ')}; do not seal`);
}

function keygen(cli: KeeperCli, io: Io): void {
  const path = outsideRepo(resolve(need(cli.out, 'out')), '--out');
  const key = StoreKey.generate(path);
  io.out(`created opening store key ${path} (key id ${key.id}, mode 0600)`);
  io.out(
    'Back it up offline: without this key the openings cannot be decrypted and every open call expires as a MISS.',
  );
}

/** Moves the openings of a laptop vault into the server-side stores (run once, on the machine that has the vault). */
async function importVault(cli: KeeperCli, io: Io): Promise<void> {
  const keeper = await openKeeper(cli, io, false);
  const vault = await cli.openVault();
  let imported = 0;
  let present = 0;
  let foreign = 0;
  for (const e of vault.entries) {
    const strategy = keeper.config.publishers.find((p) => getAddress(p.address) === getAddress(e.publisher));
    const store = strategy && keeper.deps.stores.get(strategy.address.toLowerCase());
    if (
      !store ||
      e.chainId !== keeper.ctx.network.chainId ||
      getAddress(e.contract) !== getAddress(keeper.ctx.contract)
    ) {
      foreign++;
      continue;
    }
    if (store.has(e)) {
      present++;
      continue;
    }
    store.put({
      chainId: e.chainId,
      contract: e.contract,
      publisher: e.publisher,
      callId: e.callId,
      feed: e.feed,
      direction: e.direction,
      salt: e.salt,
      label: callIdToLabel(e.callId),
      commitment: computeCommitment(e),
      horizon: e.horizon,
      revealBy: e.revealBy,
      createdAt: e.createdAt,
      state: e.state === 'prepared' ? 'prepared' : 'sealed',
      ...(e.sealTx === undefined ? {} : { sealTx: e.sealTx }),
      ...(e.sealedAt === undefined ? {} : { sealedAt: e.sealedAt }),
    });
    imported++;
  }
  keeper.log.info('vault_imported', { imported, alreadyInStore: present, otherNetworkOrPublisher: foreign });
}

export async function keeperCommand(sub: string | undefined, cli: KeeperCli, io: Io): Promise<void> {
  switch (sub) {
    case 'run':
      return run(cli, io);
    case 'reconcile':
      return reconcileCommand(cli, io);
    case 'seal':
      return sealCommand(cli, io);
    case 'feed-check':
      return feedCheck(cli, io);
    case 'keygen':
      keygen(cli, io);
      return;
    case 'import-vault':
      return importVault(cli, io);
    default:
      throw new UsageError('keeper needs a subcommand: run, reconcile, seal, feed-check, keygen or import-vault');
  }
}
