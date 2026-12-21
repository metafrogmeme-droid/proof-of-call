import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';
import {
  closeSync,
  existsSync,
  fsyncSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  writeSync,
} from 'node:fs';
import { dirname, join } from 'node:path';
import { inspect } from 'node:util';
import {
  computeCommitment,
  requireAddress,
  requireBytes32,
  requireInteger,
  requireRecord,
  requireString,
  type Direction,
  type Opening,
} from '@proof-of-call/core';
import { getAddress, type Address, type Hex } from 'viem';

/**
 * The encrypted opening store of the sealer service: one file per sealed call, on the server, never on a laptop.
 *
 * An opening (feed, direction, salt) is what reveals a call. Losing it means the call expires as a MISS; leaking it
 * before the horizon gives the call away. So every opening is written here before its seal transaction is sent,
 * encrypted with AES-256-GCM under a random 256-bit key that only the sealer service and the keeper can read
 * (a 0600 key file, e.g. a systemd credential). Files are written atomically and never deleted or replaced by a
 * different opening. File names carry only what is public on chain anyway: chain, contract, publisher and call id.
 */
export interface StoredOpening extends Opening {
  /** Readable call id ("RC-0007"), or null for a raw bytes32 id. */
  label: string | null;
  commitment: Hex;
  /** seconds, decimal string */
  horizon: string;
  /** unix seconds, decimal string */
  revealBy: string;
  createdAt: string;
  /** What the sealer last knew. The chain is the truth: the keeper never relies on this field. */
  state: 'prepared' | 'sealed';
  sealTx?: Hex;
  sealedAt?: string;
}

export interface OpeningKey {
  chainId: number;
  contract: Address;
  publisher: Address;
  callId: Hex;
}

const FORMAT = 'proof-of-call-opening-store';
const KEY_HEX = /^[0-9a-fA-F]{64}$/;
const FILE_NAME = /^opening-(\d+)-(0x[0-9a-f]{40})-(0x[0-9a-f]{40})-(0x[0-9a-f]{64})\.json$/;

function assertPrivateFile(path: string, what: string): void {
  const stat = statSync(path);
  if (!stat.isFile()) throw new Error(`${what} ${path} is not a regular file`);
  if (process.platform !== 'win32' && (stat.mode & 0o077) !== 0) {
    throw new Error(`${what} ${path} is readable by other users; run: chmod 600 ${path}`);
  }
}

/** Reads a small secret file (0600 enforced). Used for the store key; the keystore password file is checked too. */
export function checkPrivateFile(path: string, what: string): void {
  if (!existsSync(path)) throw new Error(`${what} ${path} does not exist`);
  assertPrivateFile(path, what);
}

/**
 * The store's 256-bit key. The bytes never leave this class, and printing or serialising the object shows only a
 * fingerprint.
 */
export class StoreKey {
  readonly #bytes: Buffer;
  /** Fingerprint for diagnostics ("which key encrypted this file"); says nothing about the key itself. */
  readonly id: string;

  private constructor(bytes: Buffer) {
    this.#bytes = bytes;
    this.id = createHash('sha256').update(`${FORMAT}:key-id:`).update(bytes).digest('hex').slice(0, 16);
  }

  /** Loads a key file: 64 hex digits, readable by its owner only. */
  static load(path: string): StoreKey {
    checkPrivateFile(path, 'opening store key');
    const text = readFileSync(path, 'utf8').trim();
    if (!KEY_HEX.test(text)) throw new Error(`opening store key ${path}: expected 64 hex digits (poc keeper keygen)`);
    return new StoreKey(Buffer.from(text, 'hex'));
  }

  /** Creates a new random key file (0600). Never overwrites, never prints the key. */
  static generate(path: string): StoreKey {
    const bytes = randomBytes(32);
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    const fd = openSync(path, 'wx', 0o600);
    try {
      writeSync(fd, `${bytes.toString('hex')}\n`);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    return new StoreKey(bytes);
  }

  encrypt(plain: string, aad: string): { iv: string; tag: string; data: string } {
    const iv = randomBytes(12);
    const cipher = createCipheriv('aes-256-gcm', this.#bytes, iv);
    cipher.setAAD(Buffer.from(aad));
    const data = Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()]);
    return { iv: iv.toString('base64'), tag: cipher.getAuthTag().toString('base64'), data: data.toString('base64') };
  }

  decrypt(box: { iv: string; tag: string; data: string }, aad: string): string {
    const decipher = createDecipheriv('aes-256-gcm', this.#bytes, Buffer.from(box.iv, 'base64'));
    decipher.setAAD(Buffer.from(aad));
    decipher.setAuthTag(Buffer.from(box.tag, 'base64'));
    return Buffer.concat([decipher.update(Buffer.from(box.data, 'base64')), decipher.final()]).toString('utf8');
  }

  toJSON(): string {
    return `[StoreKey ${this.id}]`;
  }

  [inspect.custom](): string {
    return this.toJSON();
  }
}

export function openingFileName(key: OpeningKey): string {
  return `opening-${key.chainId}-${key.contract.toLowerCase()}-${key.publisher.toLowerCase()}-${key.callId.toLowerCase()}.json`;
}

function parseFileName(name: string): OpeningKey | null {
  const m = FILE_NAME.exec(name);
  if (!m) return null;
  const [, chainId = '', contract = '', publisher = '', callId = ''] = m;
  return {
    chainId: Number(chainId),
    contract: getAddress(contract),
    publisher: getAddress(publisher),
    callId: callId as Hex,
  };
}

function decimal(value: unknown, field: string): string {
  const s = requireString(value, field);
  if (!/^\d+$/.test(s)) throw new Error(`${field}: expected a decimal integer`);
  return s;
}

/** Validates an opening read from the store (or about to be written) and checks that it hashes to its commitment. */
export function parseStoredOpening(value: unknown, where: string): StoredOpening {
  const e = requireRecord(value, where);
  if (e.direction !== 1 && e.direction !== 2) throw new Error(`${where}: invalid direction`);
  if (e.state !== 'prepared' && e.state !== 'sealed') throw new Error(`${where}: invalid state`);
  const direction: Direction = e.direction;
  const opening: StoredOpening = {
    chainId: requireInteger(e.chainId, `${where}.chainId`),
    contract: requireAddress(e.contract, `${where}.contract`),
    publisher: requireAddress(e.publisher, `${where}.publisher`),
    callId: requireBytes32(e.callId, `${where}.callId`),
    feed: requireAddress(e.feed, `${where}.feed`),
    direction,
    salt: requireBytes32(e.salt, `${where}.salt`),
    label: e.label === null || e.label === undefined ? null : requireString(e.label, `${where}.label`),
    commitment: requireBytes32(e.commitment, `${where}.commitment`),
    horizon: decimal(e.horizon, `${where}.horizon`),
    revealBy: decimal(e.revealBy, `${where}.revealBy`),
    createdAt: requireString(e.createdAt, `${where}.createdAt`),
    state: e.state,
  };
  if (e.sealTx !== undefined) opening.sealTx = requireBytes32(e.sealTx, `${where}.sealTx`);
  if (e.sealedAt !== undefined) opening.sealedAt = decimal(e.sealedAt, `${where}.sealedAt`);
  if (computeCommitment(opening) !== opening.commitment) {
    throw new Error(`${where}: the opening does not hash to its recorded commitment`);
  }
  return opening;
}

export class OpeningUnreadableError extends Error {
  constructor(
    readonly file: string,
    reason: string,
    options?: ErrorOptions,
  ) {
    super(`opening file ${file}: ${reason}`, options);
    this.name = 'OpeningUnreadableError';
  }
}

export interface StoreListing {
  entries: StoredOpening[];
  unreadable: { file: string; reason: string }[];
}

export class OpeningStore {
  /**
   * @param onSecret called with every salt this process decrypts or writes, so the logger can redact it.
   */
  constructor(
    readonly dir: string,
    private readonly key: StoreKey,
    private readonly onSecret: (salt: Hex) => void = () => undefined,
  ) {}

  private path(key: OpeningKey): string {
    return join(this.dir, openingFileName(key));
  }

  /** True if a file for this call exists. Decrypts nothing. */
  has(key: OpeningKey): boolean {
    return existsSync(this.path(key));
  }

  /** The calls this store has files for. Decrypts nothing: file names carry only public data. */
  keys(): OpeningKey[] {
    if (!existsSync(this.dir)) return [];
    return readdirSync(this.dir)
      .sort()
      .flatMap((name) => {
        const key = parseFileName(name);
        return key ? [key] : [];
      });
  }

  /** Decrypts one opening. undefined when there is no file; OpeningUnreadableError when it cannot be trusted. */
  get(key: OpeningKey): StoredOpening | undefined {
    const name = openingFileName(key);
    const path = join(this.dir, name);
    if (!existsSync(path)) return undefined;
    let opening: StoredOpening;
    try {
      const file = requireRecord(JSON.parse(readFileSync(path, 'utf8')), 'file');
      if (file.format !== FORMAT || file.version !== 1) throw new Error('not an opening store file');
      const cipher = requireRecord(file.cipher, 'cipher');
      if (cipher.name !== 'aes-256-gcm') throw new Error('unsupported cipher');
      const keyId = requireString(file.keyId, 'keyId');
      if (keyId !== this.key.id) throw new Error(`encrypted with another key (${keyId}), this key is ${this.key.id}`);
      const box = {
        iv: requireString(cipher.iv, 'cipher.iv'),
        tag: requireString(cipher.tag, 'cipher.tag'),
        data: requireString(file.data, 'data'),
      };
      let plain: string;
      try {
        plain = this.key.decrypt(box, `${FORMAT}:1:${name}`);
      } catch (err) {
        throw new Error('authentication failed (damaged, edited or renamed file)', { cause: err });
      }
      opening = parseStoredOpening(JSON.parse(plain), 'opening');
    } catch (err) {
      throw new OpeningUnreadableError(name, err instanceof Error ? err.message : String(err), { cause: err });
    }
    this.onSecret(opening.salt);
    if (openingFileName(opening) !== name) {
      throw new OpeningUnreadableError(name, 'the content belongs to another call');
    }
    return opening;
  }

  /**
   * Writes an opening: a new file, or an update of the bookkeeping fields (state, sealTx, sealedAt) of an existing
   * one. The opening itself is immutable, because replacing a salt would make the sealed call unrevealable.
   */
  put(entry: StoredOpening): void {
    const checked = parseStoredOpening(entry, 'opening');
    this.onSecret(checked.salt);
    const existing = this.get(checked); // throws rather than overwrite a file that cannot be read
    if (
      existing &&
      (existing.salt !== checked.salt || existing.feed !== checked.feed || existing.direction !== checked.direction)
    ) {
      throw new Error(`refusing to replace the stored opening of ${checked.label ?? checked.callId}`);
    }
    const name = openingFileName(checked);
    const file = {
      format: FORMAT,
      version: 1,
      keyId: this.key.id,
      cipher: { name: 'aes-256-gcm' },
      data: '',
    };
    const box = this.key.encrypt(JSON.stringify(checked), `${FORMAT}:1:${name}`);
    const body = { ...file, cipher: { ...file.cipher, iv: box.iv, tag: box.tag }, data: box.data };
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const tmp = join(this.dir, `.tmp-${randomBytes(6).toString('hex')}`);
    const fd = openSync(tmp, 'wx', 0o600);
    try {
      writeSync(fd, `${JSON.stringify(body, null, 2)}\n`);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    renameSync(tmp, join(this.dir, name));
    syncDir(this.dir);
  }

  /** Decrypts everything (reconciliation). A file that cannot be read is reported, never skipped silently. */
  all(): StoreListing {
    const listing: StoreListing = { entries: [], unreadable: [] };
    for (const key of this.keys()) {
      try {
        const opening = this.get(key);
        if (opening) listing.entries.push(opening);
      } catch (err) {
        if (!(err instanceof OpeningUnreadableError)) throw err;
        listing.unreadable.push({ file: err.file, reason: err.message });
      }
    }
    return listing;
  }
}

/** Makes the rename durable: the opening must survive a crash before its seal transaction is sent. */
function syncDir(dir: string): void {
  try {
    const fd = openSync(dir, 'r');
    try {
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
  } catch {
    // Windows cannot fsync a directory
  }
}
