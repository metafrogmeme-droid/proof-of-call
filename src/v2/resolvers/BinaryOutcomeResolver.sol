// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IBinaryOutcomeSource} from "../interfaces/IBinaryOutcomeSource.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../interfaces/IOutcomeResolver.sol";

/// @title BinaryOutcomeResolver
/// @notice Scores a yes/no forecast against any allowlisted `IBinaryOutcomeSource`: a DAO or committee
///         outcome registry, a macro-data oracle, an agent escrow. Stateless; UNAUDITED DRAFT
///         (docs/v2-design.md).
///
///   - `source` is the outcome source, `questionId` its question id, `prediction` YES (1) or NO (2),
///     `proof` must be empty.
///   - No look-back: the question must have been resolved strictly after the seal, otherwise the opening
///     is rejected for good and the call expires as a MISS.
///   - The question must be resolved within `maxGap` after the call's target. If it is still unresolved
///     after that, or was resolved later than that, the call is VOID (EXIT_STALLED) either way, so the
///     result does not depend on when the call is revealed.
///   - A question the source declares invalid gives VOID (INVALIDATED). While the question is unresolved
///     and `target + maxGap` has not passed, the reveal reverts.
/// `entryValue` is the resolution timestamp, `exitValue` the status that was read.
contract BinaryOutcomeResolver is IOutcomeResolver {
    uint8 public constant YES = 1;
    uint8 public constant NO = 2;

    // `IBinaryOutcomeSource` status codes.
    uint8 internal constant STATUS_UNRESOLVED = 0;
    uint8 internal constant STATUS_YES = 1;
    uint8 internal constant STATUS_INVALID = 3;

    function resolverInterfaceVersion() external pure returns (uint256) {
        return 1;
    }

    function resolverKind() external pure returns (string memory) {
        return "BinaryOutcomeResolver";
    }

    /// @inheritdoc IOutcomeResolver
    function resolve(Query calldata q, bytes calldata proof)
        external
        view
        returns (Outcome outcome, uint8 voidReason, int128 entryValue, int128 exitValue)
    {
        require(q.prediction == YES || q.prediction == NO, "BIN: bad prediction");
        require(proof.length == 0, "BIN: bad proof");

        uint8 status;
        uint64 resolvedAt;
        try IBinaryOutcomeSource(q.source).outcomeOf(q.questionId) returns (uint8 s, uint64 at) {
            (status, resolvedAt) = (s, at);
        } catch {
            revert("BIN: source unreadable");
        }

        uint256 limit = uint256(q.target) + q.maxGap;
        if (status == STATUS_UNRESOLVED) {
            require(block.timestamp > limit, "BIN: not resolved yet");
            return (Outcome.Void, VoidReasons.EXIT_STALLED, 0, 0);
        }
        require(resolvedAt > q.sealedAt, "BIN: resolved before seal");
        require(resolvedAt <= block.timestamp, "BIN: resolved in the future");

        entryValue = int128(uint128(resolvedAt));
        exitValue = int128(uint128(status));
        if (resolvedAt > limit) return (Outcome.Void, VoidReasons.EXIT_STALLED, entryValue, exitValue);
        if (status == STATUS_INVALID) return (Outcome.Void, VoidReasons.INVALIDATED, entryValue, exitValue);
        if (status > STATUS_INVALID) return (Outcome.Void, VoidReasons.EXIT_BAD_DATA, entryValue, exitValue);

        outcome = ((status == STATUS_YES) == (q.prediction == YES)) ? Outcome.Hit : Outcome.Miss;
        return (outcome, VoidReasons.NONE, entryValue, exitValue);
    }
}
