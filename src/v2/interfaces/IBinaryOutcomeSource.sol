// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IBinaryOutcomeSource
/// @notice Minimal read interface for any contract that settles yes/no questions on chain: a DAO or
///         committee outcome registry, a macro-data oracle, an agent escrow ("was job N released?").
///
/// A source may only be allowlisted for BinaryOutcomeResolver if it guarantees that:
///   - once `status` is non-zero for a question, neither `status` nor `resolvedAt` ever changes again;
///   - `resolvedAt` is the `block.timestamp` of the transaction that resolved the question, never an
///     earlier or a later time.
interface IBinaryOutcomeSource {
    /// @return status     0 unresolved, 1 YES, 2 NO, 3 invalid / cancelled
    /// @return resolvedAt block timestamp at which the outcome became final; ignored while unresolved
    function outcomeOf(bytes32 questionId) external view returns (uint8 status, uint64 resolvedAt);
}
