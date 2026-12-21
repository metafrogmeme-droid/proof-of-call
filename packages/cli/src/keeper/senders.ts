import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { LOCAL_CHAIN_ID } from '@proof-of-call/core';
import { createWalletClient, getAddress, http, isAddress, type Address, type Hex } from 'viem';
import type { KeystoreRef } from './config.js';
import type { SubmitRequest, TxSender } from './nonceQueue.js';
import { checkPrivateFile } from './openingStore.js';

export type Exec = (cmd: string, args: readonly string[], timeoutMs: number) => Promise<string>;

/** Runs a program without a shell or a terminal and returns its stdout. stderr only appears in the error. */
export const execCapture: Exec = (cmd, args, timeoutMs) =>
  new Promise((resolve, reject) => {
    execFile(
      cmd,
      [...args],
      { timeout: timeoutMs, maxBuffer: 1024 * 1024, windowsHide: true },
      (err, stdout, stderr) => {
        if (!err) {
          resolve(stdout);
          return;
        }
        const tail = stderr.replace(/\s+/g, ' ').trim().slice(-300);
        const why = (err as NodeJS.ErrnoException).code === 'ENOENT' ? 'not found (is Foundry on PATH?)' : tail;
        reject(new Error(`${cmd} ${args[0] ?? ''} ${args[1] ?? ''} failed: ${why || err.message}`.trim()));
      },
    );
  });

/**
 * An unattended signer: a Foundry JSON keystore unlocked by `cast` with a password file. The private key and the
 * password stay inside cast, as with the interactive signers; this process only ever sees the address and
 * transaction hashes. The address is checked once, when the sender is opened.
 */
export class KeystoreSender implements TxSender {
  readonly description: string;

  private constructor(
    readonly address: Address,
    private readonly ref: KeystoreRef,
    private readonly rpcUrl: string,
    private readonly exec: Exec,
    private readonly cast: string,
  ) {
    this.description = `keystore ${ref.keystore}`;
  }

  static async open(
    ref: KeystoreRef,
    expected: Address,
    rpcUrl: string,
    exec: Exec = execCapture,
    cast: string = process.env.CAST_BIN ?? 'cast',
  ): Promise<KeystoreSender> {
    if (!existsSync(ref.keystore)) throw new Error(`keystore ${ref.keystore} does not exist`);
    checkPrivateFile(ref.passwordFile, 'keystore password file');
    const out = await exec(
      cast,
      ['wallet', 'address', '--keystore', ref.keystore, '--password-file', ref.passwordFile],
      60_000,
    );
    const address = out.trim().split(/\s+/).pop() ?? '';
    if (!isAddress(address)) throw new Error('cast did not print the keystore address');
    if (getAddress(address) !== getAddress(expected)) {
      throw new Error(`keystore ${ref.keystore} is ${getAddress(address)}, not the configured ${getAddress(expected)}`);
    }
    return new KeystoreSender(getAddress(address), ref, rpcUrl, exec, cast);
  }

  async submit(tx: SubmitRequest): Promise<Hex> {
    const out = await this.exec(
      this.cast,
      [
        'send',
        tx.to,
        '--data',
        tx.data,
        '--rpc-url',
        this.rpcUrl,
        '--chain',
        String(tx.chainId),
        '--nonce',
        String(tx.nonce),
        '--async',
        '--keystore',
        this.ref.keystore,
        '--password-file',
        this.ref.passwordFile,
      ],
      120_000,
    );
    const hash = /0x[0-9a-fA-F]{64}/.exec(out)?.[0];
    if (!hash) throw new Error('cast send did not print a transaction hash');
    return hash.toLowerCase() as Hex;
  }
}

/** anvil's unlocked dev accounts (eth_sendTransaction). Local chain 31337 only: tests and demos. */
export class UnlockedSender implements TxSender {
  readonly description = 'anvil unlocked account (local only)';

  constructor(
    readonly address: Address,
    private readonly rpcUrl: string,
  ) {}

  async submit(tx: SubmitRequest): Promise<Hex> {
    if (tx.chainId !== LOCAL_CHAIN_ID) throw new Error('the unlocked sender only works on the local anvil chain');
    const wallet = createWalletClient({ transport: http(this.rpcUrl, { retryCount: 0 }) });
    return wallet.sendTransaction({ account: this.address, to: tx.to, data: tx.data, nonce: tx.nonce, chain: null });
  }
}
