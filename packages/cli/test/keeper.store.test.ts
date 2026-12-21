import { chmodSync, existsSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { inspect } from 'node:util';
import { DOWN, labelToCallId } from '@proof-of-call/core';
import { describe, expect, it } from 'vitest';
import { describeError, jsonLogger, Redactor } from '../src/keeper/log.js';
import {
  openingFileName,
  OpeningStore,
  OpeningUnreadableError,
  parseStoredOpening,
  StoreKey,
} from '../src/keeper/openingStore.js';
import { opening, RC, S3, tmp } from './helpers/keeper.js';

const posix = process.platform !== 'win32';

function newStore() {
  const dir = tmp('store');
  const keyFile = join(dir, 'store.key');
  const key = StoreKey.generate(keyFile);
  return { dir: join(dir, 'openings'), keyFile, key, store: new OpeningStore(join(dir, 'openings'), key) };
}

describe('opening store key', () => {
  it('is created 0600, never overwritten, and loads back as the same key', () => {
    const { keyFile, key } = newStore();
    if (posix) expect(statSync(keyFile).mode & 0o777).toBe(0o600);
    expect(readFileSync(keyFile, 'utf8')).toMatch(/^[0-9a-f]{64}\n$/);
    expect(() => StoreKey.generate(keyFile)).toThrow(/EEXIST/);
    expect(StoreKey.load(keyFile).id).toBe(key.id);
  });

  it.runIf(posix)('refuses a key file other users can read', () => {
    const { keyFile } = newStore();
    chmodSync(keyFile, 0o640);
    expect(() => StoreKey.load(keyFile)).toThrow(/readable by other users; run: chmod 600/);
  });

  it('refuses a malformed key file', () => {
    const path = join(tmp('key'), 'bad.key');
    writeFileSync(path, 'not a key\n', { mode: 0o600 });
    expect(() => StoreKey.load(path)).toThrow(/expected 64 hex digits/);
    expect(() => StoreKey.load(join(tmp('key'), 'missing.key'))).toThrow(/does not exist/);
  });

  it('never shows the key when printed, logged or serialised', () => {
    const { keyFile, key } = newStore();
    const secret = readFileSync(keyFile, 'utf8').trim();
    for (const text of [inspect(key), JSON.stringify({ key }), key.toJSON(), inspect({ nested: { key } })]) {
      expect(text).not.toContain(secret);
      expect(text).toContain(key.id);
    }
    expect(Object.keys(key)).toEqual(['id']);
  });
});

describe('OpeningStore', () => {
  it('stores each opening encrypted, one 0600 file per call, and reads it back', () => {
    const { dir, store } = newStore();
    const a = opening('RC-0001');
    const b = opening('S3-0001', { publisher: S3, direction: DOWN });
    store.put(a);
    store.put(b);
    expect(readdirSync(dir).sort()).toEqual([openingFileName(a), openingFileName(b)].sort());
    for (const o of [a, b]) {
      const path = join(dir, openingFileName(o));
      const text = readFileSync(path, 'utf8');
      expect(text).not.toContain(o.salt.slice(2));
      expect(text).not.toContain(o.feed.slice(2));
      expect(text).not.toContain(o.feed.slice(2).toLowerCase());
      expect(text).not.toContain('direction');
      expect(text).not.toContain(o.commitment.slice(2));
      if (posix) expect(statSync(path).mode & 0o777).toBe(0o600);
    }
    expect(store.get(a)).toEqual(a);
    expect(store.get(b)).toEqual(b);
    expect(store.has(a)).toBe(true);
    expect(store.get(opening('RC-0002'))).toBeUndefined();
    expect(
      store
        .keys()
        .map((k) => k.callId)
        .sort(),
    ).toEqual([a.callId, b.callId].sort());
  });

  it('lists keys from file names alone, without decrypting anything', () => {
    const { dir, key, store } = newStore();
    const a = opening('RC-0001');
    store.put(a);
    const seen: string[] = [];
    const watching = new OpeningStore(dir, key, (salt) => seen.push(salt));
    expect(watching.keys()).toEqual([{ chainId: 1990, contract: a.contract, publisher: RC, callId: a.callId }]);
    expect(watching.has(a)).toBe(true);
    expect(seen).toEqual([]);
    watching.get(a);
    expect(seen).toEqual([a.salt]); // decrypted salts are handed to the redactor
  });

  it('updates the bookkeeping of an opening but never replaces the opening itself', () => {
    const { store } = newStore();
    const a = opening('RC-0001');
    store.put(a);
    const sealed = { ...a, state: 'sealed' as const, sealTx: `0x${'ab'.repeat(32)}` as const, sealedAt: '1800000000' };
    store.put(sealed);
    expect(store.get(a)).toEqual(sealed);
    // same call id, another salt: writing it would make the sealed call unrevealable
    expect(() => {
      store.put(opening('RC-0001'));
    }).toThrow(/refusing to replace the stored opening of RC-0001/);
    expect(store.get(a)).toEqual(sealed);
  });

  it('rejects another key, edited bytes and a renamed file, and reports them instead of skipping', () => {
    const { dir, store } = newStore();
    const a = opening('RC-0001');
    const b = opening('RC-0002');
    store.put(a);
    store.put(b);

    const other = new OpeningStore(dir, StoreKey.generate(join(tmp('key'), 'other.key')));
    expect(() => other.get(a)).toThrow(OpeningUnreadableError);
    expect(() => other.get(a)).toThrow(/encrypted with another key/);
    expect(other.all()).toMatchObject({ entries: [], unreadable: [{}, {}] });
    // a store that cannot read a file must not overwrite it either
    expect(() => {
      other.put(opening('RC-0001'));
    }).toThrow(/encrypted with another key/);

    const pathA = join(dir, openingFileName(a));
    const file = JSON.parse(readFileSync(pathA, 'utf8')) as { data: string };
    const bytes = Buffer.from(file.data, 'base64');
    bytes[0] = (bytes[0] ?? 0) ^ 1;
    writeFileSync(pathA, JSON.stringify({ ...file, data: bytes.toString('base64') }));
    expect(() => store.get(a)).toThrow(/authentication failed/);

    // RC-0002's ciphertext under RC-0003's name: the file name is authenticated
    const c = opening('RC-0003');
    renameSync(join(dir, openingFileName(b)), join(dir, openingFileName(c)));
    expect(() => store.get(c)).toThrow(/authentication failed/);
    const listing = store.all();
    expect(listing.entries).toEqual([]);
    expect(listing.unreadable.map((u) => u.file).sort()).toEqual([openingFileName(a), openingFileName(c)].sort());
  });

  it('refuses an opening that does not hash to its commitment', () => {
    const { store } = newStore();
    const a = opening('RC-0001');
    expect(() => {
      store.put({ ...a, direction: DOWN });
    }).toThrow(/does not hash to its recorded commitment/);
    expect(() => parseStoredOpening({ ...a, state: 'revealed' }, 'x')).toThrow(/invalid state/);
    expect(existsSync(store.dir)).toBe(false);
  });

  it('ignores files that are not openings', () => {
    const { dir, store } = newStore();
    store.put(opening('RC-0001'));
    writeFileSync(join(dir, 'README.txt'), 'hello');
    writeFileSync(join(dir, '.tmp-abc'), 'partial write');
    expect(store.keys()).toHaveLength(1);
    expect(store.keys()[0]?.callId).toBe(labelToCallId('RC-0001'));
  });
});

describe('log redaction', () => {
  it('blanks known salts wherever they appear, in any case, with or without 0x', () => {
    const redactor = new Redactor();
    const salt = opening('RC-0001').salt;
    redactor.add(salt);
    redactor.add('0x1234'); // too short to be a secret: ignored, it would blank ordinary numbers
    const lines: string[] = [];
    const log = jsonLogger(
      (l) => lines.push(l),
      redactor,
      () => new Date(0),
    );
    log.error('rpc', { error: `execution reverted, data ${salt.toUpperCase()} and ${salt.slice(2)}`, n: 5n });
    expect(lines).toEqual([
      '{"ts":"1970-01-01T00:00:00.000Z","level":"error","event":"rpc","error":"execution reverted, data [redacted] and [redacted]","n":"5"}',
    ]);
    expect(redactor.apply('nonce 0x1234')).toBe('nonce 0x1234');
  });

  it('describes errors in one short line', () => {
    expect(describeError(new Error('first\n  second   third'))).toBe('first second third');
    expect(describeError('plain')).toBe('plain');
    expect(describeError(new Error('x'.repeat(1000)))).toHaveLength(400);
  });
});
