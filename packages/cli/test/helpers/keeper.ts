import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { computeCommitment, labelToCallId, randomSalt, UP, type Direction } from '@proof-of-call/core';
import type { Address } from 'viem';
import type { Alert, AlertSink } from '../../src/keeper/alerts.js';
import { jsonLogger, Redactor, type Logger } from '../../src/keeper/log.js';
import type { StoredOpening } from '../../src/keeper/openingStore.js';

export const CONTRACT: Address = '0x1A65F498f185faDe788204F1f67Be1aCAaE3E079';
export const BTC_FEED: Address = '0x9E596d809a20A272c788726f592c0d1629755440';
export const RC: Address = '0x00000000000000000000000000000000000000A1';
export const S3: Address = '0x00000000000000000000000000000000000000b2';

export const tmp = (prefix: string) => mkdtempSync(join(tmpdir(), `poc-${prefix}-`));

/** A valid opening as the sealer writes it (random salt, commitment computed). */
export function opening(label: string, over: Partial<StoredOpening> = {}): StoredOpening {
  const base = {
    chainId: 1990,
    contract: CONTRACT,
    publisher: RC,
    callId: labelToCallId(label),
    feed: BTC_FEED,
    direction: UP as Direction,
    salt: randomSalt(),
    ...over,
  };
  return {
    ...base,
    label,
    commitment: computeCommitment(base),
    horizon: '14400',
    revealBy: '1800100000',
    createdAt: '2026-12-21T10:00:00.000Z',
    state: 'prepared',
    ...over,
  };
}

export interface Capture {
  redactor: Redactor;
  log: Logger;
  /** Every log line, as written. */
  lines: string[];
  /** Parsed log lines of one event. */
  events(event: string): Record<string, unknown>[];
}

export function capture(): Capture {
  const redactor = new Redactor();
  const lines: string[] = [];
  return {
    redactor,
    lines,
    log: jsonLogger((line) => lines.push(line), redactor),
    events: (event) =>
      lines.map((l) => JSON.parse(l) as Record<string, unknown>).filter((entry) => entry.event === event),
  };
}

export function memorySink(): AlertSink & { alerts: Alert[] } {
  const sink = {
    name: 'memory',
    alerts: [] as Alert[],
    deliver: (alert: Alert) => {
      sink.alerts.push(alert);
      return Promise.resolve();
    },
  };
  return sink;
}
