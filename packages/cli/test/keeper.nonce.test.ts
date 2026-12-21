import { labelToCallId, proofOfCallAbi } from '@proof-of-call/core';
import { describe, expect, it } from 'vitest';
import { encodeAbiParameters, encodeEventTopics, type Address, type Hex, type TransactionReceipt } from 'viem';
import {
  expectExpired,
  expectRevealed,
  expectSealed,
  NonceQueue,
  TxSubmitError,
  TxUnconfirmedError,
  TxVerificationError,
  type SubmitRequest,
  type TxSender,
} from '../src/keeper/nonceQueue.js';
import { CONTRACT, RC } from './helpers/keeper.js';

const SENDER: Address = '0x00000000000000000000000000000000000000c3';
const DATA: Hex = '0xfeedface';
const TX = { chainId: 31337, to: CONTRACT, data: DATA };
const hashOf = (nonce: number): Hex => `0x${nonce.toString(16).padStart(64, '0')}`;

/** A node that counts nonces, and a signer whose submissions can be scripted to fail. */
function fakeChain(startNonce = 5) {
  const chain = {
    /** eth_getTransactionCount(address, "pending") */
    pending: startNonce,
    countReads: [] as string[],
    submitted: [] as SubmitRequest[],
    /** Called before each submission; throw to fail it. */
    onSubmit: (() => undefined) as (tx: SubmitRequest) => void,
    receiptOf: (hash: Hex): Partial<TransactionReceipt> => ({ status: 'success', transactionHash: hash, logs: [] }),
    minedOf: (): { from: Address; to: Address | null; input: Hex } => ({ from: SENDER, to: CONTRACT, input: DATA }),
    hang: false,
  };
  const client = {
    getTransactionCount: ({ blockTag }: { blockTag?: string }) => {
      chain.countReads.push(blockTag ?? 'latest');
      return Promise.resolve(chain.pending);
    },
    waitForTransactionReceipt: ({ hash }: { hash: Hex }) =>
      chain.hang ? Promise.reject(new Error('timed out')) : Promise.resolve(chain.receiptOf(hash)),
    getTransaction: () => Promise.resolve(chain.minedOf()),
  };
  const sender: TxSender = {
    address: SENDER,
    description: 'fake',
    submit: (tx) => {
      chain.onSubmit(tx);
      if (tx.nonce !== chain.pending) return Promise.reject(new Error(`nonce too low: have ${tx.nonce}`));
      chain.submitted.push(tx);
      chain.pending++;
      return Promise.resolve(hashOf(tx.nonce));
    },
  };
  // The fake implements exactly the three calls the queue makes.
  const queue = new NonceQueue(client as unknown as ConstructorParameters<typeof NonceQueue>[0], sender);
  return { chain, queue };
}

const ok = () => 'ok' as const;

describe('NonceQueue', () => {
  it('reads the pending nonce once and then counts locally', async () => {
    const { chain, queue } = fakeChain(5);
    const a = await queue.send(TX, ok);
    const b = await queue.send(TX, ok);
    const c = await queue.send(TX, ok);
    expect([a.nonce, b.nonce, c.nonce]).toEqual([5, 6, 7]);
    expect(a).toMatchObject({ hash: hashOf(5), result: 'ok' });
    expect(chain.countReads).toEqual(['pending']);
    expect(queue.resyncs).toBe(1);
  });

  it('sends one transaction at a time, in the order they were queued', async () => {
    const { chain, queue } = fakeChain(0);
    const sent = await Promise.all([queue.send(TX, ok), queue.send(TX, ok), queue.send(TX, ok), queue.send(TX, ok)]);
    expect(sent.map((s) => s.nonce)).toEqual([0, 1, 2, 3]);
    expect(chain.submitted.map((s) => s.nonce)).toEqual([0, 1, 2, 3]);
    expect(queue.resyncs).toBe(1);
  });

  it('re-syncs from the pending count and retries once when the node disagrees with the local count', async () => {
    const { chain, queue } = fakeChain(5);
    await queue.send(TX, ok); // nonce 5; the queue now expects 6
    chain.pending = 9; // something else used the EOA: three transactions behind the queue's back
    const sent = await queue.send(TX, ok);
    expect(sent.nonce).toBe(9);
    expect(chain.countReads).toEqual(['pending', 'pending']);
    expect(queue.resyncs).toBe(2);
    expect((await queue.send(TX, ok)).nonce).toBe(10); // and counts on from there
    expect(queue.resyncs).toBe(2);
  });

  it('does not retry when the nonce was right, and re-syncs before the next transaction', async () => {
    const { chain, queue } = fakeChain(5);
    chain.onSubmit = () => {
      throw new Error('insufficient funds for gas');
    };
    const failed = queue.send(TX, ok);
    await expect(failed).rejects.toThrow(TxSubmitError);
    await expect(failed).rejects.toThrow(/not submitted \(nonce 5\): insufficient funds/);
    expect(chain.submitted).toEqual([]);
    chain.onSubmit = () => undefined;
    expect((await queue.send(TX, ok)).nonce).toBe(5);
    // one read at the start, one after the failure; the fresh value is reused, not read a third time
    expect(queue.resyncs).toBe(2);
  });

  it('gives up after one retry and starts the next transaction from the node again', async () => {
    const { chain, queue } = fakeChain(5);
    await queue.send(TX, ok);
    chain.pending = 8;
    chain.onSubmit = () => {
      throw new Error('rpc down');
    };
    await expect(queue.send(TX, ok)).rejects.toThrow(/not submitted \(nonce 8\): rpc down/);
    chain.onSubmit = () => undefined;
    expect((await queue.send(TX, ok)).nonce).toBe(8);
    expect(queue.resyncs).toBe(3);
  });

  it('reports a transaction without a receipt as unconfirmed and re-syncs afterwards', async () => {
    const { chain, queue } = fakeChain(5);
    chain.hang = true;
    const ghost = queue.send(TX, ok);
    await expect(ghost).rejects.toThrow(TxUnconfirmedError);
    await expect(ghost).rejects.toMatchObject({ hash: hashOf(5), nonce: 5 });
    // The ghost never made it into the node's mempool: the node still says 5, and the queue must believe the node.
    chain.hang = false;
    chain.pending = 5;
    expect((await queue.send(TX, ok)).nonce).toBe(5);
    expect(chain.countReads).toEqual(['pending', 'pending']);
  });

  it('keeps working after a failure (a rejected send does not poison the queue)', async () => {
    const { chain, queue } = fakeChain(1);
    chain.hang = true;
    const results = await Promise.allSettled([queue.send(TX, ok), queue.send(TX, ok)]);
    expect(results.map((r) => r.status)).toEqual(['rejected', 'rejected']);
    chain.hang = false;
    await expect(queue.send(TX, ok)).resolves.toMatchObject({ result: 'ok' });
  });

  it('only accepts a mined transaction that is exactly the prepared one and succeeded', async () => {
    const check = async (change: (chain: ReturnType<typeof fakeChain>['chain']) => void) => {
      const { chain, queue } = fakeChain();
      change(chain);
      return queue.send(TX, ok);
    };
    await expect(check((c) => (c.minedOf = () => ({ from: RC, to: CONTRACT, input: DATA })))).rejects.toThrow(
      /sent from .* not/,
    );
    await expect(check((c) => (c.minedOf = () => ({ from: SENDER, to: RC, input: DATA })))).rejects.toThrow(/went to/);
    await expect(
      check((c) => (c.minedOf = () => ({ from: SENDER, to: CONTRACT, input: '0xdeadbeef' }))),
    ).rejects.toThrow(/carries other data than prepared/);
    const reverted = check((c) => (c.receiptOf = (hash) => ({ status: 'reverted', transactionHash: hash, logs: [] })));
    await expect(reverted).rejects.toThrow(TxVerificationError);
    await expect(reverted).rejects.toThrow(/reverted/);
    // and the caller's own check (the expected event) decides last
    await expect(
      fakeChain().queue.send(TX, (receipt) => {
        throw new TxVerificationError(receipt.transactionHash, 'no matching Sealed event in the receipt');
      }),
    ).rejects.toThrow(/no matching Sealed event/);
  });
});

describe('receipt event checks', () => {
  const callId = labelToCallId('RC-0001');
  const commitment: Hex = `0x${'11'.repeat(32)}`;
  const hash = hashOf(1);

  function receipt(logs: { address: Address; topics: Hex[]; data: Hex }[]): TransactionReceipt {
    return { status: 'success', transactionHash: hash, logs } as unknown as TransactionReceipt;
  }
  const sealedLog = (address: Address, publisher: Address, id: Hex, c: Hex) => ({
    address,
    topics: encodeEventTopics({ abi: proofOfCallAbi, eventName: 'Sealed', args: { publisher, callId: id } }) as Hex[],
    data: encodeAbiParameters(
      [
        { type: 'bytes32' },
        { type: 'uint64' },
        { type: 'uint64' },
        { type: 'uint64' },
        { type: 'uint32' },
        { type: 'uint16' },
      ],
      [c, 1_800_000_000n, 14_400n, 1_800_100_000n, 7200, 10],
    ),
  });

  it('accepts the matching Sealed event and returns its times', () => {
    const verify = expectSealed(CONTRACT, RC, callId, commitment);
    expect(verify(receipt([sealedLog(CONTRACT, RC, callId, commitment)]))).toEqual({
      sealedAt: 1_800_000_000n,
      revealBy: 1_800_100_000n,
    });
  });

  it('rejects a receipt without it: other contract, publisher, call id or commitment', () => {
    const verify = expectSealed(CONTRACT, RC, callId, commitment);
    const other: Hex = `0x${'22'.repeat(32)}`;
    for (const log of [
      sealedLog(SENDER, RC, callId, commitment),
      sealedLog(CONTRACT, SENDER, callId, commitment),
      sealedLog(CONTRACT, RC, labelToCallId('RC-0002'), commitment),
      sealedLog(CONTRACT, RC, callId, other),
    ]) {
      expect(() => verify(receipt([log]))).toThrow(/no matching Sealed event/);
    }
    expect(() => verify(receipt([]))).toThrow(TxVerificationError);
    expect(() => expectRevealed(CONTRACT, RC, callId)(receipt([sealedLog(CONTRACT, RC, callId, commitment)]))).toThrow(
      /no matching Revealed event/,
    );
    expect(() => expectExpired(CONTRACT, RC, callId)(receipt([]))).toThrow(/no matching Expired event/);
  });

  it('accepts the matching Expired event', () => {
    const log = {
      address: CONTRACT,
      topics: encodeEventTopics({
        abi: proofOfCallAbi,
        eventName: 'Expired',
        args: { publisher: RC, callId, caller: SENDER },
      }) as Hex[],
      data: '0x' as Hex,
    };
    expect(expectExpired(CONTRACT, RC, callId)(receipt([log]))).toBe(true);
  });
});
