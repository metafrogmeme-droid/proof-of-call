// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IGovernorLike
/// @notice The three read functions of an OpenZeppelin-style Governor (v4.9+ / v5, ERC-6372 clock) that
///         GovernorOutcomeResolver needs.
/// @dev Written for this project; no external package is imported.
interface IGovernorLike {
    /// @notice ProposalState: 0 Pending, 1 Active, 2 Canceled, 3 Defeated, 4 Succeeded, 5 Queued, 6 Expired,
    ///         7 Executed. Reverts for an unknown proposal.
    function state(uint256 proposalId) external view returns (uint8);

    /// @notice Last timepoint at which votes can be cast, in the unit of `clock()`.
    function proposalDeadline(uint256 proposalId) external view returns (uint256);

    /// @notice ERC-6372 clock. Only governors whose clock is `block.timestamp` are supported.
    function clock() external view returns (uint48);
}
