// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Lifecycle state of a call. Numbering is identical to ProofOfCall v1.
enum Outcome {
    Open, // sealed, not yet settled
    Hit,
    Miss,
    Flat,
    Void,
    Expired // never revealed in time; counted as a miss
}

/// @notice Void reason codes. 0-4 are identical to the v1 `VoidReason` enum.
/// @dev "Entry" is the reference point at seal time, "exit" the outcome at the target time.
library VoidReasons {
    uint8 internal constant NONE = 0;
    uint8 internal constant ENTRY_STALLED = 1; // no source update within maxGap after the seal
    uint8 internal constant EXIT_STALLED = 2; // no source update / no final outcome within maxGap after the target
    uint8 internal constant ENTRY_BAD_DATA = 3; // proven entry data was unusable
    uint8 internal constant EXIT_BAD_DATA = 4; // proven exit data was unusable
    uint8 internal constant INVALIDATED = 5; // the source itself declared the question cancelled / invalid
}

/// @title IOutcomeResolver
/// @notice Adapter that scores one sealed call against one on-chain outcome source.
///
/// Rules every resolver must follow (the core relies on them; `docs/v2-design.md` section 4):
///   1. `resolve` is a pure function of its arguments, the chain state of `q.source` and `block.timestamp`.
///      A resolver has no owner, no storage and no configuration: nothing can change how it scores.
///   2. A proof that is malformed, or an outcome that is not final yet, must REVERT. It must never be
///      turned into VOID, otherwise a publisher could void a losing call by passing a bad proof.
///   3. VOID is returned only for facts the revealer cannot choose (the source stalled, gave unusable
///      data, or invalidated the question), so the result does not depend on who reveals or when.
///   4. Only `Hit`, `Miss`, `Flat` or `Void` are returned; `voidReason != 0` exactly when `Void`.
interface IOutcomeResolver {
    /// @param source      allowlisted contract the outcome is read from (price feed, governor, outcome source)
    /// @param questionId  resolver-specific question at that source (0 for a price feed, a proposal id, ...)
    /// @param prediction  resolver-specific sealed prediction (UP / DOWN, YES / NO)
    /// @param sealedAt    block timestamp of the seal
    /// @param target      sealedAt + horizon
    /// @param maxGap      snapshot taken at seal time: longest tolerated source delay after a target time
    /// @param flatBandBps snapshot taken at seal time: moves within this band score FLAT (price resolvers)
    struct Query {
        address source;
        bytes32 questionId;
        uint8 prediction;
        uint64 sealedAt;
        uint64 target;
        uint32 maxGap;
        uint16 flatBandBps;
    }

    /// @notice Score a call. See the rules above.
    /// @param proof resolver-specific evidence chosen by the revealer (e.g. oracle round ids)
    /// @return outcome    Hit, Miss, Flat or Void
    /// @return voidReason a `VoidReasons` code; non-zero exactly when `outcome` is Void
    /// @return entryValue resolver-specific evidence stored with the call (e.g. the entry price)
    /// @return exitValue  resolver-specific evidence stored with the call (e.g. the exit price)
    /// @dev The two evidence values share one storage slot in the core, hence int128.
    function resolve(Query calldata q, bytes calldata proof)
        external
        view
        returns (Outcome outcome, uint8 voidReason, int128 entryValue, int128 exitValue);

    /// @notice Version of this interface. The core only lists resolvers that answer 1.
    function resolverInterfaceVersion() external pure returns (uint256);

    /// @notice Short constant label for indexers and UIs, e.g. "AggregatorV3Resolver".
    function resolverKind() external pure returns (string memory);
}
