import { execFile } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { promisify } from 'node:util';
import {
  computeCommitment,
  DOWN,
  labelToCallId,
  mockAggregatorV3Abi,
  outcomeName,
  parsePrice,
  proofOfCallAbi,
  randomSalt,
  StaleFeedError,
  UP,
  type Asset,
} from '@proof-of-call/core';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { createTestClient, createWalletClient, getAddress, http, parseEther, type Address, type Hex } from 'viem';
import { seal, type SealOptions } from '../src/commands/seal.js';
import { CheckFailedError } from '../src/errors.js';
import { openNetwork, type Ctx } from '../src/context.js';
import { Alerter } from '../src/keeper/alerts.js';
import { parseKeeperConfig, type KeeperConfig, type PublisherConfig } from '../src/keeper/config.js';
import { NonceQueue, type TxSender } from '../src/keeper/nonceQueue.js';
import { OpeningStore, StoreKey, type StoredOpening } from '../src/keeper/openingStore.js';
import { runReconcile } from '../src/keeper/reconcile.js';
import { runCycle, type CallResult, type KeeperDeps } from '../src/keeper/run.js';
import { sealCall, type KeeperSealOptions } from '../src/keeper/seal.js';
import { UnlockedSender } from '../src/keeper/senders.js';
import { run } from '../src/main.js';
import { UnlockedSigner } from '../src/signers/unlocked.js';
import { Vault, type VaultEntry } from '../src/vault.js';
import { deployLocal, startAnvil, type Anvil, type LocalDeployment } from './helpers/anvil.js';
import { testIo } from './helpers/io.js';
import { capture, memorySink, tmp, type Capture } from './helpers/keeper.js';

const H = 3600;
const MAX_GAP = 2 * H; // as on mainnet
const WINDOW = 24 * H;
const cast = process.env.CAST_BIN ?? 'cast';
const exec = promisify(execFile);

/**
 * The reveal keeper and expiry sweeper against a real chain (anvil) and the real ProofOfCall bytecode: three
 * strategies with their own sealer EOAs and encrypted stores, a separate keeper EOA, and (for the command-line
 * path) a Foundry keystore signed through cast exactly as on the server.
 */
describe('reveal keeper + expiry sweeper against a local chain (anvil)', () => {
  let anvil: Anvil;
  let dep: LocalDeployment;
  let ctx: Ctx;
  let admin: Address;
  let rc: Address;
  let s3: Address;
  let s4: Address;
  let keeperEoa: Address;
  let config: KeeperConfig;
  let root: string;
  let cap: Capture;
  let deps: KeeperDeps;
  let keeperQueue: NonceQueue;
  let rcQueue: NonceQueue;
  let s3Queue: NonceQueue;
  let s4RevealBy: bigint;
  const stores = new Map<string, OpeningStore>();
  const sink = memorySink();
  /** The keeper's clock in these tests: chain time, read before every cycle. */
  const clock = { now: 0n };

  const wallet = () => createWalletClient({ transport: http(anvil.rpcUrl) });
  const chainTime = async () => (await anvil.client.getBlock({ blockTag: 'latest' })).timestamp;
  const mined = (hash: Hex) => anvil.client.waitForTransactionReceipt({ hash, pollingInterval: 50 });
  const nonceOf = (address: Address) => anvil.client.getTransactionCount({ address, blockTag: 'latest' });
  const strategy = (prefix: string): PublisherConfig => {
    const found = config.publishers.find((p) => p.prefix === prefix);
    if (!found) throw new Error(`no ${prefix}`);
    return found;
  };
  const storeOf = (prefix: string): OpeningStore => {
    const store = stores.get(strategy(prefix).address.toLowerCase());
    if (!store) throw new Error(`no store for ${prefix}`);
    return store;
  };
  const stored = (label: string): StoredOpening => {
    const prefix = label.split('-')[0] ?? '';
    const found = storeOf(prefix).get({
      chainId: 31337,
      contract: dep.poc,
      publisher: strategy(prefix).address,
      callId: labelToCallId(label),
    });
    if (!found) throw new Error(`no opening ${label}`);
    return found;
  };

  /** A new oracle round at the current chain time. */
  async function push(asset: Asset, price: string): Promise<void> {
    const hash = await wallet().writeContract({
      address: asset === 'BTC' ? dep.btc : dep.eth,
      abi: mockAggregatorV3Abi,
      functionName: 'pushRound',
      args: [parsePrice(price), await chainTime()],
      account: admin,
      chain: null,
    });
    await mined(hash);
  }

  const sealOptions = (over: Partial<KeeperSealOptions> = {}): KeeperSealOptions => ({
    asset: 'BTC',
    direction: UP,
    horizon: BigInt(4 * H),
    revealWindow: BigInt(WINDOW),
    maxFeedAge: 1800n,
    ...over,
  });
  const sealFor = (prefix: string, queue: NonceQueue, over: Partial<KeeperSealOptions> = {}) =>
    sealCall(
      { ctx, strategy: strategy(prefix), store: storeOf(prefix), queue, log: cap.log, wallNow: () => clock.now },
      sealOptions(over),
    );

  async function cycle(over: Partial<KeeperDeps> = {}) {
    clock.now = await chainTime();
    const before = sink.alerts.length;
    const report = await runCycle({ ...deps, ...over });
    const byLabel = (label: string): CallResult | undefined => report.results.find((r) => r.label === label);
    return { report, byLabel, alerts: sink.alerts.slice(before) };
  }
  const onchain = (publisher: Address, label: string) =>
    anvil.client.readContract({
      address: dep.poc,
      abi: proofOfCallAbi,
      functionName: 'getCall',
      args: [publisher, labelToCallId(label)],
    });
  const scorecard = (publisher: Address) =>
    anvil.client.readContract({ address: dep.poc, abi: proofOfCallAbi, functionName: 'scorecard', args: [publisher] });

  beforeAll(async () => {
    anvil = await startAnvil();
    [admin = '0x', rc = '0x', s3 = '0x', s4 = '0x', keeperEoa = '0x'] = anvil.accounts;
    dep = await deployLocal(anvil, MAX_GAP, 10);
    ctx = await openNetwork({ network: 'local', deploymentsDir: dep.dir });
    root = tmp('keeper');
    cap = capture();

    const publisher = (name: string, prefix: string, address: Address) => {
      const keyFile = join(root, `${prefix}.key`);
      const store = join(root, 'openings', prefix);
      stores.set(
        address.toLowerCase(),
        new OpeningStore(store, StoreKey.generate(keyFile), (salt) => {
          cap.redactor.add(salt);
        }),
      );
      return { name, prefix, address, store, keyFile };
    };
    config = parseKeeperConfig({
      chainId: 31337,
      contract: dep.poc,
      stateDir: join(root, 'state'),
      publishers: [publisher('v2.1', 'RC', rc), publisher('S3', 'S3', s3), publisher('S4', 'S4', s4)],
      ghostAfter: '10m',
    });

    const queue = (address: Address) =>
      new NonceQueue(anvil.client, new UnlockedSender(address, anvil.rpcUrl), { pollingIntervalMs: 50 });
    keeperQueue = queue(keeperEoa);
    rcQueue = queue(rc);
    s3Queue = queue(s3);
    deps = {
      ctx,
      config,
      stores,
      queue: keeperQueue,
      alerter: new Alerter({ chainId: 31337, contract: dep.poc }, [sink], {}, cap.log, cap.redactor, () => clock.now),
      log: cap.log,
      cache: null,
      wallNow: () => clock.now,
    };
    clock.now = await chainTime();
  });

  afterAll(() => {
    anvil.stop();
  });

  it('stale-feed guard: refuses to seal against a feed without a recent round, and writes nothing', async () => {
    // no round at all yet
    await expect(sealFor('RC', rcQueue)).rejects.toThrow(StaleFeedError);
    await push('BTC', '64000');
    await push('ETH', '2900');
    await anvil.warp(30 * 60 + 5); // the latest round is now older than 30 minutes
    clock.now = await chainTime();
    const stale = sealFor('RC', rcQueue);
    await expect(stale).rejects.toThrow(/stale feed: latest round 1 is \d+s old \(limit 1800s\); refusing to seal/);
    await expect(stale).rejects.toMatchObject({ freshness: { reason: 'stale' } });
    // a wider limit, chosen explicitly, lets it through the guard only
    expect(existsSync(storeOf('RC').dir)).toBe(false);
    expect((await scorecard(rc)).sealedCalls).toBe(0n);
    expect(await nonceOf(rc)).toBe(0);
    // the log says that a seal was skipped, not which asset the strategy wanted
    expect(cap.events('seal_skipped_stale_feed')).toMatchObject([
      { strategy: 'v2.1', reason: 'unreadable' },
      { strategy: 'v2.1', reason: 'stale' },
    ]);
    expect(cap.lines.join('\n')).not.toMatch(/BTC|ETH/);
  });

  it('seals through the nonce queue: opening stored encrypted first, Sealed event verified', async () => {
    await push('BTC', '64100');
    await push('ETH', '2910');
    await anvil.warp(60);
    clock.now = await chainTime();
    const a = await sealFor('RC', rcQueue);
    const b = await sealFor('S3', s3Queue, { asset: 'ETH', direction: DOWN });
    expect([a.label, b.label]).toEqual(['RC-0001', 'S3-0001']);
    expect(a).toMatchObject({ state: 'sealed', publisher: rc, feed: getAddress(dep.btc), direction: UP });
    expect(stored('RC-0001')).toEqual(a);
    expect((await onchain(rc, 'RC-0001')).commitment).toBe(a.commitment);
    expect((await onchain(s3, 'S3-0001')).commitment).toBe(b.commitment);
    // each strategy has its own store and key; neither can read the other's opening
    expect(readdirSync(storeOf('RC').dir)).toHaveLength(1);
    expect(() => new OpeningStore(storeOf('S3').dir, StoreKey.load(strategy('RC').keyFile)).all()).not.toThrow();
    expect(new OpeningStore(storeOf('S3').dir, StoreKey.load(strategy('RC').keyFile)).all().entries).toEqual([]);
    // nothing about the calls leaked into the log
    const log = cap.lines.join('\n');
    for (const secret of [
      a.salt.slice(2),
      b.salt.slice(2),
      dep.btc.slice(2),
      dep.eth.slice(2),
      'btc',
      'eth"',
      'direction',
    ]) {
      expect(log.toLowerCase()).not.toContain(secret.toLowerCase());
    }
    expect(cap.events('sealed').map((e) => e.label)).toEqual(['RC-0001', 'S3-0001']);

    // entry rounds: the first oracle rounds after the seals
    await anvil.warp(30);
    await push('BTC', '65000');
    await push('ETH', '3000');
  });

  it('finds a call that was sealed without an opening long before it is due', async () => {
    // S4 seals directly, bypassing the store (as the laptop workflow did)
    const now = await chainTime();
    const callId = labelToCallId('S4-0001');
    const salt = randomSalt();
    const commitment = computeCommitment({
      chainId: 31337,
      contract: dep.poc,
      publisher: s4,
      callId,
      feed: dep.btc,
      direction: UP,
      salt,
    });
    s4RevealBy = now + BigInt(4 * H + MAX_GAP + WINDOW);
    await mined(
      await wallet().writeContract({
        address: dep.poc,
        abi: proofOfCallAbi,
        functionName: 'seal',
        args: [callId, commitment, BigInt(4 * H), s4RevealBy],
        account: s4,
        chain: null,
      }),
    );

    const before = await nonceOf(keeperEoa);
    const { report, alerts } = await cycle();
    expect(report.results.map((r) => [r.label, r.phase, r.action])).toEqual([
      ['RC-0001', 'waiting', 'not_due'],
      ['S3-0001', 'waiting', 'not_due'],
      ['S4-0001', 'waiting', 'not_due'],
    ]);
    expect(alerts.map((a) => [a.code, a.severity, a.label, a.strategy])).toEqual([
      ['opening_missing', 'high', 'S4-0001', 'S4'],
    ]);
    expect(await nonceOf(keeperEoa)).toBe(before); // nothing is sent before a call is due
    expect((await cycle()).alerts).toEqual([]); // and the same incident is not reported every cycle
  });

  it('reveals due calls: rounds found by binary search, eth_call dry run, then one transaction each', async () => {
    await anvil.warp(4 * H + 1);
    // No oracle round since the targets yet: nothing can be proven, nothing is sent.
    const early = await cycle();
    expect(early.byLabel('RC-0001')).toMatchObject({ phase: 'revealable', action: 'waiting_for_round' });
    expect(early.byLabel('RC-0001')?.reason).toMatch(
      /no oracle round after the target yet; a stall proof becomes valid/,
    );
    expect(await nonceOf(keeperEoa)).toBe(0);

    await push('BTC', '65500'); // a few rounds, so that the binary search has something to search
    await push('BTC', '66000');
    await push('ETH', '3100');

    // Observe-only mode dry-runs and reports, but sends nothing.
    const dry = await cycle({ queue: null });
    expect(dry.report.dryRun).toBe(true);
    expect(dry.report.results.map((r) => [r.label, r.action, r.outcome])).toEqual([
      ['RC-0001', 'would_reveal', 'HIT'],
      ['S3-0001', 'would_reveal', 'MISS'],
      ['S4-0001', 'opening_missing', undefined],
    ]);
    expect(await nonceOf(keeperEoa)).toBe(0);

    const { report, byLabel, alerts } = await cycle();
    expect(byLabel('RC-0001')).toMatchObject({ action: 'revealed', outcome: 'HIT', voidReason: 'NONE' });
    expect(byLabel('S3-0001')).toMatchObject({ action: 'revealed', outcome: 'MISS' });
    expect(report.counts).toEqual({ revealed: 2, opening_missing: 1 });
    const call = await onchain(rc, 'RC-0001');
    expect(outcomeName(call.outcome)).toBe('HIT');
    // entry: first round after the seal (65000, round 3); exit: first round after the target (65500, round 4)
    expect([call.entryRound, call.exitRound]).toEqual([3n, 4n]);
    expect([call.entryPrice, call.exitPrice]).toEqual([parsePrice('65000'), parsePrice('65500')]);
    // sent by the keeper's own EOA, credited to the publishers
    const tx = await anvil.client.getTransaction({ hash: byLabel('RC-0001')?.tx ?? '0x' });
    expect(tx.from.toLowerCase()).toBe(keeperEoa.toLowerCase());
    expect(await nonceOf(keeperEoa)).toBe(2);
    expect(await scorecard(rc)).toMatchObject({ sealedCalls: 1n, hits: 1n });
    expect(await scorecard(s3)).toMatchObject({ sealedCalls: 1n, misses: 1n, expiries: 0n });
    // the call nobody can open is reported once (by the first of these cycles), without an escalation yet: its
    // deadline is 26 hours away
    expect([...early.alerts, ...dry.alerts, ...alerts].map((a) => [a.code, a.severity, a.label])).toEqual([
      ['reveal_blocked', 'warning', 'S4-0001'],
    ]);

    // idempotent: the next cycle has nothing left to do for the revealed calls
    const again = await cycle();
    expect(again.report.results.map((r) => r.label)).toEqual(['S4-0001']);
    expect(await nonceOf(keeperEoa)).toBe(2);
  });

  it('nonce re-sync: recovers when the sender EOA was used behind the queue', async () => {
    await push('BTC', '66100');
    await anvil.warp(60);
    clock.now = await chainTime();
    await sealFor('RC', rcQueue, { direction: DOWN });
    await anvil.warp(30);
    await push('BTC', '67000');
    await anvil.warp(4 * H);
    await push('BTC', '66000');

    // Someone moves funds from the keeper EOA by hand: the queue still believes the next nonce is 2.
    await mined(await wallet().sendTransaction({ account: keeperEoa, to: admin, value: 1n, chain: null }));
    expect(await nonceOf(keeperEoa)).toBe(3);
    const resyncs = keeperQueue.resyncs;

    const { byLabel } = await cycle();
    expect(byLabel('RC-0002')).toMatchObject({ action: 'revealed', outcome: 'HIT' });
    expect(keeperQueue.resyncs).toBe(resyncs + 1);
    expect(await nonceOf(keeperEoa)).toBe(4);
    expect((await anvil.client.getTransaction({ hash: byLabel('RC-0002')?.tx ?? '0x' })).nonce).toBe(3);
  });

  it('a seal that is never mined is not recorded as sealed, and the next label moves on (the RC-0005 drift)', async () => {
    await push('BTC', '66200');
    await anvil.warp(60);
    clock.now = await chainTime();
    // A signer that returns a transaction hash for a transaction the network never sees.
    const lost: TxSender = {
      address: rc,
      description: 'lost in the mempool',
      submit: () => Promise.resolve<Hex>(`0x${'de'.repeat(32)}`),
    };
    const ghostQueue = new NonceQueue(anvil.client, lost, { receiptTimeoutMs: 1500, pollingIntervalMs: 50 });
    await expect(sealFor('RC', ghostQueue)).rejects.toThrow(/RC-0003 is NOT sealed .*Do not record it as a live call/);
    expect(stored('RC-0003')).toMatchObject({ state: 'prepared', sealTx: `0x${'de'.repeat(32)}` });
    expect((await onchain(rc, 'RC-0003')).sealedAt).toBe(0n);
    expect(cap.events('seal_not_confirmed')).toMatchObject([{ strategy: 'v2.1', label: 'RC-0003' }]);

    // The strategy's next call takes the next number; the real queue is unaffected by the lost transaction.
    const next = await sealFor('RC', rcQueue);
    expect(next).toMatchObject({ label: 'RC-0004', state: 'sealed' });
    expect((await scorecard(rc)).sealedCalls).toBe(3n);
    // The keeper is not confused by the ghost: it is simply not a call.
    const { report } = await cycle();
    expect(report.results.map((r) => r.label)).toEqual(['S4-0001', 'RC-0004']);
  });

  it('reconciliation: flags the never-mined ghost, the label hole and the call without an opening', async () => {
    await anvil.warp(11 * 60); // past ghostAfter (10 minutes in this test's config)
    clock.now = await chainTime();
    const before = sink.alerts.length;
    const report = await runReconcile(deps);
    expect(report.findings.map((f) => `${f.severity}:${f.code}:${f.label ?? ''}`).sort()).toEqual([
      'critical:missing_opening:S4-0001',
      'high:ghost_opening:RC-0003',
      'warning:label_gap:RC-0003',
    ]);
    expect(report.actionable).toBe(2);
    expect(sink.alerts.slice(before).map((a) => [a.code, a.severity, a.label])).toEqual([
      ['reconcile_ghost_opening', 'high', 'RC-0003'],
      ['reconcile_missing_opening', 'critical', 'S4-0001'],
    ]);
    expect(cap.events('reconcile_done')).toMatchObject([
      { publishers: 3, openings: 5, sealedOnChain: 5, findings: 3, actionable: 2 },
    ]);
    // a second run the same day logs the findings again but does not page again
    await runReconcile(deps);
    expect(sink.alerts).toHaveLength(before + 2);
  });

  it('escalates an unrevealed due call at revealBy - 6h and revealBy - 1h, and voids a stalled call meanwhile', async () => {
    const warpTo = async (t: bigint) => {
      await anvil.warp(Number(t - (await chainTime())));
    };
    const deadlineAlerts = (alerts: { code: string; severity: string; label?: string | null }[]) =>
      alerts.filter((a) => a.code.startsWith('reveal_deadline')).map((a) => [a.code, a.severity, a.label]);

    await warpTo(s4RevealBy - BigInt(6 * H) - 120n);
    const quiet = await cycle();
    expect(deadlineAlerts(quiet.alerts)).toEqual([]);
    // RC-0004 never got an oracle round after its seal: once maxGap has passed the keeper proves the stall -> VOID
    expect(quiet.byLabel('RC-0004')).toMatchObject({
      action: 'revealed',
      outcome: 'VOID',
      voidReason: 'ENTRY_STALLED',
    });

    await warpTo(s4RevealBy - BigInt(6 * H));
    const high = await cycle();
    expect(deadlineAlerts(high.alerts)).toEqual([['reveal_deadline_6h', 'high', 'S4-0001']]);
    expect(high.alerts.find((a) => a.code === 'reveal_deadline_6h')).toMatchObject({
      strategy: 'S4',
      publisher: s4,
      callId: labelToCallId('S4-0001'),
      details: { reason: 'opening_missing' },
    });
    expect(high.alerts.find((a) => a.code === 'reveal_deadline_6h')?.secondsLeft).toBeLessThanOrEqual(6 * H);

    await anvil.warp(5 * 60); // the next cycle, five minutes later: no repeat within the hour
    expect(deadlineAlerts((await cycle()).alerts)).toEqual([]);
    await anvil.warp(H); // still unrevealed an hour later: reminded once
    expect(deadlineAlerts((await cycle()).alerts)).toEqual([['reveal_deadline_6h', 'high', 'S4-0001']]);

    await warpTo(s4RevealBy - BigInt(H));
    const critical = await cycle();
    expect(deadlineAlerts(critical.alerts)).toEqual([['reveal_deadline_1h', 'critical', 'S4-0001']]);
    expect(critical.alerts.find((a) => a.code === 'reveal_deadline_1h')?.message).toMatch(
      /S4-0001 \(S4\) must be revealed within 1h .* or it expires as a MISS; state: opening_missing/,
    );
    await anvil.warp(11 * 60); // critical alerts repeat every ten minutes
    expect(deadlineAlerts((await cycle()).alerts)).toEqual([['reveal_deadline_1h', 'critical', 'S4-0001']]);
    expect((await onchain(s4, 'S4-0001')).outcome).toBe(0); // still open
  });

  it('expiry sweeper: dry-runs and expires a call that is past revealBy, exactly once', async () => {
    await anvil.warp(Number(s4RevealBy - (await chainTime())));
    // at revealBy itself the reveal window is still open: nothing to expire yet
    expect((await cycle()).byLabel('S4-0001')).toMatchObject({ phase: 'revealable', action: 'opening_missing' });

    await anvil.warp(1);
    const observe = await cycle({ queue: null });
    expect(observe.byLabel('S4-0001')).toMatchObject({ phase: 'expirable', action: 'would_expire' });
    expect((await onchain(s4, 'S4-0001')).outcome).toBe(0);

    const { byLabel, alerts } = await cycle();
    expect(byLabel('S4-0001')).toMatchObject({ phase: 'expirable', action: 'expired', outcome: 'EXPIRED' });
    expect(outcomeName((await onchain(s4, 'S4-0001')).outcome)).toBe('EXPIRED');
    expect(await scorecard(s4)).toEqual({ sealedCalls: 1n, hits: 0n, misses: 1n, flats: 0n, voids: 0n, expiries: 1n });
    // the Expired event names the keeper EOA as the caller
    const receipt = await anvil.client.getTransactionReceipt({ hash: byLabel('S4-0001')?.tx ?? '0x' });
    expect(receipt.from.toLowerCase()).toBe(keeperEoa.toLowerCase());
    // reported once, as critical (already raised by the observe-only cycle above)
    expect([...observe.alerts, ...alerts].filter((a) => a.code === 'call_past_deadline')).toMatchObject([
      { severity: 'critical', label: 'S4-0001', strategy: 'S4' },
    ]);

    const after = await cycle();
    expect(after.report.results).toEqual([]);
    expect(after.alerts).toEqual([]);
  });

  it('never wrote a salt to the log or to an alert, in any of the above', () => {
    const output = `${cap.lines.join('\n')}\n${JSON.stringify(sink.alerts)}`.toLowerCase();
    const salts = ['RC-0001', 'RC-0002', 'RC-0003', 'RC-0004', 'S3-0001'].map((label) => stored(label).salt);
    expect(salts).toHaveLength(5);
    for (const salt of salts) expect(output).not.toContain(salt.slice(2));
    expect(output).not.toContain('[redacted]'); // and nothing even had to be redacted
  });

  describe('as the command on a server: keystore signer through cast, config file, state directory', () => {
    let configFile: string;
    let hookLog: string;
    let senderAddress: Address;
    let afAddress: Address;

    const jsonLines = (lines: string[]) => lines.map((l) => JSON.parse(l) as Record<string, unknown>);
    const poc = async (...args: string[]) => {
      const io = testIo();
      await run(['keeper', ...args, '--network', 'local', '--deployments', dep.dir, '--config', configFile], io);
      return jsonLines(io.lines);
    };

    beforeAll(async () => {
      // A fresh random key, generated by cast into an encrypted keystore: no key material in this repository.
      const keystores = join(root, 'keystores');
      const passwordFile = join(root, 'keeper-password');
      mkdirSync(keystores);
      writeFileSync(passwordFile, randomSalt(), { mode: 0o600 });
      const { stdout } = await exec(cast, [
        'wallet',
        'new',
        keystores,
        'keeper',
        '--unsafe-password',
        readFileSync(passwordFile, 'utf8'),
      ]);
      senderAddress = (/0x[0-9a-fA-F]{40}/.exec(stdout)?.[0] ?? '0x') as Address;
      // A fourth strategy whose sealer EOA is a keystore too, for `poc keeper seal`.
      const af = await exec(cast, [
        'wallet',
        'new',
        keystores,
        'af-sealer',
        '--unsafe-password',
        readFileSync(passwordFile, 'utf8'),
      ]);
      afAddress = (/0x[0-9a-fA-F]{40}/.exec(af.stdout)?.[0] ?? '0x') as Address;
      const test = createTestClient({ mode: 'anvil', transport: http(anvil.rpcUrl) });
      for (const address of [senderAddress, afAddress]) await test.setBalance({ address, value: parseEther('10') });
      StoreKey.generate(join(root, 'AF.key'));

      hookLog = join(root, 'alerts.jsonl');
      const hook = join(root, 'alert-hook.mjs');
      writeFileSync(
        hook,
        `import { appendFileSync } from 'node:fs';
let text = '';
process.stdin.on('data', (c) => (text += c));
process.stdin.on('end', () => appendFileSync(process.argv[2], text));
`,
      );
      configFile = join(root, 'keeper.json');
      writeFileSync(
        configFile,
        JSON.stringify({
          chainId: 31337,
          contract: dep.poc,
          stateDir: join(root, 'cli-state'),
          sender: { address: senderAddress, keystore: join(keystores, 'keeper'), passwordFile },
          publishers: [
            ...config.publishers.map(({ name, prefix, address, store, keyFile }) => ({
              name,
              prefix,
              address,
              store,
              keyFile,
            })),
            {
              name: 'AudaceFi',
              prefix: 'AF',
              address: afAddress,
              store: join(root, 'openings', 'AF'),
              keyFile: join(root, 'AF.key'),
              sealer: { keystore: join(keystores, 'af-sealer'), passwordFile },
            },
          ],
          alertCommands: [[process.execPath, hook, hookLog]],
          ghostAfter: '10m',
        }),
      );
    });

    it('poc keeper run: reveals a due call with the keystore key and records a heartbeat', async () => {
      await push('ETH', '3200');
      await anvil.warp(60);
      clock.now = await chainTime();
      const sealed = await sealFor('S3', s3Queue, { asset: 'ETH', direction: UP });
      await anvil.warp(30);
      await push('ETH', '3300');
      await anvil.warp(4 * H);
      await push('ETH', '3400');

      const dry = await poc('run', '--dry-run');
      expect(dry.find((l) => l.event === 'call')).toMatchObject({ label: 'S3-0002', action: 'would_reveal' });
      expect(await nonceOf(senderAddress)).toBe(0);

      const lines = await poc('run');
      expect(lines.find((l) => l.event === 'keeper_started')).toMatchObject({ sender: senderAddress, dryRun: false });
      expect(lines.find((l) => l.event === 'call')).toMatchObject({
        label: 'S3-0002',
        action: 'revealed',
        outcome: 'HIT',
      });
      expect(lines.find((l) => l.event === 'cycle_done')).toMatchObject({ counts: { revealed: 1 }, alerts: 0 });
      const call = await onchain(s3, 'S3-0002');
      expect(outcomeName(call.outcome)).toBe('HIT');
      expect(await nonceOf(senderAddress)).toBe(1);
      const output = JSON.stringify(lines);
      expect(output).not.toContain(sealed.salt.slice(2));

      const state = join(root, 'cli-state');
      expect(JSON.parse(readFileSync(join(state, 'heartbeat.json'), 'utf8'))).toMatchObject({
        dryRun: false,
        counts: { revealed: 1 },
      });
      expect(existsSync(join(state, 'keeper.lock'))).toBe(false); // released
    });

    it('poc keeper run refuses to start a second keeper on the same state directory', async () => {
      writeFileSync(join(root, 'cli-state', 'keeper.lock'), '1\n');
      await expect(poc('run')).rejects.toThrow(/another keeper \(pid 1\) is running/);
      writeFileSync(join(root, 'cli-state', 'keeper.lock'), '2147483646\n'); // a crashed keeper's lock
      await poc('run', '--dry-run');
    });

    it('poc keeper reconcile: exits with a check failure and pages through the alert hook', async () => {
      const io = testIo();
      const failing = run(
        ['keeper', 'reconcile', '--network', 'local', '--deployments', dep.dir, '--config', configFile],
        io,
      );
      await expect(failing).rejects.toThrow(CheckFailedError);
      await expect(failing).rejects.toThrow(/reconciliation: 1 finding\(s\) need action/);
      const findings = jsonLines(io.lines).filter((l) => l.event === 'finding');
      expect(findings.map((f) => `${String(f.severity)}:${String(f.code)}:${String(f.label)}`).sort()).toEqual([
        'high:ghost_opening:RC-0003',
        'info:missing_opening_settled:S4-0001',
        'warning:label_gap:RC-0003',
      ]);
      const paged = readFileSync(hookLog, 'utf8')
        .trim()
        .split('\n')
        .map((l) => JSON.parse(l) as Record<string, unknown>);
      expect(paged).toMatchObject([
        {
          kind: 'poc-keeper-alert',
          code: 'reconcile_ghost_opening',
          severity: 'high',
          label: 'RC-0003',
          chainId: 31337,
        },
      ]);
    });

    it('poc keeper feed-check: passes on fresh feeds and fails with exit code 3 on a stale one', async () => {
      await push('BTC', '66300');
      await push('ETH', '3410');
      const args = ['keeper', 'feed-check', '--network', 'local', '--deployments', dep.dir];
      const fresh = testIo();
      await run(args, fresh);
      expect(jsonLines(fresh.lines).map((l) => [l.asset, l.fresh])).toEqual([
        ['BTC', true],
        ['ETH', true],
      ]);
      await anvil.warp(31 * 60);
      await push('ETH', '3420');
      const stale = testIo();
      await expect(run(args, stale)).rejects.toThrow(/stale feed: BTC; do not seal/);
      expect(jsonLines(stale.lines).map((l) => [l.asset, l.fresh, l.reason])).toEqual([
        ['BTC', false, 'stale'],
        ['ETH', true, undefined],
      ]);
      await run([...args, '--asset', 'ETH'], testIo());
      await run([...args, '--max-feed-age', '2h'], testIo());

      // the built command maps the check failure to exit code 3
      const main = new URL('../dist/main.js', import.meta.url);
      if (!existsSync(main)) throw new Error('build first: npm run build');
      await expect(exec(process.execPath, [main.pathname, ...args])).rejects.toMatchObject({
        code: 3,
        stderr: expect.stringContaining('stale feed: BTC') as unknown,
      });
    });

    it('poc keeper seal: guarded, stored first, signed by the strategy keystore, Sealed event verified', async () => {
      const args = ['seal', '--publisher', 'AF', '--asset', 'BTC', '--direction', 'up', '--horizon', '4h'];
      // BTC is stale at this point (see the feed check above): the seal is refused and leaves no trace
      await expect(poc(...args)).rejects.toThrow(/stale feed: .* refusing to seal/);
      expect(existsSync(join(root, 'openings', 'AF'))).toBe(false);
      expect(await nonceOf(afAddress)).toBe(0);

      await push('BTC', '66400');
      const lines = await poc(...args);
      const sealed = lines.find((l) => l.event === 'sealed');
      expect(sealed).toMatchObject({ strategy: 'AudaceFi', label: 'AF-0001' });
      expect(JSON.stringify(lines)).not.toMatch(/BTC|direction|"up"/);
      const call = await onchain(afAddress, 'AF-0001');
      expect(call.sealedAt).toBeGreaterThan(0n);
      const store = new OpeningStore(join(root, 'openings', 'AF'), StoreKey.load(join(root, 'AF.key')));
      expect(store.all().entries).toMatchObject([
        { label: 'AF-0001', state: 'sealed', commitment: call.commitment, publisher: afAddress, sealTx: sealed?.tx },
      ]);
      // a strategy cannot seal under another strategy's prefix
      await expect(poc(...args, '--label', 'RC-0099')).rejects.toThrow(
        /AudaceFi seals under AF-<number>, not "RC-0099"/,
      );
      await expect(
        poc('seal', '--publisher', 'RC', '--asset', 'BTC', '--direction', 'up', '--horizon', '4h'),
      ).rejects.toThrow(/no "sealer" keystore for v2.1/);
    });

    it('poc seal (interactive path) applies the same stale-feed guard', async () => {
      const vault = await Vault.create(join(tmp('vault'), 'vault.json'), 'correct horse battery staple', {
        N: 2 ** 14,
        r: 8,
        p: 1,
      });
      const options: SealOptions = {
        asset: 'ETH',
        direction: UP,
        horizon: BigInt(4 * H),
        from: rc,
        labelPrefix: 'RC',
        revealWindow: BigInt(WINDOW),
        yes: true,
      };
      await anvil.warp(31 * 60);
      const signer = new UnlockedSigner(anvil.rpcUrl);
      await expect(seal(ctx, signer, vault, { ...options, maxFeedAge: 1800n }, testIo())).rejects.toThrow(
        StaleFeedError,
      );
      expect(vault.entries).toEqual([]); // refused before anything was written or sent
    });

    it('poc keeper import-vault: moves a laptop vault into the server stores, once', async () => {
      const password = 'correct horse battery staple';
      const vaultFile = join(tmp('vault'), 'vault.json');
      const vault = await Vault.create(vaultFile, password, { N: 2 ** 14, r: 8, p: 1 });
      const entry: VaultEntry = {
        chainId: 31337,
        contract: getAddress(dep.poc),
        publisher: rc,
        callId: labelToCallId('RC-0050'),
        label: 'RC-0050',
        asset: 'ETH',
        feed: getAddress(dep.eth),
        direction: DOWN,
        salt: randomSalt(),
        horizon: '14400',
        revealBy: '1900000000',
        createdAt: new Date().toISOString(),
        state: 'prepared',
      };
      vault.put(entry);
      vault.put({ ...entry, chainId: 1990, callId: labelToCallId('RC-0051'), label: 'RC-0051' }); // another network
      const importVault = async () => {
        const io = testIo({ password });
        await run(
          [
            'keeper',
            'import-vault',
            '--network',
            'local',
            '--deployments',
            dep.dir,
            '--config',
            configFile,
            '--vault',
            vaultFile,
          ],
          io,
        );
        return jsonLines(io.lines).find((l) => l.event === 'vault_imported');
      };
      expect(await importVault()).toMatchObject({ imported: 1, alreadyInStore: 0, otherNetworkOrPublisher: 1 });
      expect(stored('RC-0050')).toMatchObject({
        salt: entry.salt,
        direction: DOWN,
        state: 'prepared',
        label: 'RC-0050',
      });
      expect(await importVault()).toMatchObject({ imported: 0, alreadyInStore: 1 });
    });

    it('refuses a config for another contract, a wrong keystore address and a readable password file', async () => {
      const original = readFileSync(configFile, 'utf8');
      const edit = (change: (c: { contract: string; sender: { address: string; passwordFile: string } }) => void) => {
        const c = JSON.parse(original) as { contract: string; sender: { address: string; passwordFile: string } };
        change(c);
        writeFileSync(configFile, JSON.stringify(c));
      };
      try {
        edit((c) => (c.contract = dep.btc));
        await expect(poc('run')).rejects.toThrow(
          /the keeper config is for chain 31337, contract .* --network local is/,
        );
        edit((c) => (c.sender.address = admin));
        await expect(poc('run')).rejects.toThrow(/keystore .* is 0x[0-9a-fA-F]{40}, not the configured/);
        if (process.platform !== 'win32') {
          chmodSync(join(root, 'keeper-password'), 0o644);
          writeFileSync(configFile, original);
          await expect(poc('run')).rejects.toThrow(/keystore password file .* is readable by other users/);
        }
      } finally {
        chmodSync(join(root, 'keeper-password'), 0o600);
        writeFileSync(configFile, original);
      }
    });
  });
});
