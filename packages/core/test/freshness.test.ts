import { describe, expect, it } from 'vitest';
import {
  assertFeedFresh,
  DEFAULT_MAX_FEED_AGE,
  feedFreshness,
  StaleFeedError,
  type FeedReader,
  type RoundData,
} from '../src/index.js';

const NOW = 1_800_000_000n;
const round = (over: Partial<RoundData> = {}): RoundData => ({
  roundId: 7n,
  answer: 6_500_000_000_000n,
  updatedAt: NOW - 60n,
  answeredInRound: 7n,
  ...over,
});
const reader = (latest: () => Promise<RoundData>): FeedReader => ({
  latest,
  round: () => Promise.reject(new Error('not used')),
});

describe('stale-feed guard', () => {
  it('defaults to 30 minutes', () => {
    expect(DEFAULT_MAX_FEED_AGE).toBe(1800n);
  });

  it('accepts a round up to the limit and refuses one a second older', () => {
    expect(feedFreshness(round(), NOW)).toEqual({ fresh: true, roundId: 7n, updatedAt: NOW - 60n, age: 60n });
    expect(feedFreshness(round({ updatedAt: NOW - 1800n }), NOW).fresh).toBe(true);
    expect(feedFreshness(round({ updatedAt: NOW - 1801n }), NOW)).toMatchObject({
      fresh: false,
      reason: 'stale',
      age: 1801n,
    });
    expect(feedFreshness(round({ updatedAt: NOW - 601n }), NOW, 600n)).toMatchObject({ fresh: false, reason: 'stale' });
  });

  it('refuses what the contract would treat as bad data at reveal', () => {
    const reason = (over: Partial<RoundData>) => {
      const f = feedFreshness(round(over), NOW);
      return f.fresh ? 'fresh' : f.reason;
    };
    expect(reason({ roundId: 0n, updatedAt: 0n })).toBe('no-rounds');
    expect(reason({ answer: 0n })).toBe('bad-answer');
    expect(reason({ answer: -5n })).toBe('bad-answer');
    expect(reason({ answeredInRound: 6n })).toBe('carried-over');
    expect(reason({ updatedAt: NOW + 121n })).toBe('future');
    // a little clock skew between the oracle and this machine is not a fault
    expect(reason({ updatedAt: NOW + 120n })).toBe('fresh');
  });

  it('rejects a non-positive limit', () => {
    expect(() => feedFreshness(round(), NOW, 0n)).toThrow(/positive/);
  });

  it('assertFeedFresh throws StaleFeedError with the reason, also for a feed that cannot be read', async () => {
    await expect(
      assertFeedFresh(
        reader(() => Promise.resolve(round())),
        NOW,
      ),
    ).resolves.toMatchObject({ fresh: true });
    const stale = assertFeedFresh(
      reader(() => Promise.resolve(round({ updatedAt: NOW - 7200n }))),
      NOW,
    );
    await expect(stale).rejects.toThrow(StaleFeedError);
    await expect(stale).rejects.toThrow(/7200s old \(limit 1800s\); refusing to seal/);
    const unreadable = assertFeedFresh(
      reader(() => Promise.reject(new Error('execution reverted'))),
      NOW,
    );
    await expect(unreadable).rejects.toMatchObject({ freshness: { reason: 'unreadable' } });
  });
});
