import { readFileSync } from 'node:fs';
import { isAbsolute, resolve, sep } from 'node:path';
import {
  DEFAULT_MAX_FEED_AGE,
  isRecord,
  parseDuration,
  requireAddress,
  requireInteger,
  requireRecord,
  requireString,
} from '@proof-of-call/core';
import { getAddress, parseEther, type Address } from 'viem';
import { DEFAULT_DEPLOYMENTS_DIR } from '../context.js';

/**
 * The keeper's configuration file. It holds no secrets, only addresses and the paths of secret files (keystores,
 * password files, opening store keys), so it can be reviewed and kept in a private ops repository.
 */
export interface KeystoreRef {
  /** Foundry/geth JSON keystore file (encrypted). */
  keystore: string;
  /** File holding the keystore password (0600, e.g. a systemd credential). */
  passwordFile: string;
}

export interface SenderConfig extends KeystoreRef {
  address: Address;
}

export interface PublisherConfig {
  /** Strategy name for logs and alerts ("v2.1", "S3", ...). */
  name: string;
  /** Call label prefix this strategy seals under ("RC" -> RC-0001). One prefix per sealer EOA. */
  prefix: string;
  /** The strategy's hot sealer EOA: the publisher of its calls. */
  address: Address;
  /** Directory of this strategy's encrypted opening store. */
  store: string;
  /** Key file of that store. */
  keyFile: string;
  /** Only needed by `poc keeper seal`: the sealer EOA's keystore. The reveal keeper never opens it. */
  sealer: KeystoreRef | null;
}

export interface KeeperConfig {
  chainId: number;
  contract: Address;
  /** Non-secret keeper state: lock file, event cache, alert bookkeeping. */
  stateDir: string;
  /** The gas-only EOA that sends reveal() and expire(). Anyone may send them, so this is never a sealer key. */
  sender: SenderConfig | null;
  publishers: readonly PublisherConfig[];
  /** Commands run for every alert, with the alert as JSON on stdin (argv arrays, no shell). */
  alertCommands: readonly (readonly string[])[];
  /** Seconds. A seal is refused when the feed's latest round is older. */
  feedMaxAge: bigint;
  /** Seconds a prepared opening may wait for its seal before reconciliation calls it a ghost. */
  ghostAfter: bigint;
  /** Milliseconds to wait for a receipt before a transaction is reported as unconfirmed. */
  receiptTimeoutMs: number;
  /** Warn when the sender holds less than this (wei); null: ten transactions at the current gas price. */
  minSenderBalance: bigint | null;
  /** Seconds the chain head may lag behind this machine's clock before the RPC is reported as stale. */
  maxHeadAge: bigint;
}

export const KNOWN_KEYS = [
  'chainId',
  'contract',
  'stateDir',
  'sender',
  'publishers',
  'alertCommands',
  'feedMaxAge',
  'ghostAfter',
  'receiptTimeout',
  'minSenderBalance',
  'maxHeadAge',
] as const;

const PREFIX = /^[A-Za-z0-9]{1,12}$/;
const REPO_ROOT = resolve(DEFAULT_DEPLOYMENTS_DIR, '..');

/** Secret and state files must be absolute paths outside the repository checkout: nothing can then be committed. */
export function outsideRepo(value: unknown, field: string, repoRoot: string = REPO_ROOT): string {
  const path = requireString(value, field);
  if (!isAbsolute(path)) throw new Error(`${field}: use an absolute path`);
  const resolved = resolve(path);
  if ((resolved + sep).startsWith(repoRoot + sep)) throw new Error(`${field}: keep it outside the repository`);
  return resolved;
}

function duration(value: unknown, field: string, fallback: bigint): bigint {
  if (value === undefined) return fallback;
  const seconds = parseDuration(requireString(value, field));
  if (seconds <= 0n) throw new Error(`${field}: must be positive`);
  return seconds;
}

function keystoreRef(value: unknown, field: string, repoRoot: string): KeystoreRef {
  const r = requireRecord(value, field);
  return {
    keystore: outsideRepo(r.keystore, `${field}.keystore`, repoRoot),
    passwordFile: outsideRepo(r.passwordFile, `${field}.passwordFile`, repoRoot),
  };
}

function unknownKeys(record: Record<string, unknown>, known: readonly string[], where: string): void {
  // A leading underscore marks a comment ("_note": "...").
  const extra = Object.keys(record).filter((k) => !known.includes(k) && !k.startsWith('_'));
  if (extra.length > 0) throw new Error(`${where}: unknown setting ${extra.map((k) => `"${k}"`).join(', ')}`);
}

export function parseKeeperConfig(value: unknown, repoRoot: string = REPO_ROOT): KeeperConfig {
  const c = requireRecord(value, 'keeper config');
  unknownKeys(c, KNOWN_KEYS, 'keeper config');

  if (!Array.isArray(c.publishers) || c.publishers.length === 0) {
    throw new Error('keeper config.publishers: list at least one publisher');
  }
  const publishers = c.publishers.map((item: unknown, i): PublisherConfig => {
    const where = `keeper config.publishers[${i}]`;
    const p = requireRecord(item, where);
    unknownKeys(p, ['name', 'prefix', 'address', 'store', 'keyFile', 'sealer'], where);
    const prefix = requireString(p.prefix, `${where}.prefix`);
    if (!PREFIX.test(prefix)) throw new Error(`${where}.prefix: 1-12 letters or digits`);
    return {
      name: requireString(p.name, `${where}.name`),
      prefix,
      address: requireAddress(p.address, `${where}.address`),
      store: outsideRepo(p.store, `${where}.store`, repoRoot),
      keyFile: outsideRepo(p.keyFile, `${where}.keyFile`, repoRoot),
      sealer: p.sealer === undefined ? null : keystoreRef(p.sealer, `${where}.sealer`, repoRoot),
    };
  });
  // One EOA per strategy and one label prefix per EOA: a shared key or prefix would let strategies collide.
  for (const field of ['address', 'prefix', 'name'] as const) {
    const seen = new Set<string>();
    for (const p of publishers) {
      const v = p[field].toLowerCase();
      if (seen.has(v)) throw new Error(`keeper config.publishers: ${field} ${p[field]} is used twice`);
      seen.add(v);
    }
  }

  let sender: SenderConfig | null = null;
  if (c.sender !== undefined) {
    const s = requireRecord(c.sender, 'keeper config.sender');
    unknownKeys(s, ['address', 'keystore', 'passwordFile'], 'keeper config.sender');
    sender = {
      address: requireAddress(s.address, 'keeper config.sender.address'),
      ...keystoreRef(s, 'keeper config.sender', repoRoot),
    };
    const clash = publishers.find((p) => getAddress(p.address) === getAddress(s.address as string));
    if (clash) {
      throw new Error(
        `keeper config.sender: ${sender.address} is the sealer of ${clash.name}; reveal and expire from a separate gas-only EOA`,
      );
    }
  }

  const alertCommands = c.alertCommands === undefined ? [] : c.alertCommands;
  if (
    !Array.isArray(alertCommands) ||
    !alertCommands.every(
      (cmd: unknown): cmd is string[] =>
        Array.isArray(cmd) && cmd.length > 0 && cmd.every((a) => typeof a === 'string' && a.length > 0),
    )
  ) {
    throw new Error('keeper config.alertCommands: a list of argv arrays, e.g. [["/usr/local/bin/poc-alert"]]');
  }
  for (const cmd of alertCommands) {
    if (!isAbsolute(cmd[0] ?? '')) throw new Error('keeper config.alertCommands: use an absolute program path');
  }

  let minSenderBalance: bigint | null = null;
  if (c.minSenderBalance !== undefined) {
    minSenderBalance = parseEther(requireString(c.minSenderBalance, 'keeper config.minSenderBalance'));
  }
  const receiptTimeout = duration(c.receiptTimeout, 'keeper config.receiptTimeout', 180n);

  return {
    chainId: requireInteger(c.chainId, 'keeper config.chainId'),
    contract: requireAddress(c.contract, 'keeper config.contract'),
    stateDir: outsideRepo(c.stateDir, 'keeper config.stateDir', repoRoot),
    sender,
    publishers,
    alertCommands,
    feedMaxAge: duration(c.feedMaxAge, 'keeper config.feedMaxAge', DEFAULT_MAX_FEED_AGE),
    ghostAfter: duration(c.ghostAfter, 'keeper config.ghostAfter', 30n * 60n),
    receiptTimeoutMs: Number(receiptTimeout) * 1000,
    minSenderBalance,
    maxHeadAge: duration(c.maxHeadAge, 'keeper config.maxHeadAge', 10n * 60n),
  };
}

export function loadKeeperConfig(path: string): KeeperConfig {
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(path, 'utf8'));
  } catch (err) {
    throw new Error(`keeper config ${path}: ${err instanceof Error ? err.message : String(err)}`, { cause: err });
  }
  if (!isRecord(raw)) throw new Error(`keeper config ${path}: expected a JSON object`);
  return parseKeeperConfig(raw);
}

/** Finds a configured publisher by strategy name, label prefix or address. */
export function findPublisher(config: KeeperConfig, ref: string): PublisherConfig {
  const wanted = ref.toLowerCase();
  const found = config.publishers.find(
    (p) => p.name.toLowerCase() === wanted || p.prefix.toLowerCase() === wanted || p.address.toLowerCase() === wanted,
  );
  if (!found) throw new Error(`no publisher "${ref}" in the keeper config (name, prefix or address)`);
  return found;
}
