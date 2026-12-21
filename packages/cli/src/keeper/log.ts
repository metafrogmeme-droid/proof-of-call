import { BaseError, ContractFunctionRevertedError } from 'viem';

/**
 * Structured keeper output: one JSON object per line (journald, a log shipper or `jq` can read it). Secrets never
 * belong in a log line. As a second line of defence every line passes through a Redactor that knows the salts this
 * process has decrypted and blanks them wherever they would appear, e.g. inside an RPC error that echoes calldata.
 */
export class Redactor {
  private readonly secrets = new Set<string>();

  /** Registers a hex secret (a salt). Matching is case-insensitive, with or without the 0x prefix. */
  add(secret: string): void {
    const bare = secret.toLowerCase().replace(/^0x/, '');
    if (/^[0-9a-f]{32,}$/.test(bare)) this.secrets.add(bare);
  }

  apply(text: string): string {
    let out = text;
    for (const secret of this.secrets) out = out.replace(new RegExp(`(?:0x)?${secret}`, 'gi'), '[redacted]');
    return out;
  }
}

export type LogLevel = 'info' | 'warn' | 'error';
export type LogFields = Record<string, unknown>;

export interface Logger {
  info(event: string, fields?: LogFields): void;
  warn(event: string, fields?: LogFields): void;
  error(event: string, fields?: LogFields): void;
}

export function jsonLine(value: unknown): string {
  return JSON.stringify(value, (_key, v: unknown) => (typeof v === 'bigint' ? v.toString() : v));
}

export function jsonLogger(
  write: (line: string) => void,
  redactor: Redactor,
  clock: () => Date = () => new Date(),
): Logger {
  const emit = (level: LogLevel, event: string, fields: LogFields = {}) => {
    write(redactor.apply(jsonLine({ ts: clock().toISOString(), level, event, ...fields })));
  };
  return {
    info: (event, fields) => {
      emit('info', event, fields);
    },
    warn: (event, fields) => {
      emit('warn', event, fields);
    },
    error: (event, fields) => {
      emit('error', event, fields);
    },
  };
}

/**
 * A short, log-safe description of an error. viem's full messages list the call arguments (for reveal: the salt), so
 * only the revert reason or the short message is used, never `message`, `details` or `metaMessages`.
 */
export function describeError(err: unknown): string {
  let text: string;
  if (err instanceof BaseError) {
    const revert = err.walk((e) => e instanceof ContractFunctionRevertedError);
    text = revert instanceof ContractFunctionRevertedError ? (revert.reason ?? revert.shortMessage) : err.shortMessage;
  } else {
    text = err instanceof Error ? err.message : String(err);
  }
  return text.replace(/\s+/g, ' ').trim().slice(0, 400);
}
