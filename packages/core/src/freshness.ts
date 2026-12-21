import type { FeedReader, RoundData } from './rounds.js';

/** A seal is refused when the feed's latest round is older than this (owner decision, 21 Dec 2026). */
export const DEFAULT_MAX_FEED_AGE = 30n * 60n;
/** A latest round stamped this far ahead of our clock is treated as bad data, not as fresh. */
export const MAX_FEED_CLOCK_SKEW = 120n;

export type StaleReason = 'unreadable' | 'no-rounds' | 'stale' | 'future' | 'bad-answer' | 'carried-over';

export type FeedFreshness =
  | { fresh: true; roundId: bigint; updatedAt: bigint; age: bigint }
  | { fresh: false; reason: StaleReason; roundId: bigint; updatedAt: bigint; age: bigint; detail: string };

/**
 * Is the feed's latest round good enough to seal against at time `now` (seconds)?
 *
 * A call's entry price is the first round at or after the seal, so sealing against a silent or broken feed gives an
 * entry nobody chose at an unknown later time, or a VOID once maxGap has passed. The checks mirror what the contract
 * rejects as bad data at reveal (ProofOfCall._proveRound): answer <= 0, a carried-over answer, a future timestamp.
 */
export function feedFreshness(
  latest: RoundData,
  now: bigint,
  maxAge: bigint = DEFAULT_MAX_FEED_AGE,
  maxSkew: bigint = MAX_FEED_CLOCK_SKEW,
): FeedFreshness {
  if (maxAge <= 0n) throw new Error('max feed age must be positive');
  const age = now - latest.updatedAt;
  const base = { roundId: latest.roundId, updatedAt: latest.updatedAt, age };
  const stale = (reason: StaleReason, detail: string): FeedFreshness => ({ fresh: false, reason, ...base, detail });
  if (latest.roundId === 0n || latest.updatedAt === 0n) return stale('no-rounds', 'the feed has no rounds yet');
  if (latest.updatedAt > now + maxSkew)
    return stale('future', `latest round ${latest.roundId} is stamped ${-age}s in the future`);
  if (age > maxAge) return stale('stale', `latest round ${latest.roundId} is ${age}s old (limit ${maxAge}s)`);
  if (latest.answer <= 0n) return stale('bad-answer', `latest round ${latest.roundId} has a non-positive answer`);
  if (latest.answeredInRound < latest.roundId)
    return stale('carried-over', `latest round ${latest.roundId} carries the answer of an older round`);
  return { fresh: true, ...base };
}

export class StaleFeedError extends Error {
  constructor(readonly freshness: Extract<FeedFreshness, { fresh: false }>) {
    super(`stale feed: ${freshness.detail}; refusing to seal`);
    this.name = 'StaleFeedError';
  }
}

/** Reads the latest round and throws StaleFeedError unless it is fresh. A feed that cannot be read is not fresh. */
export async function assertFeedFresh(
  feed: FeedReader,
  now: bigint,
  maxAge: bigint = DEFAULT_MAX_FEED_AGE,
): Promise<Extract<FeedFreshness, { fresh: true }>> {
  let latest: RoundData;
  try {
    latest = await feed.latest();
  } catch (err) {
    const unreadable = new StaleFeedError({
      fresh: false,
      reason: 'unreadable',
      roundId: 0n,
      updatedAt: 0n,
      age: now,
      detail: 'the latest round could not be read',
    });
    unreadable.cause = err;
    throw unreadable;
  }
  const result = feedFreshness(latest, now, maxAge);
  if (!result.fresh) throw new StaleFeedError(result);
  return result;
}
