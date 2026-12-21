import {
  buildIndex,
  callIdToLabel,
  callsOf,
  labelToCallId,
  readScorecard,
  sameScorecard,
  scorecardOf,
  syncEvents,
  type OnchainCall,
  type Scorecard,
} from '@proof-of-call/core';
import type { Address, Hex } from 'viem';
import { readCall } from '../reads.js';
import type { Severity } from './alerts.js';
import type { PublisherConfig } from './config.js';
import type { OpeningKey, StoredOpening } from './openingStore.js';
import type { KeeperDeps } from './run.js';

/**
 * Daily reconciliation: the encrypted opening store against the Sealed events on chain.
 *
 * It answers the two questions that went wrong in manual operation. Is there an opening whose seal never made it on
 * chain (a ghost, like RC-0005), so that records and label counters drift? And is there a sealed call nobody holds an
 * opening for, which will expire as a MISS? It only reads: findings are reported, nothing is repaired or deleted.
 */
export interface Finding {
  code:
    | 'ghost_opening'
    | 'seal_pending'
    | 'seal_confirmed_late'
    | 'commitment_mismatch'
    | 'missing_opening'
    | 'missing_opening_settled'
    | 'opening_unreadable'
    | 'stray_opening'
    | 'label_prefix_mismatch'
    | 'label_gap'
    | 'event_scan_incomplete';
  severity: Severity;
  strategy: string;
  publisher: Address;
  callId?: Hex;
  label?: string | null;
  message: string;
}

/** A Sealed event of the publisher, with whether the call is still open. */
export interface SealedView {
  callId: Hex;
  commitment: Hex;
  open: boolean;
  tx: Hex;
}

export interface PublisherSnapshot {
  strategy: PublisherConfig;
  /** Every opening the store could decrypt. */
  openings: readonly StoredOpening[];
  unreadable: readonly { file: string; reason: string }[];
  /** Files in this strategy's store that belong to another chain, contract or publisher. */
  strays: readonly OpeningKey[];
  /** Sealed events of this publisher. */
  sealed: readonly SealedView[];
  /** getCall for every opening in the store: the chain's own answer, independent of the event scan. */
  onchain: ReadonlyMap<string, Pick<OnchainCall, 'sealedAt' | 'commitment' | 'outcome'>>;
  scorecards: { events: Scorecard; contract: Scorecard };
}

export interface ReconcileInput {
  /** unix seconds */
  now: bigint;
  /** Seconds a prepared opening may wait for its seal before it is called a ghost. */
  ghostAfter: bigint;
  publishers: readonly PublisherSnapshot[];
}

/** Label holes listed one by one per publisher; the rest is summarised. */
const MAX_LABEL_GAPS = 20;

function createdSeconds(opening: StoredOpening): bigint {
  const ms = Date.parse(opening.createdAt);
  return Number.isFinite(ms) ? BigInt(Math.floor(ms / 1000)) : 0n;
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** Pure comparison, so every case can be unit-tested without a chain. */
export function reconcile(input: ReconcileInput): Finding[] {
  const findings: Finding[] = [];
  for (const snap of input.publishers) {
    const { strategy } = snap;
    const base = { strategy: strategy.name, publisher: strategy.address };
    const add = (code: Finding['code'], severity: Severity, message: string, callId?: Hex) => {
      findings.push({
        code,
        severity,
        ...base,
        ...(callId === undefined ? {} : { callId, label: callIdToLabel(callId) }),
        message,
      });
    };
    const nameOf = (callId: Hex) => callIdToLabel(callId) ?? callId;

    // 1. Every opening in the store against the chain.
    const held = new Set<string>();
    const ghosts = new Set<string>();
    for (const opening of snap.openings) {
      held.add(opening.callId);
      const call = snap.onchain.get(opening.callId);
      if (!call || call.sealedAt === 0n) {
        const age = input.now - createdSeconds(opening);
        if (age > input.ghostAfter) {
          ghosts.add(opening.callId);
          add(
            'ghost_opening',
            'high',
            `${nameOf(opening.callId)}: the store holds an opening (${opening.state}${opening.sealTx ? `, seal tx ${opening.sealTx}` : ', no seal tx recorded'}) but there is no such call on chain: the seal was never mined. Treat the call as not placed; keep the file in case the transaction is mined late.`,
            opening.callId,
          );
        } else {
          add(
            'seal_pending',
            'info',
            `${nameOf(opening.callId)}: opening stored, seal not on chain yet`,
            opening.callId,
          );
        }
      } else if (call.commitment !== opening.commitment) {
        add(
          'commitment_mismatch',
          'critical',
          `${nameOf(opening.callId)}: the call on chain was sealed with another commitment than the stored opening; this opening cannot reveal it`,
          opening.callId,
        );
      } else if (opening.state === 'prepared') {
        add(
          'seal_confirmed_late',
          'info',
          `${nameOf(opening.callId)}: the seal is on chain although the sealer never saw it confirmed`,
          opening.callId,
        );
      }
    }

    // 2. Every Sealed event against the store.
    for (const s of snap.sealed) {
      if (held.has(s.callId)) continue;
      if (s.open) {
        add(
          'missing_opening',
          'critical',
          `${nameOf(s.callId)}: sealed on chain (tx ${s.tx}) and still open, but the store has no opening for it; it will expire as a MISS unless the opening is imported`,
          s.callId,
        );
      } else {
        add('missing_opening_settled', 'info', `${nameOf(s.callId)}: settled; no opening in the store`, s.callId);
      }
    }

    // 3. Files that cannot be trusted or do not belong here.
    for (const u of snap.unreadable) add('opening_unreadable', 'critical', u.reason);
    for (const stray of snap.strays) {
      add(
        'stray_opening',
        'warning',
        `${nameOf(stray.callId)}: a file in the ${strategy.name} store belongs to chain ${stray.chainId}, contract ${stray.contract}, publisher ${stray.publisher}`,
        stray.callId,
      );
    }

    // 4. Labels: one prefix per sealer EOA, numbered without holes.
    const numbered = new RegExp(`^${escapeRegExp(strategy.prefix)}-(\\d+)$`);
    const numbers = new Set<number>();
    let width = 4;
    for (const s of snap.sealed) {
      const label = callIdToLabel(s.callId);
      const match = label === null ? null : numbered.exec(label);
      if (!match?.[1]) {
        add(
          'label_prefix_mismatch',
          'warning',
          `${nameOf(s.callId)}: sealed by the ${strategy.name} EOA but not labelled ${strategy.prefix}-<number>; strategies must not share sealer keys`,
          s.callId,
        );
        continue;
      }
      numbers.add(Number(match[1]));
      width = Math.max(width, match[1].length);
    }
    if (numbers.size > 0) {
      const max = Math.max(...numbers);
      let gaps = 0;
      for (let n = Math.min(...numbers) + 1; n < max; n++) {
        if (numbers.has(n)) continue;
        if (++gaps > MAX_LABEL_GAPS) continue;
        const label = `${strategy.prefix}-${String(n).padStart(width, '0')}`;
        const callId = labelToCallId(label);
        add(
          'label_gap',
          'warning',
          `${label} was never sealed on chain although later labels were${ghosts.has(callId) ? ' (its opening is a ghost in the store)' : ''}; make sure no record counts it as a live call`,
          callId,
        );
      }
      if (gaps > MAX_LABEL_GAPS) {
        add(
          'label_gap',
          'warning',
          `${strategy.prefix}: ${gaps - MAX_LABEL_GAPS} more label numbers were never sealed`,
        );
      }
    }

    // 5. Did the event scan see everything? The contract's own counters say.
    if (!sameScorecard(snap.scorecards.events, snap.scorecards.contract)) {
      add(
        'event_scan_incomplete',
        'high',
        `${strategy.name}: the scorecard folded from events (${snap.scorecards.events.sealedCalls} sealed) differs from the contract's (${snap.scorecards.contract.sealedCalls} sealed); the RPC dropped or invented events, so this report may be incomplete`,
      );
    }
  }
  return findings;
}

/** Reads the stores and the chain into a ReconcileInput. Decrypts every opening to check it against its commitment. */
export async function gatherReconcileInput(deps: KeeperDeps): Promise<ReconcileInput> {
  const { ctx, config } = deps;
  const sync = await syncEvents(ctx.client, ctx.network, deps.cache);
  const index = buildIndex(sync.events);
  const publishers: PublisherSnapshot[] = [];
  for (const strategy of config.publishers) {
    const store = deps.stores.get(strategy.address.toLowerCase());
    if (!store) throw new Error(`no opening store for ${strategy.name}`);
    const listing = store.all();
    const mine = (o: OpeningKey) =>
      o.chainId === ctx.network.chainId &&
      o.contract.toLowerCase() === ctx.contract.toLowerCase() &&
      o.publisher.toLowerCase() === strategy.address.toLowerCase();
    const openings = listing.entries.filter(mine);
    const onchain = new Map<string, Pick<OnchainCall, 'sealedAt' | 'commitment' | 'outcome'>>();
    for (const opening of openings) {
      onchain.set(opening.callId, await readCall(ctx, strategy.address, opening.callId));
    }
    publishers.push({
      strategy,
      openings,
      unreadable: listing.unreadable,
      strays: store.keys().filter((k) => !mine(k)),
      sealed: callsOf(index, strategy.address).map((r) => ({
        callId: r.callId,
        commitment: r.sealed.commitment,
        open: !r.revealed && !r.expired,
        tx: r.sealed.tx,
      })),
      onchain,
      scorecards: {
        events: scorecardOf(index, strategy.address),
        contract: await readScorecard(ctx.client, ctx.contract, strategy.address),
      },
    });
  }
  const chainNow = (await ctx.client.getBlock({ blockTag: 'latest' })).timestamp;
  const wall = deps.wallNow();
  return { now: wall > chainNow ? wall : chainNow, ghostAfter: config.ghostAfter, publishers };
}

export interface ReconcileReport {
  findings: Finding[];
  /** Findings somebody must act on (high or critical). */
  actionable: number;
}

/** Runs the reconciliation, logs every finding and raises an alert for each one that needs action. */
export async function runReconcile(deps: KeeperDeps): Promise<ReconcileReport> {
  const input = await gatherReconcileInput(deps);
  const findings = reconcile(input);
  let actionable = 0;
  for (const f of findings) {
    const urgent = f.severity === 'high' || f.severity === 'critical';
    deps.log[urgent ? 'error' : f.severity === 'warning' ? 'warn' : 'info']('finding', { ...f });
    if (!urgent) continue;
    actionable++;
    await deps.alerter.raise(
      {
        code: `reconcile_${f.code}`,
        severity: f.severity,
        strategy: f.strategy,
        publisher: f.publisher,
        ...(f.callId === undefined ? {} : { callId: f.callId, label: f.label ?? null }),
        message: f.message,
      },
      // A daily run reports a standing finding once a day.
      { key: `reconcile:${f.code}:${f.publisher.toLowerCase()}:${f.callId ?? f.message}`, repeat: 20n * 3600n },
    );
  }
  deps.log.info('reconcile_done', {
    publishers: input.publishers.length,
    openings: input.publishers.reduce((n, p) => n + p.openings.length, 0),
    sealedOnChain: input.publishers.reduce((n, p) => n + p.sealed.length, 0),
    findings: findings.length,
    actionable,
  });
  return { findings, actionable };
}
