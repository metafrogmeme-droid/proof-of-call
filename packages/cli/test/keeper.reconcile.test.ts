import { labelToCallId, type Scorecard } from '@proof-of-call/core';
import { describe, expect, it } from 'vitest';
import type { Hex } from 'viem';
import type { PublisherConfig } from '../src/keeper/config.js';
import type { StoredOpening } from '../src/keeper/openingStore.js';
import { reconcile, type PublisherSnapshot, type SealedView } from '../src/keeper/reconcile.js';
import { CONTRACT, opening, RC, S3 } from './helpers/keeper.js';

const NOW = BigInt(Date.parse('2026-12-21T12:00:00Z') / 1000);
const TX: Hex = `0x${'aa'.repeat(32)}`;
const strategy: PublisherConfig = {
  name: 'v2.1',
  prefix: 'RC',
  address: RC,
  store: '/var/lib/poc/rc',
  keyFile: '/run/creds/rc.key',
  sealer: null,
};
const card = (sealedCalls: number): Scorecard => ({
  sealedCalls: BigInt(sealedCalls),
  hits: 0n,
  misses: 0n,
  flats: 0n,
  voids: 0n,
  expiries: 0n,
});

/** A snapshot in which the given openings are sealed on chain exactly as stored, plus extras. */
function snapshot(
  openings: StoredOpening[],
  over: Partial<PublisherSnapshot> & { unsealed?: string[]; settled?: string[] } = {},
): PublisherSnapshot {
  const unsealed = new Set((over.unsealed ?? []).map((l) => labelToCallId(l)));
  const settled = new Set((over.settled ?? []).map((l) => labelToCallId(l)));
  const onchain = new Map<string, { sealedAt: bigint; commitment: Hex; outcome: number }>();
  const sealed: SealedView[] = [];
  for (const o of openings) {
    if (unsealed.has(o.callId)) {
      onchain.set(o.callId, { sealedAt: 0n, commitment: `0x${'00'.repeat(32)}`, outcome: 0 });
      continue;
    }
    onchain.set(o.callId, { sealedAt: NOW - 3600n, commitment: o.commitment, outcome: settled.has(o.callId) ? 1 : 0 });
    sealed.push({ callId: o.callId, commitment: o.commitment, open: !settled.has(o.callId), tx: TX });
  }
  const all = [...sealed, ...(over.sealed ?? [])];
  return {
    strategy,
    openings,
    unreadable: [],
    strays: [],
    onchain,
    scorecards: { events: card(all.length), contract: card(all.length) },
    ...over,
    sealed: all,
  };
}
const run = (snap: PublisherSnapshot) => reconcile({ now: NOW, ghostAfter: 1800n, publishers: [snap] });
const codes = (snap: PublisherSnapshot) => run(snap).map((f) => `${f.severity}:${f.code}:${f.label ?? ''}`);
const sealedState = { state: 'sealed' as const, sealTx: TX, sealedAt: '1800000000' };

describe('reconciliation: opening store vs chain', () => {
  it('finds nothing when every sealed call has its opening and every opening its call', () => {
    const openings = ['RC-0001', 'RC-0002', 'RC-0003'].map((l) => opening(l, sealedState));
    expect(run(snapshot(openings, { settled: ['RC-0001'] }))).toEqual([]);
  });

  it('reports a seal that was never mined as a ghost, and the hole it leaves in the labels (the RC-0005 case)', () => {
    const openings = ['RC-0004', 'RC-0005', 'RC-0006'].map((l) =>
      opening(l, l === 'RC-0005' ? { sealTx: TX } : sealedState),
    );
    const findings = run(snapshot(openings, { unsealed: ['RC-0005'] }));
    expect(findings.map((f) => `${f.severity}:${f.code}:${f.label ?? ''}`)).toEqual([
      'high:ghost_opening:RC-0005',
      'warning:label_gap:RC-0005',
    ]);
    expect(findings[0]?.message).toMatch(/seal tx 0xaaaa.*never mined.*keep the file/);
    expect(findings[1]?.message).toMatch(/its opening is a ghost in the store/);
    expect(findings[0]).toMatchObject({ strategy: 'v2.1', publisher: RC, callId: labelToCallId('RC-0005') });
  });

  it('gives a fresh seal time to be mined before calling it a ghost', () => {
    const fresh = opening('RC-0001', { createdAt: '2026-12-21T11:45:00Z' }); // 15 minutes old, limit 30
    expect(codes(snapshot([fresh], { unsealed: ['RC-0001'] }))).toEqual(['info:seal_pending:RC-0001']);
    const old = opening('RC-0001', { createdAt: '2026-12-21T11:29:59Z' });
    expect(codes(snapshot([old], { unsealed: ['RC-0001'] }))).toEqual(['high:ghost_opening:RC-0001']);
    // a store that says "sealed" for a call the chain does not have is a ghost all the same (reorg, wrong RPC)
    expect(codes(snapshot([opening('RC-0001', sealedState)], { unsealed: ['RC-0001'] }))).toEqual([
      'high:ghost_opening:RC-0001',
    ]);
  });

  it('notes a seal that was mined although the sealer never saw it confirmed', () => {
    expect(codes(snapshot([opening('RC-0001')]))).toEqual(['info:seal_confirmed_late:RC-0001']);
  });

  it('reports an open call without an opening as critical, a settled one as a note', () => {
    const other = (label: string, open: boolean): SealedView => ({
      callId: labelToCallId(label),
      commitment: `0x${'33'.repeat(32)}`,
      open,
      tx: TX,
    });
    const findings = run(
      snapshot([opening('RC-0001', sealedState)], { sealed: [other('RC-0002', true), other('RC-0003', false)] }),
    );
    expect(findings.map((f) => `${f.severity}:${f.code}:${f.label ?? ''}`)).toEqual([
      'critical:missing_opening:RC-0002',
      'info:missing_opening_settled:RC-0003',
    ]);
    expect(findings[0]?.message).toMatch(/will expire as a MISS unless the opening is imported/);
  });

  it('reports a call sealed on chain with another commitment than the stored opening', () => {
    const o = opening('RC-0001', sealedState);
    const snap = snapshot([o]);
    const onchain = new Map(snap.onchain);
    onchain.set(o.callId, { sealedAt: NOW, commitment: `0x${'44'.repeat(32)}`, outcome: 0 });
    expect(codes({ ...snap, onchain })).toEqual(['critical:commitment_mismatch:RC-0001']);
  });

  it('reports unreadable files and files that belong elsewhere', () => {
    const snap = snapshot([opening('RC-0001', sealedState)], {
      unreadable: [{ file: 'opening-x.json', reason: 'opening file opening-x.json: authentication failed' }],
      strays: [{ chainId: 1983, contract: CONTRACT, publisher: S3, callId: labelToCallId('S3-0001') }],
    });
    expect(codes(snap)).toEqual(['critical:opening_unreadable:', 'warning:stray_opening:S3-0001']);
  });

  it('flags labels outside the strategy prefix (a shared sealer key) and holes in the numbering', () => {
    const openings = ['RC-0001', 'S3-0001', 'RC-0004'].map((l) => opening(l, sealedState));
    expect(codes(snapshot(openings))).toEqual([
      'warning:label_prefix_mismatch:S3-0001',
      'warning:label_gap:RC-0002',
      'warning:label_gap:RC-0003',
    ]);
  });

  it('summarises a very long run of unused labels instead of listing thousands', () => {
    const findings = run(snapshot(['RC-0001', 'RC-0100'].map((l) => opening(l, sealedState))));
    expect(findings).toHaveLength(21);
    expect(findings.at(-1)?.message).toBe('RC: 78 more label numbers were never sealed');
  });

  it('reports when the event scan disagrees with the contract scorecard', () => {
    const snap = snapshot([opening('RC-0001', sealedState)]);
    const findings = run({ ...snap, scorecards: { events: card(1), contract: card(2) } });
    expect(findings.map((f) => `${f.severity}:${f.code}`)).toEqual(['high:event_scan_incomplete']);
    expect(findings[0]?.message).toMatch(/\(1 sealed\) differs from the contract's \(2 sealed\)/);
  });

  it('never puts an opening secret into a finding', () => {
    const o = opening('RC-0005', { sealTx: TX });
    const text = JSON.stringify(run(snapshot([o, opening('RC-0007', sealedState)], { unsealed: ['RC-0005'] })));
    expect(text).not.toContain(o.salt.slice(2));
    expect(text).not.toContain(o.feed);
    expect(text).not.toContain('direction');
  });
});
