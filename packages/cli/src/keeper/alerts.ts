import { spawn } from 'node:child_process';
import type { Address, Hex } from 'viem';
import { describeError, jsonLine, type Logger, type Redactor } from './log.js';

export type Severity = 'info' | 'warning' | 'high' | 'critical';

/** One structured alert: a JSON line in the keeper's output and the stdin of every alert command. */
export interface Alert {
  kind: 'poc-keeper-alert';
  version: 1;
  code: string;
  severity: Severity;
  at: string;
  chainId: number;
  contract: Address;
  message: string;
  strategy?: string;
  publisher?: Address;
  callId?: Hex;
  label?: string | null;
  /** ISO time of the call's reveal deadline. */
  revealBy?: string;
  secondsLeft?: number;
  details?: Record<string, string | number | boolean | null>;
}

export type AlertInput = Omit<Alert, 'kind' | 'version' | 'at' | 'chainId' | 'contract'>;

export interface Escalation {
  code: 'reveal_deadline_6h' | 'reveal_deadline_1h';
  severity: 'high' | 'critical';
  /** Fires when this many seconds or fewer are left until revealBy. */
  within: bigint;
  /** Seconds before the same alert is sent again while the call stays unrevealed. */
  repeat: bigint;
}

/** Most urgent first. */
export const ESCALATIONS: readonly Escalation[] = [
  { code: 'reveal_deadline_1h', severity: 'critical', within: 3600n, repeat: 600n },
  { code: 'reveal_deadline_6h', severity: 'high', within: 6n * 3600n, repeat: 3600n },
];

/**
 * The escalation level of a call that is due (now >= target) but still unrevealed: `revealBy - 6h` raises a high
 * alert, `revealBy - 1h` a critical one. null before the target, outside both windows, and after revealBy (the call
 * can then only be expired, which the sweeper reports on its own).
 */
export function escalationFor(now: bigint, target: bigint, revealBy: bigint): Escalation | null {
  if (now < target || now > revealBy) return null;
  const left = revealBy - now;
  return ESCALATIONS.find((e) => left <= e.within) ?? null;
}

export interface AlertSink {
  readonly name: string;
  deliver(alert: Alert): Promise<void>;
}

/**
 * An escalation hook: runs a program (argv, no shell) with the alert as one JSON line on stdin. Wire it to a pager,
 * Telegram or e-mail in a small script; webhook URLs and tokens then live in that script's own secret store, not here.
 */
export function commandSink(argv: readonly string[], timeoutMs = 30_000): AlertSink {
  const [program = '', ...args] = argv;
  return {
    name: `command ${program}`,
    deliver: (alert) =>
      new Promise((resolve, reject) => {
        const child = spawn(program, args, { stdio: ['pipe', 'ignore', 'ignore'], shell: false, timeout: timeoutMs });
        child.on('error', (err) => {
          reject(new Error(`could not run ${program}: ${err.message}`));
        });
        child.on('close', (code) => {
          if (code === 0) resolve();
          else reject(new Error(`${program} exited with ${code === null ? 'a signal (timeout?)' : `code ${code}`}`));
        });
        child.stdin.on('error', () => undefined); // the hook may exit without reading
        child.stdin.end(`${jsonLine(alert)}\n`);
      }),
  };
}

export interface Dedupe {
  /** Alerts with the same key are the same incident. */
  key: string;
  /** Seconds before the incident is reported again; null: once only. */
  repeat: bigint | null;
}

/**
 * Sends alerts: always as a JSON log line, then to every sink. `sent` remembers when each incident was last
 * delivered (it is saved in the state directory), so a five-minute loop does not page every five minutes. An alert
 * that a sink failed to deliver is not marked as sent and goes out again on the next cycle.
 */
export class Alerter {
  /** How many alerts were raised (not suppressed) since this object was created. */
  count = 0;
  /** The most recent of them (a long-running loop must not collect alerts forever). */
  readonly raised: Alert[] = [];

  constructor(
    private readonly base: { chainId: number; contract: Address },
    private readonly sinks: readonly AlertSink[],
    private readonly sent: Record<string, number>,
    private readonly log: Logger,
    private readonly redactor: Redactor,
    private readonly clock: () => bigint,
  ) {}

  async raise(input: AlertInput, dedupe: Dedupe): Promise<boolean> {
    const now = this.clock();
    const last = this.sent[dedupe.key];
    if (last !== undefined && (dedupe.repeat === null || now - BigInt(last) < dedupe.repeat)) return false;
    // Redact once more here: the sinks get the alert as JSON, not through the logger.
    const alert = JSON.parse(
      this.redactor.apply(
        jsonLine({
          kind: 'poc-keeper-alert',
          version: 1,
          at: new Date(Number(now) * 1000).toISOString(),
          ...this.base,
          ...input,
        }),
      ),
    ) as Alert;
    this.count++;
    this.raised.push(alert);
    if (this.raised.length > 100) this.raised.shift();
    this.log[alert.severity === 'info' ? 'info' : alert.severity === 'warning' ? 'warn' : 'error']('alert', {
      ...alert,
    });
    let delivered = true;
    for (const sink of this.sinks) {
      try {
        await sink.deliver(alert);
      } catch (err) {
        delivered = false;
        this.log.error('alert_delivery_failed', { sink: sink.name, code: alert.code, error: describeError(err) });
      }
    }
    if (delivered) this.sent[dedupe.key] = Number(now);
    return true;
  }
}
