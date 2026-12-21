# Reveal keeper and expiry sweeper (`poc keeper`)

An unattended process for a Linux box or VPS. Every 5 to 10 minutes it reveals every due call of the configured
strategies, raises alerts when a reveal deadline comes close, and expires calls that are past their deadline. It exists
because manual reveals lost 8 of the first 16 mainnet calls to expiry, and because a seal that was never mined (RC-0005)
went unnoticed and left the off-chain record out of step with the chain.

It works with the deployed v1 contract as it is: `reveal` and `expire` may be sent by anyone, so the keeper needs the
openings and a little gas, and **no sealer key**.

## What one cycle does (`poc keeper run`)

1. Reads the head block. Alerts `chain_head_stale` when it is older than `maxHeadAge`.
2. Checks the sender EOA: balance (`sender_low_balance`) and pending transactions. If the node reports unmined
   transactions of the sender, nothing is sent this cycle (`sender_backlog`, see "Stuck sender").
3. Finds the open calls of each configured publisher: `Sealed` events without a `Revealed` or `Expired`, plus every call
   named in the opening store. The contract's `scorecard()` must count as many seals as the scan found
   (`event_scan_incomplete` otherwise). The chain (`getCall`) decides the state of a call, never the store.
4. Per open call, most urgent deadline first:
   - **Not due** (`now < sealedAt + horizon`): only checks that an opening exists (`opening_missing`, high).
   - **Due**: decrypts the opening, checks that it hashes to the sealed commitment, finds `entryRound` and `exitRound`
     with the round binary search of `@proof-of-call/core`, runs `reveal` as an `eth_call`, and submits the transaction
     only if that dry run succeeds. Afterwards the receipt, sender, calldata and `Revealed` event are checked.
     If the oracle has no round after the target yet, it waits for the next cycle (`waiting_for_round`).
   - **Due and not revealed** when `revealBy` is at most **6 hours** away: alert `reveal_deadline_6h` (high, repeated
     hourly). At most **1 hour** away: `reveal_deadline_1h` (critical, repeated every 10 minutes).
   - **Past `revealBy`**: alert `call_past_deadline` (critical, once), dry-run `expire(publisher, callId)`, then send it.
5. Writes `heartbeat.json` to the state directory and one `cycle_done` JSON line.

`--dry-run` does everything except sending: it reports `would_reveal` / `would_expire`. Run it first.

## Setup

Node.js 22 and Foundry (`cast` signs; the tool never reads a private key). Build as in `docs/CLI.md`.

1. **Keeper sender**: a new gas-only EOA as a Foundry keystore, used for nothing else.
   `cast wallet new /etc/poc-keeper/keystores keeper` and a password file with mode 0600. Fund it with a little QIE.
   The config refuses a sender that is also a publisher.
2. **One store key per strategy**: `npm run -s poc -- keeper keygen --out /etc/poc-keeper/keys/rc-store-key`
   (32 random bytes, mode 0600, never printed). Back each key up offline: an opening without its key is lost.
3. **Config**: copy `docs/keeper/keeper.example.json` outside the repository and fill in the addresses. It holds no
   secrets, only addresses and the paths of secret files. Unknown keys, relative paths, paths inside the repository,
   duplicate addresses or prefixes, and group- or world-readable key or password files are refused.
4. **Existing calls**: `poc keeper import-vault --config <file> --vault <vault.json>` copies the openings of a laptop
   vault into the stores (asks for the vault password once; run it on a machine that has both).
5. `poc keeper run --network mainnet --config <file> --dry-run`, read the output, then run it for real.

| Config key | Meaning | Default |
|---|---|---|
| `chainId`, `contract` | Must match `--network` and its deployment record | |
| `stateDir` | Lock, alert history, heartbeat, event cache | |
| `sender` | `address`, `keystore`, `passwordFile` of the gas-only EOA. Leave out for an observe-only keeper | |
| `publishers[]` | `name`, `prefix` (`RC`, `S3`, `S4`, `AF`, `CR`), `address` (the strategy's sealer EOA), `store` (directory), `keyFile`; optional `sealer` keystore, only for `keeper seal` | |
| `alertCommands` | Programs (argv arrays, absolute path) that receive each alert as JSON on stdin | none |
| `feedMaxAge` | Stale-feed limit for `keeper seal` | `30m` |
| `ghostAfter` | Age after which an unmined seal is reported as a ghost | `30m` |
| `receiptTimeout` | Wait for a receipt before a transaction counts as unconfirmed | `3m` |
| `maxHeadAge` | Head block age that raises `chain_head_stale` | `10m` |
| `minSenderBalance` | QIE balance (e.g. `"0.5"`) below which `sender_low_balance` is raised | off |

### Running it

A systemd service with `--loop` (a timer running single cycles works the same; the state directory lock keeps two
keepers from fighting over the sender's nonce):

```ini
[Service]
User=poc-keeper
WorkingDirectory=/opt/proof-of-call
LoadCredential=keeper-password:/etc/poc-keeper/keeper-password
LoadCredential=rc-store-key:/etc/poc-keeper/keys/rc-store-key
ExecStart=/usr/bin/node packages/cli/dist/main.js keeper run --network mainnet --config /etc/poc-keeper/keeper.json --loop 5m
Restart=always
RestartSec=30
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/poc-keeper /var/lib/poc-openings
```

Daily, from cron or a timer: `poc keeper reconcile --network mainnet --config <file>` (exit code 3 on findings).

**Dead-man's switch**: alerts only fire while the keeper runs. Monitor the age of `<stateDir>/heartbeat.json` from
outside (older than 20 minutes means the keeper is down) and treat that like a critical alert.

### Alerts

Every alert is one JSON line on stdout (`"event":"alert"`) and is piped to each `alertCommands` program:

```json
{"kind":"poc-keeper-alert","version":1,"code":"reveal_deadline_1h","severity":"critical","at":"2026-12-21T10:00:00.000Z",
 "chainId":1990,"contract":"0x1A65…","strategy":"S3","publisher":"0x…","callId":"0x…","label":"S3-0007",
 "revealBy":"1798000000","secondsLeft":"3120","message":"S3-0007 (S3) must be revealed within 52m …"}
```

A hook is any program, for example `/usr/local/bin/poc-alert`:

```sh
#!/bin/sh
exec curl -fsS -m 10 -H 'Content-Type: application/json' --data-binary @- "$(cat /etc/poc-keeper/webhook-url)"
```

An alert whose hook fails is sent again in the next cycle. Repeats are limited per alert (`reveal_deadline_6h` hourly,
`reveal_deadline_1h` every 10 minutes, the others hourly, six-hourly or once). Codes: `reveal_deadline_6h`, `reveal_deadline_1h`,
`call_past_deadline`, `reveal_blocked`, `expire_blocked`, `opening_missing`, `sender_low_balance`, `sender_backlog`,
`event_scan_incomplete`, `chain_head_stale`, `keeper_cycle_failed`, and `reconcile_<finding>`.

## Sealing on the server (`poc keeper seal`)

For strategies that seal unattended, each from its own hot sealer EOA (`publishers[].sealer` keystore):

```sh
poc keeper seal --network mainnet --config <file> --publisher S3 --asset BTC --direction up --horizon 4h
```

1. **Stale-feed guard**: refuses when the feed's latest round is older than `feedMaxAge` (30 minutes), has a bad
   answer, or cannot be read. Nothing is stored or sent. The entry price is the first round at or after the seal, so a
   seal on a silent feed is a bet on an unknown later price. The same guard runs in the interactive `poc seal` on
   mainnet (`--max-feed-age`), and `poc keeper feed-check` exposes it to other tools (exit code 3 when stale).
2. The label is the strategy's next free `PREFIX-<n>` (store and chain both checked). Another prefix is refused.
3. The opening is encrypted into the store **before** the transaction is sent.
4. The transaction goes through the sealer's nonce queue. Only after the receipt and its `Sealed` event match is the
   call recorded as `sealed`. Otherwise the command fails with `<label> is NOT sealed` and the opening stays `prepared`.

On mainnet the guard will refuse a real share of attempts. Measured on 21 Dec 2026 over the last 1500 rounds (about six
days): the median gap between rounds is 3 minutes, but BTC / USDT was older than 30 minutes 9.5% of the time (about 6.5
gaps a day) and ETH / USDT 6.5%. The longest gaps were 6663 s and 6899 s, close to `maxGap` (7200 s), beyond which a
call is VOID. A caller should retry later rather than raise the limit.

## Nonce queue

One queue per sending EOA, one transaction at a time, each with an explicit nonce. The nonce is read from
`eth_getTransactionCount(address, "pending")` and then counted locally. After any submit error it is read again from
the node, and the send is retried once only if the node now reports a different nonce. A transaction without a receipt after `receiptTimeout` is **unconfirmed**: nothing more
is sent from that EOA in the cycle, and the next cycle starts from the chain's state again. A mined transaction is
accepted only if sender, contract, calldata and status match and the expected event (`Sealed`, `Revealed`, `Expired`)
is in the receipt.

### Stuck sender

`sender_backlog` means the node holds transactions of the sender that are not mined (usually a gas price that is too
low). The keeper never replaces transactions by itself. Check the account on the explorer, then either wait or replace
the lowest stuck nonce by hand (`cast send --nonce <n> --gas-price <higher> ...` from the same keystore, for example a
zero-value transfer to itself). `reveal` and `expire` are idempotent on chain: once one is mined, later copies revert in
the dry run and are not sent.

## Daily reconciliation (`poc keeper reconcile`)

Compares each strategy's store with its `Sealed` events. Exit code 3 when a finding of severity high or critical exists.

| Finding | Severity | Meaning |
|---|---|---|
| `ghost_opening` | high | An opening older than `ghostAfter` whose seal is not on chain: the seal was never mined (the RC-0005 case). Do not count it as a live call |
| `missing_opening` | critical | An open call on chain without an opening: it will expire as a MISS unless the opening is found |
| `commitment_mismatch` | critical | The stored opening does not hash to the sealed commitment |
| `opening_unreadable` | critical | A store file that does not decrypt (wrong key, damaged or edited file) |
| `event_scan_incomplete` | high | `scorecard()` counts more seals than the scan found: the RPC drops events |
| `stray_opening`, `label_prefix_mismatch`, `label_gap` | warning | A file of another publisher or contract, a label outside the strategy's prefix, a missing number in the label sequence |
| `seal_pending`, `seal_confirmed_late`, `missing_opening_settled` | info | A recent unmined seal, a seal that was mined after all, a settled call without an opening |

Run against mainnet on 21 Dec 2026 with an empty store it reports the 16 settled calls as `missing_opening_settled`
and `label_gap RC-0005`.

## Opening store

One directory and one key per strategy, so one strategy's server holds nothing of another's. One file per call,
`opening-<chainId>-<contract>-<publisher>-<callId>.json`, AES-256-GCM with a random nonce; the file name is
authenticated, so a file cannot be renamed onto another call. Writes are atomic and fsynced. The salt, feed and direction
of an existing opening can never be replaced, and the keeper never deletes an opening. Keep the store on the server (or
a volume attached to it), not on a laptop, and include the directories in the server's backups; the key files are backed
up separately.

## Logs and exit codes

Output is JSON lines (`keeper_started`, `call`, `alert`, `cycle_done`, `finding`, `sealed`, ...). Decrypted salts are
blanked in every line and alert; direction and asset of an unrevealed call are never logged. Error text comes from the
revert reason only, never from transaction arguments.

| Exit code | Meaning |
|---|---|
| 0 | Done |
| 1 | Failure (a cycle that failed, a seal that was not confirmed, a refused config) |
| 2 | Usage error |
| 3 | A check found something: stale feed (`feed-check`), reconciliation findings |

## Limits

- The keeper does not replace or speed up stuck transactions (see "Stuck sender").
- It cannot reveal without the opening, and it cannot recover a lost store key.
- Reveal calldata (with the salt) is visible to local users in the process list for the moment `cast` runs. That is
  after the horizon, when the reveal makes it public anyway; run the keeper under its own user regardless.
- A first run scans all events since the deployment block (about 2.5 minutes on mainnet today); later cycles use the
  cache in the state directory (a few seconds).
- Threats and mitigations: `docs/THREAT_MODEL.md`, "Reveal keeper".
