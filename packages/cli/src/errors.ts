/** Wrong command line: exit code 2. */
export class UsageError extends Error {}

/**
 * The command ran, and its result is a "no": a stale feed, reconciliation findings. Monitoring can tell this
 * (exit code 3) from a crash (1) and from a usage error (2).
 */
export class CheckFailedError extends Error {
  readonly exitCode = 3;
}
