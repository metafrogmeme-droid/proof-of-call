import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { Alerter, commandSink, escalationFor, ESCALATIONS, type AlertInput } from '../src/keeper/alerts.js';
import { StateDir } from '../src/keeper/state.js';
import { capture, CONTRACT, memorySink, opening, tmp } from './helpers/keeper.js';

const H = 3600n;
const TARGET = 1_800_000_000n;
/** Mainnet shape: target + maxGap (2 h) + reveal window (24 h). */
const REVEAL_BY = TARGET + 26n * H;

describe('escalation windows', () => {
  const code = (now: bigint) => escalationFor(now, TARGET, REVEAL_BY)?.code ?? null;

  it('is silent before the target and while more than 6 h are left', () => {
    expect(code(TARGET - 1n)).toBeNull();
    expect(code(TARGET)).toBeNull();
    expect(code(REVEAL_BY - 6n * H - 1n)).toBeNull();
  });

  it('raises the high alert from revealBy - 6h and the critical one from revealBy - 1h', () => {
    expect(code(REVEAL_BY - 6n * H)).toBe('reveal_deadline_6h');
    expect(code(REVEAL_BY - 3n * H)).toBe('reveal_deadline_6h');
    expect(code(REVEAL_BY - H - 1n)).toBe('reveal_deadline_6h');
    expect(code(REVEAL_BY - H)).toBe('reveal_deadline_1h');
    expect(code(REVEAL_BY - 1n)).toBe('reveal_deadline_1h');
    expect(code(REVEAL_BY)).toBe('reveal_deadline_1h'); // the contract still accepts a reveal at revealBy itself
    expect(escalationFor(REVEAL_BY - H, TARGET, REVEAL_BY)).toMatchObject({ severity: 'critical', repeat: 600n });
    expect(escalationFor(REVEAL_BY - 6n * H, TARGET, REVEAL_BY)).toMatchObject({ severity: 'high', repeat: 3600n });
  });

  it('stops after revealBy: the call can then only be expired', () => {
    expect(code(REVEAL_BY + 1n)).toBeNull();
  });

  it('a call with a short reveal window is escalated as soon as it is due', () => {
    // minimum window: target + maxGap (2 h) + 2 h
    expect(escalationFor(TARGET, TARGET, TARGET + 4n * H)?.code).toBe('reveal_deadline_6h');
    expect(escalationFor(TARGET - 1n, TARGET, TARGET + 4n * H)).toBeNull();
  });

  it('lists the most urgent level first', () => {
    expect(ESCALATIONS.map((e) => e.within)).toEqual([H, 6n * H]);
  });
});

describe('Alerter', () => {
  const input: AlertInput = { code: 'reveal_deadline_6h', severity: 'high', message: 'RC-0001 must be revealed' };

  function setup(sent: Record<string, number> = {}) {
    const cap = capture();
    const sink = memorySink();
    const clock = { now: 1_800_000_000n };
    const alerter = new Alerter(
      { chainId: 1990, contract: CONTRACT },
      [sink],
      sent,
      cap.log,
      cap.redactor,
      () => clock.now,
    );
    return { cap, sink, clock, alerter, sent };
  }

  it('sends a structured alert to the log and to every sink', async () => {
    const { cap, sink, alerter } = setup();
    expect(await alerter.raise({ ...input, label: 'RC-0001', secondsLeft: 21_600 }, { key: 'k', repeat: 3600n })).toBe(
      true,
    );
    const expected = {
      kind: 'poc-keeper-alert',
      version: 1,
      at: '2027-01-15T08:00:00.000Z',
      chainId: 1990,
      contract: CONTRACT,
      code: 'reveal_deadline_6h',
      severity: 'high',
      message: 'RC-0001 must be revealed',
      label: 'RC-0001',
      secondsLeft: 21_600,
    };
    expect(sink.alerts).toEqual([expected]);
    expect(cap.events('alert')).toMatchObject([{ level: 'error', ...expected }]);
    expect(alerter.raised).toHaveLength(1);
  });

  it('does not repeat an incident before its repeat interval, and never repeats a once-only alert', async () => {
    const { sink, clock, alerter } = setup();
    const every = { key: 'a', repeat: 3600n };
    const once = { key: 'b', repeat: null };
    expect(await alerter.raise(input, every)).toBe(true);
    expect(await alerter.raise(input, once)).toBe(true);
    clock.now += 3599n;
    expect(await alerter.raise(input, every)).toBe(false);
    clock.now += 1n;
    expect(await alerter.raise(input, every)).toBe(true);
    clock.now += 30n * 86_400n;
    expect(await alerter.raise(input, once)).toBe(false);
    expect(sink.alerts).toHaveLength(3);
  });

  it('remembers deliveries across restarts through the state directory', async () => {
    const dir = new StateDir(join(tmp('state'), 'keeper'));
    const first = setup(dir.load().alerts);
    first.clock.now = BigInt(Math.floor(Date.now() / 1000));
    await first.alerter.raise(input, { key: 'k', repeat: 3600n });
    dir.merge({ alerts: first.sent });

    const second = setup(dir.load().alerts);
    second.clock.now = first.clock.now + 60n;
    expect(await second.alerter.raise(input, { key: 'k', repeat: 3600n })).toBe(false);
    expect(second.sink.alerts).toEqual([]);
  });

  it('sends an alert again on the next cycle when a hook failed to deliver it', async () => {
    const cap = capture();
    const good = memorySink();
    let broken = true;
    const flaky = {
      name: 'pager',
      deliver: () => (broken ? Promise.reject(new Error('pager unreachable')) : Promise.resolve()),
    };
    const alerter = new Alerter(
      { chainId: 1990, contract: CONTRACT },
      [flaky, good],
      {},
      cap.log,
      cap.redactor,
      () => 5n,
    );
    expect(await alerter.raise(input, { key: 'k', repeat: null })).toBe(true);
    expect(cap.events('alert_delivery_failed')).toMatchObject([{ sink: 'pager', error: 'pager unreachable' }]);
    broken = false;
    expect(await alerter.raise(input, { key: 'k', repeat: null })).toBe(true); // not marked as sent the first time
    expect(await alerter.raise(input, { key: 'k', repeat: null })).toBe(false);
    expect(good.alerts).toHaveLength(2);
  });

  it('redacts known salts from alerts too', async () => {
    const { cap, sink, alerter } = setup();
    const salt = opening('RC-0001').salt;
    cap.redactor.add(salt);
    await alerter.raise(
      { ...input, message: `rpc echoed ${salt}`, details: { data: salt } },
      { key: 'k', repeat: null },
    );
    expect(JSON.stringify(sink.alerts)).not.toContain(salt.slice(2));
    expect(cap.lines.join('\n')).not.toContain(salt.slice(2));
    expect(sink.alerts[0]?.message).toBe('rpc echoed [redacted]');
  });
});

describe('alert command hook', () => {
  it('runs the program without a shell and passes the alert as one JSON line on stdin', async () => {
    const dir = tmp('hook');
    const script = join(dir, 'hook.mjs');
    const out = join(dir, 'received.jsonl');
    writeFileSync(
      script,
      `import { appendFileSync } from 'node:fs';
let text = '';
process.stdin.on('data', (c) => (text += c));
process.stdin.on('end', () => { appendFileSync(process.argv[2], JSON.stringify({ argv: process.argv.slice(3), text }) + '\\n'); });
`,
    );
    const sink = commandSink([process.execPath, script, out, '$(touch pwned)', '; echo']);
    const alert = {
      kind: 'poc-keeper-alert',
      version: 1,
      at: 'now',
      chainId: 1990,
      contract: CONTRACT,
      code: 'x',
      severity: 'critical',
      message: 'a "quoted" message',
    } as const;
    await sink.deliver(alert);
    const received = JSON.parse(readFileSync(out, 'utf8')) as { argv: string[]; text: string };
    expect(received.argv).toEqual(['$(touch pwned)', '; echo']); // passed literally
    expect(JSON.parse(received.text)).toEqual(alert);
    expect(received.text.endsWith('\n')).toBe(true);
  });

  it('fails when the program fails or does not exist', async () => {
    const alert = {
      kind: 'poc-keeper-alert',
      version: 1,
      at: 'now',
      chainId: 1990,
      contract: CONTRACT,
      code: 'x',
      severity: 'info',
      message: 'm',
    } as const;
    await expect(commandSink([process.execPath, '-e', 'process.exit(7)']).deliver(alert)).rejects.toThrow(
      /exited with code 7/,
    );
    await expect(commandSink(['/nonexistent/poc-alert-hook']).deliver(alert)).rejects.toThrow(/could not run/);
  });
});

describe('state directory', () => {
  it('lets one keeper hold the lock and takes over a lock left by a dead process', () => {
    const path = join(tmp('state'), 'keeper');
    const dir = new StateDir(path);
    const release = dir.lock();
    writeFileSync(join(path, 'keeper.lock'), '1\n'); // held by a live process that is not us (pid 1)
    expect(() => new StateDir(path).lock()).toThrow(/another keeper \(pid 1\) is running/);
    writeFileSync(join(path, 'keeper.lock'), '2147483646\n'); // no such process
    const again = new StateDir(path).lock();
    again();
    release();
    dir.lock()();
  });

  it('starts fresh from a missing or corrupt state file and merges concurrent saves', () => {
    const path = join(tmp('state'), 'keeper');
    const dir = new StateDir(path);
    expect(dir.load()).toEqual({ alerts: {} });
    writeFileSync(join(path, 'keeper-state.json'), '{ not json');
    expect(dir.load()).toEqual({ alerts: {} });
    const now = Math.floor(Date.now() / 1000);
    dir.merge({ alerts: { a: now - 10, old: now - 30 * 86_400 } });
    dir.merge({ alerts: { a: now - 50, b: now } }); // e.g. the reconciliation, started from an older snapshot
    expect(dir.load()).toEqual({ alerts: { a: now - 10, b: now } }); // latest delivery wins; old incidents are dropped
  });

  it('caches events for the read layer and writes a heartbeat', () => {
    const path = join(tmp('state'), 'keeper');
    const dir = new StateDir(path);
    const cache = dir.eventCache();
    expect(cache.get('poc:events:1990:0xabc')).toBeNull();
    cache.set('poc:events:1990:0xabc', '{"v":1}');
    expect(new StateDir(path).eventCache().get('poc:events:1990:0xabc')).toBe('{"v":1}');
    dir.heartbeat({ at: 't', open: 3 });
    expect(JSON.parse(readFileSync(join(path, 'heartbeat.json'), 'utf8'))).toEqual({ at: 't', open: 3 });
  });
});
