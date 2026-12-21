# ProofOfCallV2: design (draft)

> **Status: unaudited draft. Not deployed on any network.**
> `ProofOfCallV2` and its resolvers have had no external audit and no static-analysis run (see the checklist in
> section 8). This change adds contracts and tests only: there is no deploy script, no CLI, read-layer or web
> support, and nothing in `deployments/` changes. **Any future mainnet deployment is the owner's own action and
> needs the owner's signature**, exactly as for v1 (`docs/MAINNET.md`); nothing in this repository can or should
> deploy v2 on its own.
>
> v1 (`src/ProofOfCall.sol`, live on QIE mainnet and testnet) is not touched and keeps working as it is.

Files: `src/v2/ProofOfCallV2.sol`, `src/v2/interfaces/*.sol`, `src/v2/resolvers/*.sol`, tests in `test/v2/`.
v1 background: `docs/DESIGN.md`, `docs/THREAT_MODEL.md`.

## 1. What changes and what does not

| | v1 | v2 |
|---|---|---|
| Lifecycle | seal, reveal, expire | the same |
| Commitment | chain, contract, publisher, callId, feed, direction, salt | chain, contract, publisher, callId, **resolver, source, questionId**, prediction, salt |
| `sealedAt` | `block.timestamp`, never an argument | the same, also for every item of a batch |
| Per-call snapshot | `maxGap`, `flatBandBps` copied at seal | the same, passed to the resolver at reveal |
| Fail closed | stall or bad data = VOID; never revealed = MISS | the same |
| Scoring | built in, `AggregatorV3` price feeds only | pluggable `IOutcomeResolver` adapters |
| Allowlist | feeds, checked as of the seal time | resolvers, and sources per resolver, checked as of the seal time |
| Throughput | one call per transaction | `sealBatch` (64), `revealBatch` (32), `expireBatch` (64) |
| Funds, upgrades | no value accepted, no proxy, STATICCALL only | the same (checked on the bytecode, `test/v2/BytecodeV2.t.sol`) |
| Owner | two-step, can renounce; allowlist and defaults for new seals only | the same |

Limits (`MIN_HORIZON` .. `MAX_FLAT_BAND_BPS`), outcome numbering, void reason codes 0-4, revert messages and the
`Sealed` and `Expired` event signatures are identical to v1.

## 2. Commitment

```
commitment = keccak256(abi.encode(
    chainid, address(this), publisher, callId, resolver, source, questionId, prediction, salt))
```

- `resolver` is the adapter that scores the call, `source` the contract it reads (a price feed, a governor, an
  outcome source), `questionId` the question at that source (0 for a price feed, a proposal id, ...), `prediction`
  a small resolver-specific value (UP / DOWN, PASS / FAIL, YES / NO).
- All four stay hidden until reveal, so a sealed call does not even show which kind of forecast it is.
- `salt` must be 32 bytes from a CSPRNG, as in v1: without it only a handful of openings exist per publisher and
  the call could be brute-forced. The contract cannot check this; it stays a client requirement (`randomSalt` in
  `packages/core`, threat T4).
- The proof passed at reveal (for example two oracle round ids) is evidence the resolver verifies. It is not part
  of the commitment, exactly like the round ids of a v1 reveal.
- A v1 commitment can never be replayed in v2 or the other way round: the contract address is in the hash and the
  preimages have different shapes.

## 3. Batching

| Function | Bound | Semantics |
|---|---|---|
| `sealBatch(SealItem[])` | 64 | **Atomic.** Every item passes exactly the checks of `seal`, or the whole batch reverts with that item's reason (also for an id that exists or appears twice). One `Sealed` event per call, identical to `seal`. |
| `revealBatch(Opening[])` | 32 | **Per item.** An item that cannot be scored right now is skipped with no state change and no event; its status is returned (`RevealStatus`, readable with `eth_call`). The call stays open. |
| `expireBatch(CallRef[])` | 64 | **Per item.** Items that cannot be expired are skipped with no state change. Not in the original request; added because expiry is what keeps scorecards complete, and it needs the same throughput. |

Why these choices:

- **No publisher spoofing.** The publisher of a seal is `msg.sender`; no function takes a publisher argument for
  sealing. Batching through Multicall3 would make Multicall3 the publisher, a namespace anyone can write to, and the
  publisher's own openings could not be revealed there (`test_sealBatch_relayedSealsDoNotReachThePublishersNamespace`).
  More than 50 seals per hour is one `sealBatch` transaction.
- **`sealBatch` is atomic** because only the caller can write to its own namespace: nobody else can make the batch
  revert, and all-or-nothing is the simplest thing for a publisher to reason about.
- **`revealBatch` is not atomic** because openings are public once the transaction is pending. Anyone could reveal
  one item first and make an atomic batch revert. Skipping does no harm because a skipped item changes nothing: it can
  never turn into a VOID or a MISS.
- **Gas.** Array lengths and the proof size (`MAX_PROOF_BYTES = 512`) are bounded; the loops do bounded work per
  item apart from the resolver call, and resolvers are allowlisted, loop-free code. There is deliberately no fixed
  gas cap on the resolver call (hard-coded gas limits break when opcode prices change). A resolver call that runs
  out of gas reverts or skips; it never settles a call.

### Gas (full transaction gas per call, Foundry isolate mode, `test/v2/ProofOfCallV2.gas.t.sol`)

| Operation | v1, one tx per call | v2, single | v2 batch of 8 | 16 | 32 | 64 |
|---|---|---|---|---|---|---|
| seal | 79,080 | 78,827 | 55,849 | 52,954 | 51,507 | 50,784 (-35 %) |
| reveal (price call) | 174,797 | 168,067 | 114,792 | 110,936 | 109,054 (-37 %) | n/a |
| expire | 40,137 | n/a | | | | 10,289 (-74 %) |

Largest batches: `sealBatch(64)` 3.25 M gas, `revealBatch(32)` 3.49 M gas. 51 seals cost 4.04 M gas in 51 v1
transactions and 2.60 M gas in one v2 transaction. A single v2 reveal is cheaper than v1 although it makes one more
call, because the two evidence values share one storage slot. Run
`forge test --match-contract ProofOfCallV2GasTest -vv` to reproduce.

## 4. Outcome resolvers

```solidity
interface IOutcomeResolver {
    struct Query { address source; bytes32 questionId; uint8 prediction;
                   uint64 sealedAt; uint64 target; uint32 maxGap; uint16 flatBandBps; }
    function resolve(Query calldata q, bytes calldata proof) external view
        returns (Outcome outcome, uint8 voidReason, int128 entryValue, int128 exitValue);
    function resolverInterfaceVersion() external pure returns (uint256); // 1
    function resolverKind() external pure returns (string memory);
}
```

Rules every resolver must follow (reviewed before the owner lists it):

1. **Stateless.** No owner, no storage, no configuration. The result is a function of the query, the proof, the
   source's chain state and `block.timestamp`. (`BytecodeV2.t.sol` rejects `SSTORE` and `SLOAD` in resolvers.)
2. **Malformed proofs and outcomes that are not final yet revert.** They are never turned into VOID, otherwise a
   publisher could void a losing call.
3. **VOID only for facts the revealer cannot choose**, so the result does not depend on who reveals or when inside
   the reveal window.
4. Only `Hit`, `Miss`, `Flat` or `Void` are returned, with a void reason exactly when `Void`.

The core does not trust rule 4: it calls the resolver with one `STATICCALL`, decodes the answer as raw words and
range-checks them (`BadResolution` otherwise). A resolver cannot write state, re-enter with effect, receive value
or store an outcome outside the enum.

| Resolver | Source / question / prediction / proof | Result |
|---|---|---|
| `AggregatorV3Resolver` | feed / 0 / UP, DOWN / `abi.encode(entryRound, exitRound)` | The v1 round proofs and scoring, line for line: first round at or after the seal and at or after the target, stall proofs, `maxGap`, `flatBandBps`, HIT / MISS / FLAT / VOID with the v1 reasons and messages. `AggregatorV3ResolverDifferentialTest` fuzzes v1 and v2 against each other. |
| `GovernorOutcomeResolver` | OpenZeppelin-style governor / proposal id / PASS, FAIL / empty | PASS = Succeeded, Queued, Expired or Executed; FAIL = Defeated. Voting must still be open at seal time. A vote that ends later than `target + maxGap` is VOID; a cancelled proposal is VOID (`INVALIDATED`). Timestamp-clock governors only. |
| `BinaryOutcomeResolver` | any `IBinaryOutcomeSource` / its question id / YES, NO / empty | For DAO or committee registries, macro oracles, agent escrows. The question must be resolved after the seal and within `target + maxGap`; later or never = VOID, invalid = VOID. |

**Allowlist.** The two-step owner lists resolvers (`addResolvers`, `retireResolver`) and, per resolver, the sources
it may read (`addSources`, `retireSource`). Entries carry `addedAt` / `retiredAt` and can never be re-added. A call
opens only if resolver and source were both listed **at its seal time**. So retiring a resolver or source never
breaks an open call, listing one later never makes an old commitment openable, and a publisher cannot score
against a feed or governor it controls. The owner can do nothing else, and nothing that changes a sealed call.

## 5. Threat model

The v1 contract threats T1-T20 (`docs/THREAT_MODEL.md`) apply unchanged; the v2 tests re-run their cases against
the new contracts. T21 (a mock listed on mainnet) and the deploy-tooling threats belong to deploy scripts, which v2
does not have yet (section 8). New or changed in v2:

| # | Threat | Mitigation | Test |
|---|---|---|---|
| V1 | **Publisher spoofing through a batch relay** (Multicall3) | No publisher argument; the publisher is `msg.sender` in `seal` and `sealBatch` | `test_sealBatch_relayedSeals...`, `..._onlyWritesTheCallersNamespace`, invariant `noScorecardForNonPublishers` |
| V2 | **Backdating through a batch** | Every item gets `block.timestamp`; no time argument exists | `test_sealBatch_storesEveryCall`, invariant `callStructure` |
| V3 | **A batch skips a check that `seal` makes** | One internal `_seal` / `_reveal` for single and batch | `testFuzz_sealBatch_everyItemIsChecked`, `..._equalsSingleSeals`, `testFuzz_revealBatch_equalsSingleReveals` |
| V4 | **Griefing a batch**: front-run one reveal, or squat ids | `revealBatch` skips settled items; ids are per publisher | `test_revealBatch_survivesAFrontRunReveal`, `test_sealBatch_cannotBeBlockedByAnotherPublisher` |
| V5 | **A skipped item is settled wrongly** (VOID or MISS by accident) | Any status but `Revealed` writes nothing and emits nothing | `test_revealBatch_skipsItemsThatCannotBeScored`, `..._notFinalYetIsSkippedNotVoided` |
| V6 | **Double counting inside one batch** | Outcome is set once; duplicates see `AlreadySettled` | `test_revealBatch_duplicateItemsCountOnce`, invariant `settledAtMostOnce` |
| V7 | **Malicious or buggy resolver** writes state, re-enters, returns garbage, reverts to block a batch | STATICCALL only; raw answer range-checked; failures become a status in a batch | `test_reveal_resolverCannotChangeState`, `test_reveal_revert_badResolution_*`, `test_revealBatch_misbehavingResolverCannotRevertTheBatch`, `testFuzz_reveal_onlyValidResolutionsAreStored` |
| V8 | **Owner changes the rules for open calls** by retiring or swapping a resolver or source, or changing defaults | Allowlists are checked as of the seal time; defaults are snapshotted; resolvers have no settings | `test_reveal_*RetiredAfterSealStillWorks`, `test_reveal_revert_*AddedAfterSeal`, `testFuzz_allowlist_snapshotAtSealTime`, `test_reveal_passesTheSnapshotToTheResolver` |
| V9 | **Self-scripted outcome**: a publisher scores against its own feed, governor or outcome source | Sources are allowlisted per resolver | `test_reveal_revert_publisherOwnedSource`, `..._sourceListedForAnotherResolver` |
| V10 | **Look-back** on a governor or binary outcome that was already decided at seal time | The vote deadline / resolution time must be after `sealedAt`; otherwise the call can only expire as a MISS | `test_gov_revert_decidedBeforeSeal`, `test_bin_revert_resolvedBeforeSeal`, `..._InTheSealBlock` |
| V11 | **Choosing the result by choosing the reveal time** (VOID now, or wait for the answer) | Late outcomes are VOID whenever revealed; not-final-yet reverts | `testFuzz_gov_resultIndependentOfRevealTime`, `testFuzz_bin_resultIndependentOfRevealTime` |
| V12 | **Gas exhaustion** through huge batches or proofs | Array and proof bounds; largest batches measured | `test_*Batch_revert_tooLarge`, `test_reveal_revert_proofTooLong`, `test_gas_*maxBatchFitsABlock` |
| V13 | **Starving a resolver call of gas** to force an outcome | A failed resolver call reverts (single) or skips (batch); it never settles | `test_reveal_revert_resolverBurnsAllGas` |
| V14 | **Replay between v1 and v2**, or between two v2 deployments | Contract address and chain id are in the commitment | `test_computeCommitment_*` |
| V15 | **Wrong contract listed as a resolver** (for example a feed) | `addResolvers` requires code and `resolverInterfaceVersion() == 1` | `test_addResolvers_revert_notAResolver` |
| V16 | **Misleading events**: fake `Sealed` for another publisher, noise for skipped items | `Sealed` only for `msg.sender`; skipped items emit nothing | `test_sealBatch_emitsTheSameSealedEventPerCall`, `test_revealBatch_allSkipped` |

Residual risks and open questions (for the auditor and the owner):

- **Trust in listed sources is larger than in v1.** A price feed is trusted for prices. A governor or binary source
  is trusted to behave as its interface says: a binary source must never rewrite a resolved outcome and must stamp
  it with the block time; a governor must use a timestamp clock. The owner must review each source before listing
  it. The resolvers check what they can (clock, look-back, late resolution), not these promises.
- **Cancellation.** A proposal cancelled before the reveal gives VOID. Someone who can cancel proposals could void
  their own losing forecast. The scorecard shows voids; indexers should flag publishers with many of them.
- **Governor deadline extensions** (late-quorum) are honoured: the deadline read at reveal time counts.
- **Block-number governors** are not supported; a call sealed against one expires as a MISS.
- **No gas cap on the resolver call** and return data is copied in full (section 3). Both are acceptable only
  because resolvers and sources are allowlisted. An auditor should confirm or change this.
- **Block gas limit.** The batch bounds assume blocks of well over 3.5 M gas. QIE's limit must be read from the
  chain before any deployment; lower the constants if needed.
- The v1 limitations stay: phase-encoded round ids are unsupported, scorecards are unweighted, one `maxGap` per
  call. `flatBandBps` only matters to price resolvers.
- Foundry's linter reports the same kinds of notes as for v1 (`block.timestamp` comparisons, `require` in loops,
  narrowing casts), plus external calls in a loop and an event after an external call. All were reviewed: timing
  is the product, the loops are bounded, every cast follows a range check, and the calls are STATICCALLs, which
  cannot change state or emit logs.

## 6. Migration notes

- **v1 is not migrated and not replaced.** It is immutable and stays the live contract. v2 would be a second,
  separate deployment with its own address and its own scorecards. Calls and scorecards do not carry over, and
  v1 commitments cannot be opened in v2. A site showing both should label them per contract.
- **No state migration exists or is planned.** Importing v1 history into v2 would need a trusted writer, which
  would break the rule that only `msg.sender` can add to a publisher's record.
- **Off-chain work needed before v2 is usable** (none of it is in this change): the v2 commitment in
  `packages/core` with test vectors, generated ABIs (`scripts/gen-abi.mjs`), CLI batch commands and vault fields
  (resolver, source, question), read-layer decoders for the v2 `Revealed` event, web labels per resolver kind.
- **Deployment order, when the owner decides to deploy:** core, then the resolver contracts, then the owner's
  `addResolvers` and `addSources` transactions. A call can only be opened against entries listed at its seal
  time, so publishers must not seal before the lists are complete.
- **Mainnet needs the owner's signature.** As for v1: a guarded script, a fresh gas-only deployer, the owner's
  wallet as `initialOwner`, verified source addresses (only the QIE Oracle feeds already verified for v1 under
  `AggregatorV3Resolver`), a cadence check for `maxGap`, and a read-back check. No such script is included, so
  v2 cannot be deployed by accident from this repository.
- **Testnet first.** Run the full lifecycle on QIE testnet (chain 1983) with the mock feed before anything else.

## 7. Tests

`forge test --match-path "test/v2/*"` runs everything below; the v1 suite is unchanged.

| File | What it covers |
|---|---|
| `ProofOfCallV2.t.sol` | constructor, owner, seal, reveal checks and resolver answers, expire, value and views |
| `ProofOfCallV2.allowlist.t.sol` | resolver and source lists, retirement, the seal-time snapshot |
| `ProofOfCallV2.batch.t.sol` | `sealBatch`, `revealBatch`, `expireBatch`: bounds, atomicity, skipping, events, relays |
| `AggregatorV3Resolver.t.sol` | the v1 reveal scenarios through v2, and the v1-against-v2 differential fuzz test |
| `OutcomeResolvers.t.sol` | governor and binary resolvers, including reveal-time independence (fuzz) |
| `ProofOfCallV2.fuzz.t.sol` | commitment binding, bounds, batch = singles, allowlist timing, resolver answers |
| `ProofOfCallV2.invariant.t.sol` | counters add up, settled once, calls immutable between transitions, structure, no foreign scorecards, no value |
| `ProofOfCallV2.gas.t.sol` | the gas table above, with regression guards |
| `BytecodeV2.t.sol` | opcode walk of the core and the resolvers, code sizes |

## 8. Audit-readiness checklist

Done in this change:

- [x] v1 contract, its tests, scripts and deployments untouched; v1 suite green.
- [x] Every v1 contract threat that still applies has a v2 test; new threats V1-V16 are tied to tests.
- [x] Unit tests with exact revert messages for every `require` and every `RevealStatus`.
- [x] Differential fuzzing of the price path against v1 (same outcome, reason, prices, or same revert).
- [x] Fuzz and invariant tests in the CI profile (2000 fuzz runs, 256 x 100 invariant calls).
- [x] Mutation check: 52 hand-written faults in the core and the resolvers, each caught by the suite (two were
      missed at first and got their own tests; the script is not part of the repository).
- [x] Bytecode walk: no `CALL`, `DELEGATECALL`, `CALLCODE`, `CREATE`, `CREATE2`, `SELFDESTRUCT`, `PUSH0`, Cancun
      opcodes; resolvers without `SSTORE` / `SLOAD`.
- [x] Gas measured for the largest batches.
- [x] `forge fmt --check`, solc 0.8.28, `evm_version = paris`, one small `memory-safe` assembly block (re-raising
      a resolver's revert data).

Not done; required before any mainnet deployment:

- [ ] External audit of `src/v2/`.
- [ ] Slither and Mythril (or equivalent) runs; none were available in the build environment.
- [ ] Line and branch coverage report reviewed (`forge coverage`).
- [ ] Decision on the open questions in section 5 (resolver gas cap, batch bounds against QIE's block gas limit).
- [ ] Review of every source to be listed (feeds, governors, outcome sources) against the rules in section 4.
- [ ] Guarded deploy and check scripts for v2, with tests, as v1 has (`script/`, `docs/MAINNET.md`).
- [ ] Off-chain support (section 6) with commitment test vectors checked against the contract.
- [ ] Testnet deployment and a full lifecycle rehearsal.
- [ ] The owner's explicit decision and signature for the mainnet deployment and the allowlist transactions.
