import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { findPublisher, loadKeeperConfig, parseKeeperConfig } from '../src/keeper/config.js';
import { CONTRACT, RC, S3, tmp } from './helpers/keeper.js';

const SENDER = '0x00000000000000000000000000000000000000c3';
const REPO = fileURLToPath(new URL('../../../', import.meta.url)).replace(/\/$/, '');

function base(): Record<string, unknown> {
  return {
    chainId: 1990,
    contract: CONTRACT,
    stateDir: '/var/lib/poc-keeper/state',
    sender: { address: SENDER, keystore: '/etc/poc/keeper', passwordFile: '/run/creds/keeper-password' },
    publishers: [
      { name: 'v2.1', prefix: 'RC', address: RC, store: '/var/lib/poc/rc', keyFile: '/run/creds/rc.key' },
      {
        name: 'S3',
        prefix: 'S3',
        address: S3,
        store: '/var/lib/poc/s3',
        keyFile: '/run/creds/s3.key',
        sealer: { keystore: '/etc/poc/s3', passwordFile: '/run/creds/s3-password' },
      },
    ],
  };
}
const publishers = (c: Record<string, unknown>) => c.publishers as Record<string, unknown>[];
const parse = (change: (c: Record<string, unknown>) => void) => {
  const c = base();
  change(c);
  return parseKeeperConfig(c, REPO);
};

describe('keeper config', () => {
  it('parses publishers, the sender and the defaults', () => {
    const config = parseKeeperConfig(base(), REPO);
    expect(config).toMatchObject({
      chainId: 1990,
      contract: CONTRACT,
      sender: { address: '0x00000000000000000000000000000000000000C3' },
      alertCommands: [],
      feedMaxAge: 1800n,
      ghostAfter: 1800n,
      receiptTimeoutMs: 180_000,
      minSenderBalance: null,
      maxHeadAge: 600n,
    });
    expect(config.publishers.map((p) => [p.name, p.prefix, p.sealer === null])).toEqual([
      ['v2.1', 'RC', true],
      ['S3', 'S3', false],
    ]);
  });

  it('reads durations, the balance floor and alert commands', () => {
    const config = parse((c) => {
      Object.assign(c, {
        feedMaxAge: '20m',
        ghostAfter: '1h',
        receiptTimeout: '90s',
        maxHeadAge: '5m',
        minSenderBalance: '2.5',
        alertCommands: [['/usr/local/bin/poc-alert', '--channel', 'ops']],
        _note: 'comments start with an underscore',
      });
    });
    expect(config).toMatchObject({
      feedMaxAge: 1200n,
      ghostAfter: 3600n,
      receiptTimeoutMs: 90_000,
      maxHeadAge: 300n,
      minSenderBalance: 2_500_000_000_000_000_000n,
      alertCommands: [['/usr/local/bin/poc-alert', '--channel', 'ops']],
    });
  });

  it('works without a sender (observe-only and reconciliation)', () => {
    expect(parse((c) => delete c.sender).sender).toBeNull();
  });

  it('keeps strategies isolated: one EOA, one label prefix and one name each', () => {
    expect(() => parse((c) => (publishers(c)[1] = { ...publishers(c)[1], address: RC }))).toThrow(
      /address .* is used twice/,
    );
    expect(() => parse((c) => (publishers(c)[1] = { ...publishers(c)[1], prefix: 'rc' }))).toThrow(
      /prefix rc is used twice/,
    );
    expect(() => parse((c) => (publishers(c)[1] = { ...publishers(c)[1], name: 'V2.1' }))).toThrow(
      /name V2.1 is used twice/,
    );
    expect(() => parse((c) => (publishers(c)[0] = { ...publishers(c)[0], prefix: 'RC-' }))).toThrow(
      /1-12 letters or digits/,
    );
  });

  it('refuses to reveal from a sealer key', () => {
    expect(() => parse((c) => (c.sender = { ...(c.sender as object), address: S3 }))).toThrow(
      /is the sealer of S3; reveal and expire from a separate gas-only EOA/,
    );
  });

  it('keeps every secret and state path absolute and outside the repository', () => {
    expect(() => parse((c) => (c.stateDir = 'state'))).toThrow(/stateDir: use an absolute path/);
    expect(() => parse((c) => (c.stateDir = join(REPO, 'state')))).toThrow(/stateDir: keep it outside the repository/);
    expect(() =>
      parse((c) => (publishers(c)[0] = { ...publishers(c)[0], keyFile: join(REPO, 'salts', 'rc.key') })),
    ).toThrow(/keyFile: keep it outside the repository/);
    expect(() => parse((c) => (publishers(c)[0] = { ...publishers(c)[0], store: join(REPO, 'deployments') }))).toThrow(
      /store: keep it outside the repository/,
    );
    expect(() => parse((c) => (c.sender = { ...(c.sender as object), keystore: './keeper' }))).toThrow(/absolute path/);
  });

  it('rejects typos and malformed values instead of ignoring them', () => {
    expect(() => parse((c) => (c.feedMaxAgee = '30m'))).toThrow(/unknown setting "feedMaxAgee"/);
    expect(() => parse((c) => (publishers(c)[0] = { ...publishers(c)[0], privateKey: 'x' }))).toThrow(
      /unknown setting "privateKey"/,
    );
    expect(() => parse((c) => (c.publishers = []))).toThrow(/at least one publisher/);
    expect(() => parse((c) => (c.feedMaxAge = 'soon'))).toThrow(/invalid duration/);
    expect(() => parse((c) => (c.feedMaxAge = 1800))).toThrow(/feedMaxAge: expected a non-empty string/);
    expect(() => parse((c) => (c.alertCommands = ['poc-alert']))).toThrow(/list of argv arrays/);
    expect(() => parse((c) => (c.alertCommands = [['poc-alert']]))).toThrow(/absolute program path/);
    expect(() => parse((c) => (c.contract = '0x1234'))).toThrow(/contract: expected an address/);
  });

  it('finds a publisher by name, prefix or address', () => {
    const config = parseKeeperConfig(base(), REPO);
    expect(findPublisher(config, 'v2.1').prefix).toBe('RC');
    expect(findPublisher(config, 'rc').name).toBe('v2.1');
    expect(findPublisher(config, S3.toLowerCase()).name).toBe('S3');
    expect(() => findPublisher(config, 'S9')).toThrow(/no publisher "S9"/);
  });

  it('loads a file and names it in errors', () => {
    const path = join(tmp('config'), 'keeper.json');
    writeFileSync(path, JSON.stringify(base()));
    expect(loadKeeperConfig(path).publishers).toHaveLength(2);
    writeFileSync(path, '{ nope');
    expect(() => loadKeeperConfig(path)).toThrow(new RegExp(`keeper config ${path.replace(/[.\\]/g, '\\$&')}`));
  });

  it('the documented example is a valid config for the five strategies on mainnet', () => {
    const text = readFileSync(new URL('../../../docs/keeper/keeper.example.json', import.meta.url), 'utf8');
    // As shipped it must not start: nobody should run the keeper against placeholder addresses.
    expect(() => parseKeeperConfig(JSON.parse(text), REPO)).toThrow(/address: expected an address/);
    let n = 0;
    const example: unknown = JSON.parse(
      text.replace(/0xREPLACE_WITH_[A-Z0-9_]+_ADDRESS/g, () => `0x${(++n).toString(16).padStart(2, '0').repeat(20)}`),
    );
    expect(n).toBe(6);
    const config = parseKeeperConfig(example, REPO);
    expect(config.chainId).toBe(1990);
    expect(config.contract).toBe(CONTRACT);
    expect(config.publishers.map((p) => `${p.name}:${p.prefix}`)).toEqual([
      'v2.1:RC',
      'S3:S3',
      'S4:S4',
      'AudaceFi:AF',
      'ChartReader:CR',
    ]);
    expect(config.feedMaxAge).toBe(1800n);
  });
});
