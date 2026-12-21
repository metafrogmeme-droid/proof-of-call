import { closeSync, existsSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeSync } from 'node:fs';
import { join } from 'node:path';
import { isRecord, type SnapshotStore } from '@proof-of-call/core';

/**
 * The keeper's state directory. Nothing in it is secret and nothing in it is needed for correctness: the lock keeps
 * two keepers from sharing the sender's nonce, the event cache saves RPC calls, and the alert bookkeeping keeps a
 * five-minute loop from repeating the same alert. Deleting the directory only makes the next cycle slower and louder.
 */
export interface KeeperState {
  /** Alert incident key -> unix seconds of the last delivery. */
  alerts: Record<string, number>;
}

const STATE_FILE = 'keeper-state.json';
const LOCK_FILE = 'keeper.lock';
const HEARTBEAT_FILE = 'heartbeat.json';
/** Incidents not seen for this long are forgotten. */
const ALERT_MEMORY = 14 * 86_400;

function writeAtomic(path: string, text: string): void {
  const tmp = `${path}.tmp-${process.pid}`;
  const fd = openSync(tmp, 'w', 0o600);
  try {
    writeSync(fd, text);
  } finally {
    closeSync(fd);
  }
  renameSync(tmp, path);
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM';
  }
}

export class StateDir {
  constructor(readonly dir: string) {
    mkdirSync(dir, { recursive: true, mode: 0o700 });
  }

  /** One keeper per state directory. Returns the release function; a lock left by a dead process is taken over. */
  lock(): () => void {
    const path = join(this.dir, LOCK_FILE);
    const take = () => {
      const fd = openSync(path, 'wx', 0o600);
      try {
        writeSync(fd, `${process.pid}\n`);
      } finally {
        closeSync(fd);
      }
    };
    try {
      take();
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
      const pid = Number(readFileSync(path, 'utf8').trim());
      if (Number.isInteger(pid) && pid > 0 && pid !== process.pid && alive(pid)) {
        throw new Error(`another keeper (pid ${pid}) is running on ${this.dir}`, { cause: err });
      }
      rmSync(path, { force: true });
      take();
    }
    return () => {
      rmSync(path, { force: true });
    };
  }

  load(): KeeperState {
    const state: KeeperState = { alerts: {} };
    try {
      const raw: unknown = JSON.parse(readFileSync(join(this.dir, STATE_FILE), 'utf8'));
      if (isRecord(raw) && isRecord(raw.alerts)) {
        for (const [key, at] of Object.entries(raw.alerts)) {
          if (typeof at === 'number' && Number.isSafeInteger(at)) state.alerts[key] = at;
        }
      }
    } catch {
      // missing or unreadable: start fresh
    }
    return state;
  }

  /**
   * Saves the alert bookkeeping, merged with what another command (the daily reconciliation next to a running
   * keeper) may have saved in the meantime: the later delivery time of each incident wins.
   */
  merge(state: KeeperState): void {
    const now = Math.floor(Date.now() / 1000);
    const alerts = this.load().alerts;
    for (const [key, at] of Object.entries(state.alerts)) alerts[key] = Math.max(alerts[key] ?? 0, at);
    const kept = Object.fromEntries(Object.entries(alerts).filter(([, at]) => now - at < ALERT_MEMORY));
    writeAtomic(join(this.dir, STATE_FILE), `${JSON.stringify({ version: 1, alerts: kept }, null, 2)}\n`);
  }

  /** Written after every completed cycle: point a dead man's switch at its age. */
  heartbeat(summary: Record<string, unknown>): void {
    writeAtomic(join(this.dir, HEARTBEAT_FILE), `${JSON.stringify(summary)}\n`);
  }

  /** File-backed cache for the read layer's syncEvents (only blocks behind the reorg depth are ever stored). */
  eventCache(): SnapshotStore {
    const file = (key: string) => join(this.dir, `cache-${key.replace(/[^A-Za-z0-9]+/g, '-')}.json`);
    return {
      get: (key) => (existsSync(file(key)) ? readFileSync(file(key), 'utf8') : null),
      set: (key, value) => {
        writeAtomic(file(key), value);
      },
    };
  }
}
