// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IGovernorLike} from "../interfaces/IGovernorLike.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../interfaces/IOutcomeResolver.sol";

/// @title GovernorOutcomeResolver
/// @notice Scores a forecast of a DAO vote ("proposal N will pass / fail") against an OpenZeppelin-style
///         Governor. Stateless; UNAUDITED DRAFT (docs/v2-design.md).
///
///   - `source` is the governor, `questionId` the proposal id, `prediction` PASS (1) or FAIL (2), `proof`
///     must be empty.
///   - PASS means the vote succeeded: state Succeeded, Queued, Expired or Executed. FAIL means Defeated.
///   - No look-back: voting must still have been open when the call was sealed (`proposalDeadline` is
///     after `sealedAt`), otherwise the opening is rejected for good and the call expires as a MISS.
///   - The vote must end within `maxGap` after the call's target. If its deadline is later, the call is
///     VOID (EXIT_STALLED) whatever the vote does afterwards, so the result does not depend on when the
///     call is revealed.
///   - A cancelled proposal gives VOID (INVALIDATED). While the vote is not final the reveal reverts.
///   - Only governors whose ERC-6372 clock is `block.timestamp` are supported; a block-number governor
///     is rejected, and a call sealed against one expires as a MISS.
/// `entryValue` is the proposal deadline, `exitValue` the proposal state that was read.
contract GovernorOutcomeResolver is IOutcomeResolver {
    uint8 public constant PASS = 1;
    uint8 public constant FAIL = 2;

    // OpenZeppelin `IGovernor.ProposalState`.
    uint8 internal constant STATE_PENDING = 0;
    uint8 internal constant STATE_ACTIVE = 1;
    uint8 internal constant STATE_CANCELED = 2;
    uint8 internal constant STATE_DEFEATED = 3;
    uint8 internal constant STATE_EXECUTED = 7; // 4 Succeeded, 5 Queued, 6 Expired, 7 Executed: the vote passed

    function resolverInterfaceVersion() external pure returns (uint256) {
        return 1;
    }

    function resolverKind() external pure returns (string memory) {
        return "GovernorOutcomeResolver";
    }

    /// @inheritdoc IOutcomeResolver
    function resolve(Query calldata q, bytes calldata proof)
        external
        view
        returns (Outcome outcome, uint8 voidReason, int128 entryValue, int128 exitValue)
    {
        require(q.prediction == PASS || q.prediction == FAIL, "GOV: bad prediction");
        require(proof.length == 0, "GOV: bad proof");
        IGovernorLike governor = IGovernorLike(q.source);
        uint256 proposalId = uint256(q.questionId);

        try governor.clock() returns (uint48 timepoint) {
            require(timepoint == block.timestamp, "GOV: clock is not a timestamp");
        } catch {
            revert("GOV: clock unreadable");
        }

        uint256 deadline;
        try governor.proposalDeadline(proposalId) returns (uint256 d) {
            deadline = d;
        } catch {
            revert("GOV: deadline unreadable");
        }
        require(deadline > q.sealedAt, "GOV: decided before seal");

        uint256 limit = uint256(q.target) + q.maxGap;
        if (deadline > limit) {
            require(block.timestamp > limit, "GOV: not final yet");
            return (Outcome.Void, VoidReasons.EXIT_STALLED, 0, 0);
        }

        uint8 state;
        try governor.state(proposalId) returns (uint8 s) {
            state = s;
        } catch {
            revert("GOV: state unreadable");
        }
        require(state != STATE_PENDING && state != STATE_ACTIVE, "GOV: not final yet");

        // deadline <= limit < 2^66 here, so the cast cannot truncate.
        entryValue = int128(uint128(deadline));
        exitValue = int128(uint128(state));
        if (state == STATE_CANCELED) return (Outcome.Void, VoidReasons.INVALIDATED, entryValue, exitValue);
        if (state > STATE_EXECUTED) return (Outcome.Void, VoidReasons.EXIT_BAD_DATA, entryValue, exitValue);

        bool passed = state != STATE_DEFEATED;
        outcome = (passed == (q.prediction == PASS)) ? Outcome.Hit : Outcome.Miss;
        return (outcome, VoidReasons.NONE, entryValue, exitValue);
    }
}
