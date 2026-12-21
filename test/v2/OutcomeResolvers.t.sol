// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../../src/v2/interfaces/IOutcomeResolver.sol";

/// @notice GovernorOutcomeResolver: forecasts of DAO votes.
contract GovernorOutcomeResolverTest is BaseV2Test {
    uint8 internal constant PASS = 1;
    uint8 internal constant FAIL = 2;
    uint256 internal constant PID = 0xabc;

    // OpenZeppelin ProposalState
    uint8 internal constant PENDING = 0;
    uint8 internal constant ACTIVE = 1;
    uint8 internal constant CANCELED = 2;
    uint8 internal constant DEFEATED = 3;
    uint8 internal constant SUCCEEDED = 4;
    uint8 internal constant QUEUED = 5;
    uint8 internal constant EXPIRED = 6;
    uint8 internal constant EXECUTED = 7;

    function _govOpening(bytes32 id, uint8 prediction) internal view returns (ProofOfCallV2.Opening memory) {
        return _opening(alice, id, address(govResolver), address(gov), bytes32(PID), prediction, "");
    }

    /// Seal a forecast on proposal PID whose vote ends `voteEndsIn` seconds after the seal with `finalState`.
    function _forecast(uint8 prediction, uint256 voteEndsIn, uint8 finalState)
        internal
        returns (ProofOfCallV2.Opening memory o, uint256 s)
    {
        o = _govOpening(ID, prediction);
        s = _sealOpening(o, H);
        gov.propose(PID, s + voteEndsIn, finalState);
    }

    function test_gov_passHit_storesEvidence() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        vm.warp(s + H);
        vm.expectEmit(true, true, true, true, address(poc));
        emit ProofOfCallV2.Revealed(
            alice,
            ID,
            address(govResolver),
            address(gov),
            bytes32(PID),
            PASS,
            Outcome.Hit,
            VoidReasons.NONE,
            int128(uint128(s + 2 hours)),
            int128(uint128(SUCCEEDED)),
            ""
        );
        _eq(poc.reveal(o), Outcome.Hit);
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(c.resolver, address(govResolver));
        assertEq(c.source, address(gov));
        assertEq(c.questionId, bytes32(PID));
        assertEq(c.entryValue, int256(s + 2 hours));
        assertEq(c.exitValue, int256(uint256(SUCCEEDED)));
    }

    /// Succeeded, Queued, Expired and Executed all mean the vote passed; Defeated means it failed.
    function test_gov_stateTable() public {
        uint8[5] memory states = [DEFEATED, SUCCEEDED, QUEUED, EXPIRED, EXECUTED];
        for (uint256 i = 0; i < states.length; ++i) {
            for (uint8 prediction = PASS; prediction <= FAIL; ++prediction) {
                uint256 snap = vm.snapshotState();
                (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(prediction, 2 hours, states[i]);
                vm.warp(s + H);
                bool passed = states[i] != DEFEATED;
                _eq(poc.reveal(o), passed == (prediction == PASS) ? Outcome.Hit : Outcome.Miss);
                vm.revertToState(snap);
            }
        }
    }

    function test_gov_canceledIsVoid() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(FAIL, 2 hours, CANCELED);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.INVALIDATED);
        assertEq(poc.scorecard(alice).voids, 1);
    }

    function test_gov_unknownStateIsVoid() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, 8);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_BAD_DATA);
    }

    /// The vote may end up to maxGap after the target; the reveal waits for it.
    function test_gov_voteEndingInsideMaxGap_waitsThenScores() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(FAIL, H + GAP, DEFEATED);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);
        vm.warp(s + H + GAP); // the last second of voting: still Active
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);
        vm.warp(s + H + GAP + 1);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    /// A vote that ends later than target + maxGap is VOID, and stays VOID whatever it decides later.
    function test_gov_voteEndingAfterMaxGap_isVoidWhenever() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, H + GAP + 1, SUCCEEDED);
        vm.warp(s + H + GAP);
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);

        uint256 snap = vm.snapshotState();
        vm.warp(s + H + GAP + 1); // vote still open
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_STALLED);
        vm.revertToState(snap);

        vm.warp(s + H + GAP + 30 minutes); // vote over and succeeded: the forecast would have been right
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_STALLED);
    }

    /// No look-back: a proposal whose vote was already over at seal time can never be opened.
    function test_gov_revert_decidedBeforeSeal() public {
        gov.propose(PID, vm.getBlockTimestamp() - 1, SUCCEEDED);
        ProofOfCallV2.Opening memory o = _govOpening(ID, PASS);
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: decided before seal"));
        poc.reveal(o);
        // ... so it ends as a MISS.
        vm.warp(uint256(_revealBy(s, H)) + 1);
        poc.expire(alice, ID);
        assertEq(poc.scorecard(alice).misses, 1);
    }

    function test_gov_revert_sealedInTheLastSecondOfVoting() public {
        gov.propose(PID, vm.getBlockTimestamp(), SUCCEEDED);
        ProofOfCallV2.Opening memory o = _govOpening(ID, PASS);
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: decided before seal"));
        poc.reveal(o);
    }

    function test_gov_revert_unknownProposal() public {
        ProofOfCallV2.Opening memory o = _govOpening(ID, PASS);
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: decided before seal")); // deadline 0
        poc.reveal(o);
    }

    /// A proposal may be created after the forecast was sealed.
    function test_gov_proposalCreatedAfterTheSeal() public {
        ProofOfCallV2.Opening memory o = _govOpening(ID, FAIL);
        uint256 s = _sealOpening(o, H);
        vm.warp(s + 1 hours);
        gov.propose(PID, s + 3 hours, DEFEATED);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    function test_gov_revert_pendingOrActiveForced() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        vm.warp(s + H);
        gov.force(PID, PENDING);
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);
        gov.force(PID, ACTIVE);
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);
    }

    function test_gov_revert_badPrediction() public {
        for (uint8 p = 0; p <= 3; p += 3) {
            ProofOfCallV2.Opening memory o = _govOpening(bytes32(uint256(p)), p);
            uint256 s = _sealOpening(o, H);
            gov.propose(PID, s + 2 hours, SUCCEEDED);
            vm.warp(s + H);
            vm.expectRevert(bytes("GOV: bad prediction"));
            poc.reveal(o);
        }
    }

    function test_gov_revert_nonEmptyProof() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        vm.warp(s + H);
        o.proof = hex"00";
        vm.expectRevert(bytes("GOV: bad proof"));
        poc.reveal(o);
    }

    /// A governor that counts in block numbers is rejected: its deadline is not a time.
    function test_gov_revert_blockNumberClock() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        gov.setBlockNumberClock(true);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: clock is not a timestamp"));
        poc.reveal(o);
    }

    function test_gov_revert_unreadableGovernor() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        vm.warp(s + H);
        gov.setReverts(true, false, false);
        vm.expectRevert(bytes("GOV: clock unreadable"));
        poc.reveal(o);
        gov.setReverts(false, true, false);
        vm.expectRevert(bytes("GOV: deadline unreadable"));
        poc.reveal(o);
        gov.setReverts(false, false, true);
        vm.expectRevert(bytes("GOV: state unreadable"));
        poc.reveal(o);
        gov.setReverts(false, false, false);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    /// A deadline moved out while voting (late-quorum extension) is honoured: the latest deadline counts.
    function test_gov_extendedDeadline() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(PASS, 2 hours, SUCCEEDED);
        vm.warp(s + 1 hours);
        gov.setDeadline(PID, s + H + 30 minutes);
        vm.warp(s + H);
        vm.expectRevert(bytes("GOV: not final yet"));
        poc.reveal(o);
        vm.warp(s + H + 30 minutes + 1);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    /// The result does not depend on when, inside the reveal window, the call is revealed.
    function testFuzz_gov_resultIndependentOfRevealTime(
        uint8 prediction,
        uint8 finalState,
        uint256 voteEndsIn,
        uint256 t1,
        uint256 t2
    ) public {
        prediction = uint8(bound(prediction, 1, 2));
        finalState = uint8(bound(finalState, 2, 9));
        voteEndsIn = bound(voteEndsIn, 1, H + GAP + 2 hours);
        bytes32 expected = _expected(prediction, finalState, voteEndsIn);
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(prediction, voteEndsIn, finalState);
        uint256 rb = _revealBy(s, H);

        _checkAt(o, bound(t1, s + H, rb), expected, false);
        _checkAt(o, bound(t2, s + H, rb), expected, false);
        // It can always be revealed at the deadline: nothing is left to expire by force.
        _checkAt(o, rb, expected, true);
    }

    /// A reveal at time `t` either is not possible yet or gives exactly `expected`.
    function _checkAt(ProofOfCallV2.Opening memory o, uint256 t, bytes32 expected, bool mustSucceed) internal {
        (bool ok, bytes32 digest) = _tryAt(o, t);
        if (mustSucceed) assertTrue(ok, "not revealable at the deadline");
        if (ok) assertEq(digest, expected, "result differs from the reference model");
    }

    /// Reference model of the documented rules.
    function _expected(uint8 prediction, uint8 finalState, uint256 voteEndsIn) internal pure returns (bytes32) {
        if (voteEndsIn > H + GAP) return keccak256(abi.encode(Outcome.Void, VoidReasons.EXIT_STALLED));
        if (finalState == CANCELED) return keccak256(abi.encode(Outcome.Void, VoidReasons.INVALIDATED));
        if (finalState > EXECUTED) return keccak256(abi.encode(Outcome.Void, VoidReasons.EXIT_BAD_DATA));
        bool hit = (finalState != DEFEATED) == (prediction == PASS);
        return keccak256(abi.encode(hit ? Outcome.Hit : Outcome.Miss, VoidReasons.NONE));
    }

    /// Reveal at time `t` in a throwaway fork of the state; returns a digest of the settled call.
    function _tryAt(ProofOfCallV2.Opening memory o, uint256 t) internal returns (bool ok, bytes32 digest) {
        uint256 snap = vm.snapshotState();
        vm.warp(t);
        try poc.reveal(o) {
            ok = true;
            ProofOfCallV2.Call memory c = poc.getCall(o.publisher, o.callId);
            digest = keccak256(abi.encode(c.outcome, c.voidReason));
        } catch {}
        vm.revertToState(snap);
    }
}

/// @notice BinaryOutcomeResolver: yes/no forecasts against an on-chain outcome source.
contract BinaryOutcomeResolverTest is BaseV2Test {
    bytes32 internal constant Q = keccak256("Will escrow job 17 be released?");

    function _binOpening(bytes32 id, uint8 prediction) internal view returns (ProofOfCallV2.Opening memory) {
        return _opening(alice, id, address(binResolver), address(bin), Q, prediction, "");
    }

    function _forecast(uint8 prediction) internal returns (ProofOfCallV2.Opening memory o, uint256 s) {
        o = _binOpening(ID, prediction);
        s = _sealOpening(o, H);
    }

    function test_bin_yesHit_storesEvidence() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + 1 hours);
        bin.resolve(Q, 1);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Hit);
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(c.resolver, address(binResolver));
        assertEq(c.source, address(bin));
        assertEq(c.questionId, Q);
        assertEq(c.prediction, YES);
        assertEq(c.entryValue, int256(s + 1 hours));
        assertEq(c.exitValue, 1);
    }

    function test_bin_truthTable() public {
        for (uint8 status = 1; status <= 2; ++status) {
            for (uint8 prediction = YES; prediction <= NO; ++prediction) {
                uint256 snap = vm.snapshotState();
                (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(prediction);
                vm.warp(s + 1 hours);
                bin.resolve(Q, status);
                vm.warp(s + H);
                _eq(poc.reveal(o), status == prediction ? Outcome.Hit : Outcome.Miss);
                vm.revertToState(snap);
            }
        }
    }

    function test_bin_invalidQuestionIsVoid() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + 1 hours);
        bin.resolve(Q, 3);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.INVALIDATED);
    }

    function test_bin_unknownStatusIsVoid() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + 1 hours);
        bin.resolve(Q, 4);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_BAD_DATA);
    }

    /// Resolution may come up to maxGap after the target; the reveal waits for it.
    function test_bin_resolvedInsideMaxGap_waitsThenScores() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(NO);
        vm.warp(s + H);
        vm.expectRevert(bytes("BIN: not resolved yet"));
        poc.reveal(o);
        vm.warp(s + H + GAP);
        vm.expectRevert(bytes("BIN: not resolved yet"));
        poc.reveal(o);
        bin.resolve(Q, 2); // exactly at target + maxGap: still in time
        _eq(poc.reveal(o), Outcome.Hit);
    }

    function test_bin_unresolvedAfterMaxGap_isVoid() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + H + GAP + 1);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_STALLED);
        assertEq(poc.getCall(alice, ID).exitValue, 0);
    }

    /// Resolved too late: VOID as well, so waiting for the answer gives the publisher no choice.
    function test_bin_resolvedAfterMaxGap_isVoidToo() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + H + GAP + 1);
        bin.resolve(Q, 1); // the forecast was right, but too late
        vm.warp(s + H + GAP + 20 minutes);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, VoidReasons.EXIT_STALLED);
    }

    /// No look-back: an outcome that was already final when the call was sealed can never be opened.
    function test_bin_revert_resolvedBeforeSeal() public {
        bin.resolve(Q, 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + H);
        vm.expectRevert(bytes("BIN: resolved before seal"));
        poc.reveal(o);
        vm.warp(uint256(_revealBy(s, H)) + 1);
        poc.expire(alice, ID);
        assertEq(poc.scorecard(alice).misses, 1);
    }

    /// Sealing in the same block as the resolution is look-back too (the outcome is visible in that block).
    function test_bin_revert_resolvedInTheSealBlock() public {
        bin.resolve(Q, 1);
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + H);
        vm.expectRevert(bytes("BIN: resolved before seal"));
        poc.reveal(o);
    }

    function test_bin_revert_resolvedInTheFuture() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        bin.force(Q, 1, uint64(s + H + 10 minutes)); // a source that stamps a time that has not come
        vm.warp(s + H);
        vm.expectRevert(bytes("BIN: resolved in the future"));
        poc.reveal(o);
        vm.warp(s + H + 10 minutes);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    function test_bin_revert_badPrediction() public {
        for (uint8 p = 0; p <= 3; p += 3) {
            ProofOfCallV2.Opening memory o = _binOpening(bytes32(uint256(p)), p);
            uint256 s = _sealOpening(o, H);
            vm.warp(s + H);
            vm.expectRevert(bytes("BIN: bad prediction"));
            poc.reveal(o);
        }
    }

    function test_bin_revert_nonEmptyProof() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + 1 hours);
        bin.resolve(Q, 1);
        vm.warp(s + H);
        o.proof = hex"01";
        vm.expectRevert(bytes("BIN: bad proof"));
        poc.reveal(o);
    }

    function test_bin_revert_sourceUnreadable() public {
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(YES);
        vm.warp(s + 1 hours);
        bin.resolve(Q, 1);
        bin.setReverting(true);
        vm.warp(s + H);
        vm.expectRevert(bytes("BIN: source unreadable"));
        poc.reveal(o);
        bin.setReverting(false);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    function test_bin_resolveDirectly() public {
        uint256 s = vm.getBlockTimestamp();
        vm.warp(s + 1 hours);
        bin.resolve(Q, 2);
        vm.warp(s + H);
        IOutcomeResolver.Query memory q =
            IOutcomeResolver.Query(address(bin), Q, NO, uint64(s), uint64(s + H), GAP, BAND);
        (Outcome o, uint8 reason, int128 entry, int128 exit) = binResolver.resolve(q, "");
        _eq(o, Outcome.Hit);
        assertEq(reason, 0);
        assertEq(entry, int256(s + 1 hours));
        assertEq(exit, 2);
    }

    /// With a well-behaved source the result does not depend on when the call is revealed, and a call
    /// can always be revealed at its deadline.
    function testFuzz_bin_resultIndependentOfRevealTime(
        uint8 prediction,
        uint8 status,
        uint256 resolveAfter,
        bool neverResolved,
        uint256 t1,
        uint256 t2
    ) public {
        prediction = uint8(bound(prediction, 1, 2));
        status = uint8(bound(status, 1, 5));
        resolveAfter = bound(resolveAfter, 1, H + GAP + 1 hours);
        bytes32 expected = _expected(prediction, status, neverResolved || resolveAfter > H + GAP);
        (ProofOfCallV2.Opening memory o, uint256 s) = _forecast(prediction);
        uint256 rb = _revealBy(s, H);

        // The source resolves (if ever) at `resolveAt`; try a reveal at t1, at t2 and at the deadline.
        uint256 resolveAt = neverResolved ? type(uint256).max : s + resolveAfter;
        _checkAt(o, bound(t1, s + H, rb), resolveAt, status, expected, false);
        _checkAt(o, bound(t2, s + H, rb), resolveAt, status, expected, false);
        _checkAt(o, rb, resolveAt, status, expected, true);
    }

    /// A reveal at time `t` either is not possible yet or gives exactly `expected`.
    function _checkAt(
        ProofOfCallV2.Opening memory o,
        uint256 t,
        uint256 resolveAt,
        uint8 status,
        bytes32 expected,
        bool mustSucceed
    ) internal {
        (bool ok, bytes32 digest) = _tryAt(o, t, resolveAt, status);
        if (mustSucceed) assertTrue(ok, "not revealable at the deadline");
        if (ok) assertEq(digest, expected, "result differs from the reference model");
    }

    /// Reference model of the documented rules.
    function _expected(uint8 prediction, uint8 status, bool late) internal pure returns (bytes32) {
        if (late) return keccak256(abi.encode(Outcome.Void, VoidReasons.EXIT_STALLED));
        if (status == 3) return keccak256(abi.encode(Outcome.Void, VoidReasons.INVALIDATED));
        if (status > 3) return keccak256(abi.encode(Outcome.Void, VoidReasons.EXIT_BAD_DATA));
        return keccak256(abi.encode(status == prediction ? Outcome.Hit : Outcome.Miss, VoidReasons.NONE));
    }

    /// Reveal at time `t` in a throwaway fork of the state, with the source resolving at `resolveAt`.
    function _tryAt(ProofOfCallV2.Opening memory o, uint256 t, uint256 resolveAt, uint8 status)
        internal
        returns (bool ok, bytes32 digest)
    {
        uint256 snap = vm.snapshotState();
        if (resolveAt <= t) {
            vm.warp(resolveAt);
            bin.resolve(Q, status);
        }
        vm.warp(t);
        try poc.reveal(o) {
            ok = true;
            ProofOfCallV2.Call memory c = poc.getCall(o.publisher, o.callId);
            digest = keccak256(abi.encode(c.outcome, c.voidReason));
        } catch {}
        vm.revertToState(snap);
    }
}
