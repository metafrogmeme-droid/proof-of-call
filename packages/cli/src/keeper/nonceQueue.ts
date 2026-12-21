import { proofOfCallAbi } from '@proof-of-call/core';
import {
  decodeEventLog,
  getAddress,
  type Address,
  type Hex,
  type Log,
  type PublicClient,
  type TransactionReceipt,
} from 'viem';

/** Signs and submits one transaction with the given nonce and returns its hash. It never waits for mining. */
export interface TxSender {
  readonly address: Address;
  readonly description: string;
  submit(tx: SubmitRequest): Promise<Hex>;
}

export interface QueuedTx {
  chainId: number;
  to: Address;
  data: Hex;
}

export interface SubmitRequest extends QueuedTx {
  nonce: number;
}

export class TxSubmitError extends Error {
  constructor(
    readonly nonce: number,
    cause: unknown,
  ) {
    super(`transaction not submitted (nonce ${nonce}): ${cause instanceof Error ? cause.message : String(cause)}`, {
      cause,
    });
    this.name = 'TxSubmitError';
  }
}

/** Submitted, but no receipt within the timeout: it may still be mined later, or never (a ghost). */
export class TxUnconfirmedError extends Error {
  constructor(
    readonly hash: Hex,
    readonly nonce: number,
    cause: unknown,
  ) {
    super(`transaction ${hash} (nonce ${nonce}) has no receipt yet`, { cause });
    this.name = 'TxUnconfirmedError';
  }
}

/** Mined, but not what was prepared: reverted, altered, or without the expected event. */
export class TxVerificationError extends Error {
  constructor(
    readonly hash: Hex,
    reason: string,
  ) {
    super(`transaction ${hash}: ${reason}`);
    this.name = 'TxVerificationError';
  }
}

type QueueClient = Pick<PublicClient, 'getTransactionCount' | 'waitForTransactionReceipt' | 'getTransaction'>;

export interface QueueOptions {
  receiptTimeoutMs?: number;
  confirmations?: number;
  pollingIntervalMs?: number;
}

export interface SentTx<T> {
  hash: Hex;
  nonce: number;
  receipt: TransactionReceipt;
  result: T;
}

/**
 * All transactions of one EOA go through one queue, one at a time, each with an explicit nonce.
 *
 * The nonce is read once from eth_getTransactionCount(address, "pending") and then counted locally. Whenever a
 * submission fails or a receipt does not arrive, the local count is dropped and read again from the node, so a
 * transaction sent by something else, or one that was never mined, cannot leave the queue out of step for good.
 * A transaction only counts as done when its receipt is in, the mined transaction is byte for byte the prepared one,
 * it succeeded, and `verify` found the expected event in it.
 */
export class NonceQueue {
  private next: number | undefined;
  private tail: Promise<unknown> = Promise.resolve();
  /** How often the nonce was read from the node (tests and logs). */
  resyncs = 0;

  constructor(
    private readonly client: QueueClient,
    private readonly sender: TxSender,
    private readonly opts: QueueOptions = {},
  ) {}

  get address(): Address {
    return this.sender.address;
  }

  get description(): string {
    return this.sender.description;
  }

  send<T>(tx: QueuedTx, verify: (receipt: TransactionReceipt) => T): Promise<SentTx<T>> {
    const result = this.tail.then(() => this.sendNow(tx, verify));
    this.tail = result.catch(() => undefined);
    return result;
  }

  private async resync(): Promise<number> {
    this.next = undefined;
    const count = await this.client.getTransactionCount({ address: this.sender.address, blockTag: 'pending' });
    this.resyncs++;
    this.next = count;
    return count;
  }

  private async submit(tx: QueuedTx): Promise<{ hash: Hex; nonce: number }> {
    const nonce = this.next ?? (await this.resync());
    try {
      return { hash: await this.sender.submit({ ...tx, nonce }), nonce };
    } catch (first) {
      // Our count may be stale. Read it again; retry once, and only if the node really disagrees with us.
      let fresh: number;
      try {
        fresh = await this.resync();
      } catch {
        throw new TxSubmitError(nonce, first);
      }
      if (fresh === nonce) throw new TxSubmitError(nonce, first);
      try {
        return { hash: await this.sender.submit({ ...tx, nonce: fresh }), nonce: fresh };
      } catch (second) {
        this.next = undefined;
        throw new TxSubmitError(fresh, second);
      }
    }
  }

  private async sendNow<T>(tx: QueuedTx, verify: (receipt: TransactionReceipt) => T): Promise<SentTx<T>> {
    const { hash, nonce } = await this.submit(tx);
    this.next = nonce + 1;
    let receipt: TransactionReceipt;
    try {
      receipt = await this.client.waitForTransactionReceipt({
        hash,
        timeout: this.opts.receiptTimeoutMs ?? 180_000,
        confirmations: this.opts.confirmations ?? 1,
        pollingInterval: this.opts.pollingIntervalMs ?? 1000,
      });
    } catch (err) {
      this.next = undefined; // whether it is mined later or dropped, only the node knows the next nonce now
      throw new TxUnconfirmedError(hash, nonce, err);
    }
    const mined = await this.client.getTransaction({ hash });
    if (getAddress(mined.from) !== getAddress(this.sender.address))
      throw new TxVerificationError(hash, `sent from ${mined.from}, not ${this.sender.address}`);
    if (!mined.to || getAddress(mined.to) !== getAddress(tx.to))
      throw new TxVerificationError(hash, `went to ${mined.to ?? 'nothing'}, not ${tx.to}`);
    if (mined.input.toLowerCase() !== tx.data.toLowerCase())
      throw new TxVerificationError(hash, 'carries other data than prepared');
    if (receipt.status !== 'success') throw new TxVerificationError(hash, 'reverted');
    return { hash, nonce, receipt, result: verify(receipt) };
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Receipt checks: the event that proves the transaction did what it was sent for
// ---------------------------------------------------------------------------------------------------------------

function pocEvents(receipt: TransactionReceipt, contract: Address) {
  const events = [];
  for (const log of receipt.logs as Log[]) {
    if (getAddress(log.address) !== getAddress(contract)) continue;
    try {
      events.push(decodeEventLog({ abi: proofOfCallAbi, data: log.data, topics: log.topics }));
    } catch {
      // not a ProofOfCall event
    }
  }
  return events;
}

const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

/** The receipt must carry Sealed(publisher, callId, commitment): the seal really is on chain, with our commitment. */
export function expectSealed(contract: Address, publisher: Address, callId: Hex, commitment: Hex) {
  return (receipt: TransactionReceipt): { sealedAt: bigint; revealBy: bigint } => {
    for (const ev of pocEvents(receipt, contract)) {
      if (
        ev.eventName === 'Sealed' &&
        same(ev.args.publisher, publisher) &&
        same(ev.args.callId, callId) &&
        same(ev.args.commitment, commitment)
      ) {
        return { sealedAt: ev.args.sealedAt, revealBy: ev.args.revealBy };
      }
    }
    throw new TxVerificationError(receipt.transactionHash, 'no matching Sealed event in the receipt');
  };
}

export interface RevealedResult {
  outcome: number;
  voidReason: number;
  entryPrice: bigint;
  exitPrice: bigint;
}

export function expectRevealed(contract: Address, publisher: Address, callId: Hex) {
  return (receipt: TransactionReceipt): RevealedResult => {
    for (const ev of pocEvents(receipt, contract)) {
      if (ev.eventName === 'Revealed' && same(ev.args.publisher, publisher) && same(ev.args.callId, callId)) {
        return {
          outcome: ev.args.outcome,
          voidReason: ev.args.voidReason,
          entryPrice: ev.args.entryPrice,
          exitPrice: ev.args.exitPrice,
        };
      }
    }
    throw new TxVerificationError(receipt.transactionHash, 'no matching Revealed event in the receipt');
  };
}

export function expectExpired(contract: Address, publisher: Address, callId: Hex) {
  return (receipt: TransactionReceipt): true => {
    for (const ev of pocEvents(receipt, contract)) {
      if (ev.eventName === 'Expired' && same(ev.args.publisher, publisher) && same(ev.args.callId, callId)) return true;
    }
    throw new TxVerificationError(receipt.transactionHash, 'no matching Expired event in the receipt');
  };
}
