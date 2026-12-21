// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {ProofOfCall} from "../../src/ProofOfCall.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {MockAggregatorV3} from "../../src/mocks/MockAggregatorV3.sol";
import {QuirkyFeed} from "../utils/TestFeeds.sol";

/// @notice The v1 reveal scenarios, run through ProofOfCallV2 + AggregatorV3Resolver. Same inputs, same
///         outcomes, same void reasons, same revert messages as test/ProofOfCall.t.sol.
contract AggregatorV3ResolverTest is BaseV2Test {
    function _voidReason() internal view returns (uint8) {
        return poc.getCall(alice, ID).voidReason;
    }

    // ------------------------------------------------------------- scoring

    function test_price_hitUp() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectEmit(true, true, true, true, address(poc));
        emit ProofOfCallV2.Revealed(
            alice,
            ID,
            address(priceResolver),
            address(btc),
            bytes32(0),
            UP,
            Outcome.Hit,
            VoidReasons.NONE,
            60_000e8,
            61_000e8,
            abi.encode(e, x)
        );
        vm.prank(bob);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);

        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        _eq(c.outcome, Outcome.Hit);
        assertEq(c.resolver, address(priceResolver));
        assertEq(c.source, address(btc));
        assertEq(c.questionId, bytes32(0));
        assertEq(c.prediction, UP);
        assertEq(c.entryValue, 60_000e8);
        assertEq(c.exitValue, 61_000e8);
        assertEq(poc.scorecard(alice).hits, 1);
        assertEq(poc.scorecard(bob).hits, 0);
    }

    function test_price_hitDown() public {
        (uint80 e, uint80 x) = _scenario(DOWN, 60_000e8, 59_000e8);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Hit);
    }

    function test_price_missUp() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 59_000e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Miss);
        assertEq(poc.scorecard(alice).misses, 1);
    }

    function test_price_missDown() public {
        (uint80 e, uint80 x) = _scenario(DOWN, 60_000e8, 61_000e8);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Miss);
    }

    function test_price_flatInsideBand() public {
        // 10 bps of 60_000 = 60. A move of exactly 60 is FLAT, 60 + 1e-8 is not.
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 60_060e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Flat);
        assertEq(poc.scorecard(alice).flats, 1);
    }

    function test_price_flatBoundaryDown() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 59_940e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Flat);
    }

    function test_price_justOutsideBand() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 60_060e8 + 1);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_price_zeroBand_unchangedIsFlat() public {
        vm.prank(owner);
        poc.setDefaults(GAP, 0);
        (uint80 e, uint80 x) = _scenario(DOWN, 60_000e8, 60_000e8);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Flat);
    }

    function test_price_zeroBand_tinyMoveScores() public {
        vm.prank(owner);
        poc.setDefaults(GAP, 0);
        (uint80 e, uint80 x) = _scenario(DOWN, 60_000e8, 60_000e8 - 1);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Hit);
    }

    function test_price_atHorizonExactly() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(1e8, s);
        uint80 x = btc.pushRound(2e8, s + H);
        vm.warp(s + H);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_price_extremePricesNoOverflow() public {
        int256 maxA = priceResolver.MAX_ANSWER();
        (uint80 e, uint80 x) = _scenario(DOWN, maxA, 1);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Hit);
    }

    function test_price_extremePricesUp() public {
        int256 maxA = priceResolver.MAX_ANSWER();
        (uint80 e, uint80 x) = _scenario(UP, 1, maxA);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_price_sameRoundForEntryAndExit_isVoidWhenGapTooLarge() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 r = btc.pushRound(61_000e8, s + H); // first update after the seal is at the horizon
        vm.warp(s + H + 1);
        _eq(_reveal(alice, ID, address(btc), UP, r, r), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_STALLED);
    }

    function test_price_sameRoundForEntryAndExit_flatWhenShortHorizon() public {
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(btc), UP, 0, 0);
        uint256 s = _sealOpening(o, 5 minutes);
        uint80 r = btc.pushRound(61_000e8, s + 10 minutes);
        vm.warp(s + 10 minutes);
        _eq(_reveal(alice, ID, address(btc), UP, r, r), Outcome.Flat);
    }

    // ------------------------------------------------------------- void paths

    function test_price_void_entryGapTooLarge() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + GAP + 1);
        uint80 x = btc.pushRound(61_000e8, s + H);
        vm.warp(s + H);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(c.voidReason, VoidReasons.ENTRY_STALLED);
        assertEq(c.entryValue, 0);
        assertEq(c.exitValue, 0);
        assertEq(poc.scorecard(alice).voids, 1);
    }

    function test_price_entryGapAtLimitIsScored() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + GAP);
        uint80 x = btc.pushRound(61_000e8, s + H + GAP);
        vm.warp(s + H + GAP);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_price_void_exitGapTooLarge() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1);
        uint80 x = btc.pushRound(61_000e8, s + H + GAP + 1);
        vm.warp(s + H + GAP + 1);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_STALLED);
    }

    function test_price_void_entryStallProof() public {
        // No update at all since the seal: latest round (pre-seal) is a valid stall proof.
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 latest = btc.latestRound();
        vm.warp(s + H + GAP + 1);
        _eq(_reveal(alice, ID, address(btc), UP, latest, latest), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_STALLED);
    }

    function test_price_void_exitStallProof() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1 minutes);
        vm.warp(s + H + GAP + 1);
        _eq(_reveal(alice, ID, address(btc), UP, e, e), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_STALLED);
    }

    function test_price_revert_stallProofTooEarly() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1 minutes);
        vm.warp(s + H + GAP); // not yet strictly past target + maxGap
        vm.expectRevert(bytes("POC: no round after target yet"));
        _reveal(alice, ID, address(btc), UP, e, e);
    }

    function test_price_void_entryZeroAnswer() public {
        (uint80 e, uint80 x) = _scenario(UP, 0, 61_000e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_BAD_DATA);
    }

    function test_price_void_exitNegativeAnswer() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, -1);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_BAD_DATA);
    }

    function test_price_void_answerAboveMax() public {
        int256 tooBig = priceResolver.MAX_ANSWER() + 1;
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, tooBig);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_BAD_DATA);
    }

    function test_price_void_answerMinInt() public {
        (uint80 e, uint80 x) = _scenario(UP, type(int256).min, 1e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_BAD_DATA);
    }

    function test_price_void_answeredInEarlierRound() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1 minutes);
        btc.setRound(e + 1, 61_000e8, s + H, s + H, e); // carried-over answer
        vm.warp(s + H + 1);
        _eq(_reveal(alice, ID, address(btc), UP, e, e + 1), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_BAD_DATA);
    }

    function test_price_void_updatedAtInFuture() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H + 30 minutes);
        vm.warp(s + H + 1); // the exit round claims a time that has not happened yet
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.EXIT_BAD_DATA);
    }

    function test_price_entryVoidTakesPrecedence() public {
        (uint80 e, uint80 x) = _scenario(UP, 0, -5);
        _reveal(alice, ID, address(btc), UP, e, x);
        assertEq(_voidReason(), VoidReasons.ENTRY_BAD_DATA);
    }

    function test_price_entryBadDataTakesPrecedenceOverExitStall() public {
        // The entry round has a bad answer and the feed then goes silent. Same order as v1: entry first.
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(0, s + 1 minutes);
        vm.warp(s + H + GAP + 1);
        _eq(_reveal(alice, ID, address(btc), UP, e, e), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_BAD_DATA);
    }

    function test_price_entryStallTakesPrecedenceOverExitBadData() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + GAP + 1); // too late to be a fair entry price
        uint80 x = btc.pushRound(0, s + H + 1 minutes);
        vm.warp(s + H + 2 minutes);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Void);
        assertEq(_voidReason(), VoidReasons.ENTRY_STALLED);
    }

    // --------------------------------------------------------- reverts: opening contents

    function test_price_revert_badDirection() public {
        for (uint8 dir = 0; dir <= 3; dir += 3) {
            ProofOfCallV2.Opening memory o = _priceOpening(alice, bytes32(uint256(dir)), address(btc), dir, 1, 2);
            uint256 s = _sealOpening(o, H);
            vm.warp(s + H);
            vm.expectRevert(bytes("POC: bad direction"));
            poc.reveal(o);
        }
    }

    /// A price call has no question id; a commitment sealed with one can never be opened.
    function test_price_revert_nonZeroQuestion() public {
        ProofOfCallV2.Opening memory o =
            _opening(alice, ID, address(priceResolver), address(btc), bytes32(uint256(1)), UP, _rounds(1, 2));
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: bad question"));
        poc.reveal(o);
    }

    function test_price_revert_malformedProof() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(btc), UP, e, x);

        o.proof = "";
        vm.expectRevert(bytes("POC: bad proof"));
        poc.reveal(o);
        o.proof = abi.encode(e);
        vm.expectRevert(bytes("POC: bad proof"));
        poc.reveal(o);
        o.proof = abi.encode(e, x, uint256(0));
        vm.expectRevert(bytes("POC: bad proof"));
        poc.reveal(o);
        o.proof = abi.encode(uint256(e) | (1 << 80), x); // dirty high bits must not alias a valid round
        vm.expectRevert(bytes("POC: bad proof"));
        poc.reveal(o);
        o.proof = abi.encode(e, uint256(x) | (1 << 255));
        vm.expectRevert(bytes("POC: bad proof"));
        poc.reveal(o);

        o.proof = abi.encode(e, x);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    // --------------------------------------------------------- reverts: round proofs

    function test_price_revert_zeroRound() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: zero round"));
        _reveal(alice, ID, address(btc), UP, 0, x);
        vm.expectRevert(bytes("POC: zero round"));
        _reveal(alice, ID, address(btc), UP, e, 0);
    }

    function test_price_revert_roundUnreadable() public {
        (uint80 e,) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: round unreadable"));
        _reveal(alice, ID, address(btc), UP, e, 999);
    }

    function test_price_revert_feedReverting() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        btc.setReverting(true);
        vm.expectRevert(bytes("POC: round unreadable"));
        _reveal(alice, ID, address(btc), UP, e, x);
    }

    function test_price_revert_entryRoundBeforeSeal() public {
        // Round 2 is from before the seal and is not the latest: rejected (no look-back pricing).
        (, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: round before target"));
        _reveal(alice, ID, address(btc), UP, 2, x);
    }

    function test_price_revert_exitRoundBeforeHorizon() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: round before target"));
        _reveal(alice, ID, address(btc), UP, e, x - 1);
    }

    function test_price_revert_entryNotFirstAfterSeal() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: not first round after target"));
        _reveal(alice, ID, address(btc), UP, e + 1, x); // a later, more convenient entry price
    }

    function test_price_revert_exitNotFirstAfterHorizon() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        btc.pushRound(70_000e8, vm.getBlockTimestamp());
        vm.expectRevert(bytes("POC: not first round after target"));
        _reveal(alice, ID, address(btc), UP, e, x + 1);
    }

    function test_price_revert_roundAfterOneStampedExactlyAtTheTarget() public {
        // A round stamped exactly at the seal time (or at the horizon) is the first round at or after it.
        // The round that follows is not, and cannot be picked instead.
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s);
        btc.pushRound(50_000e8, s + 1 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H);
        btc.pushRound(40_000e8, s + H + 1 minutes);
        vm.warp(s + H + 2 minutes);

        vm.expectRevert(bytes("POC: not first round after target"));
        _reveal(alice, ID, address(btc), UP, e + 1, x);
        vm.expectRevert(bytes("POC: not first round after target"));
        _reveal(alice, ID, address(btc), UP, e, x + 1);

        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_price_revert_noExitRoundYet() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 1);
        vm.warp(s + H + 1);
        vm.expectRevert(bytes("POC: no round after target yet"));
        _reveal(alice, ID, address(btc), UP, e, e);
    }

    function test_price_revert_previousRoundMissing() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        btc.setRound(10, 60_000e8, s + 1, s + 1, 10); // gap in round ids: 3..9 missing
        btc.setRound(11, 61_000e8, s + H, s + H, 11);
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: previous round unreadable"));
        _reveal(alice, ID, address(btc), UP, 10, 11);
    }

    function test_price_roundOneNeedsNoPredecessor() public {
        MockAggregatorV3 fresh = new MockAggregatorV3("FRESH");
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(fresh)));
        uint256 s = _seal(alice, ID, address(fresh), DOWN);
        uint80 e = fresh.pushRound(5e8, s + 1);
        uint80 x = fresh.pushRound(4e8, s + H);
        vm.warp(s + H);
        assertEq(e, 1);
        _eq(_reveal(alice, ID, address(fresh), DOWN, e, x), Outcome.Hit);
    }

    /// A publisher cannot void a losing call with a wrong proof: it reverts, and the call stays open.
    function test_price_losingCallCannotBeVoidedWithABadProof() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 59_000e8); // a MISS
        uint80[4] memory badEntries = [uint80(0), 1, 2, e + 1];
        for (uint256 i = 0; i < badEntries.length; ++i) {
            vm.expectRevert();
            _reveal(alice, ID, address(btc), UP, badEntries[i], x);
        }
        _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Miss);
    }

    // --------------------------------------------------------- the resolver on its own

    /// `resolve` is a plain view: anyone can ask it directly, e.g. to preflight a reveal.
    function test_price_resolveDirectly() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        IOutcomeResolver.Query memory q = IOutcomeResolver.Query(
            address(btc), bytes32(0), UP, c.sealedAt, c.sealedAt + c.horizon, c.maxGap, c.flatBandBps
        );
        (Outcome o, uint8 reason, int128 entry, int128 exit) = priceResolver.resolve(q, abi.encode(e, x));
        _eq(o, Outcome.Hit);
        assertEq(reason, 0);
        assertEq(entry, 60_000e8);
        assertEq(exit, 61_000e8);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Open); // asking changes nothing
    }
}

contract AggregatorV3ResolverQuirkyFeedTest is BaseV2Test {
    QuirkyFeed internal q;
    uint256 internal s;

    function setUp() public override {
        super.setUp();
        q = new QuirkyFeed();
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(q)));
        q.set(1, 100e8, block.timestamp - 1);
        s = _seal(alice, ID, address(q), UP);
        q.set(2, 100e8, s + 1);
        q.set(3, 110e8, s + H);
        vm.warp(s + H);
    }

    function test_quirky_happyPath() public {
        _eq(_reveal(alice, ID, address(q), UP, 2, 3), Outcome.Hit);
    }

    function test_quirky_revert_roundIdMismatch() public {
        q.setLieAboutId(2);
        vm.expectRevert(bytes("POC: round id mismatch"));
        _reveal(alice, ID, address(q), UP, 2, 3);
    }

    function test_quirky_revert_previousRoundIdMismatch() public {
        q.setLieAboutId(1);
        vm.expectRevert(bytes("POC: previous round id mismatch"));
        _reveal(alice, ID, address(q), UP, 2, 3);
    }

    function test_quirky_revert_previousRoundReverts() public {
        q.setRevertOn(1);
        vm.expectRevert(bytes("POC: previous round unreadable"));
        _reveal(alice, ID, address(q), UP, 2, 3);
    }

    function test_quirky_revert_latestRoundUnreadable() public {
        q.setLatestReverts(true);
        vm.warp(s + H + GAP + 1);
        vm.expectRevert(bytes("POC: latest round unreadable"));
        _reveal(alice, ID, address(q), UP, 1, 3); // round 1 is pre-seal: needs a latest-round read
    }
}

/// @notice Differential test: the same call sealed in the deployed-style v1 contract and in v2, against the
///         same feed, revealed with the same inputs at the same time, must give the same result: the same
///         outcome, void reason and prices, or a revert with the same message.
contract AggregatorV3ResolverDifferentialTest is BaseV2Test {
    ProofOfCall internal v1;
    MockAggregatorV3 internal feed;

    struct Case {
        uint8 dir;
        uint64 horizon;
        uint256 sealedAt;
        uint80 rounds;
        uint80 entry;
        uint80 exit;
    }

    function setUp() public override {
        super.setUp();
        feed = new MockAggregatorV3("DIFF / USD");
        v1 = new ProofOfCall(owner, GAP, BAND, _one(address(feed)));
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(feed)));
    }

    function _rand(uint256 seed, string memory tag) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, tag)));
    }

    /// First round with updatedAt >= t, else the latest round (the only candidate for a stall proof).
    function _find(uint256 t, uint80 n) internal view returns (uint80) {
        for (uint80 r = 1; r <= n; ++r) {
            (,,, uint256 u,) = feed.getRoundData(r);
            if (u >= t) return r;
        }
        return n;
    }

    /// Up to 7 rounds around the seal and the target, with a share of unusable answers.
    function _writeRounds(uint256 seed, uint256 s, uint64 horizon, uint32 gap) internal returns (uint80 n) {
        n = uint80(_rand(seed, "n") % 8);
        uint256 t = s - (_rand(seed, "start") % 2 hours);
        for (uint80 i = 1; i <= n; ++i) {
            uint256 r = _rand(seed, string(abi.encodePacked("round", i)));
            // Steps are sized so that rounds land before the seal, between seal and target, and after.
            t += (r % 3 == 0) ? (r >> 8) % (uint256(gap) + 2) : (r >> 8) % (uint256(horizon) + uint256(gap));
            int256 answer = int256(bound(r >> 40, 1, 1e14));
            uint256 kind = (r >> 200) % 16;
            if (kind == 0) answer = 0;
            else if (kind == 1) answer = -int256(bound(r >> 40, 1, 1e14));
            else if (kind == 2) answer = type(int128).max;
            else if (kind == 3) answer = int256(type(int128).max) + 1;
            uint80 answeredIn = (r >> 210) % 12 == 0 ? i - 1 : i;
            feed.setRound(i, answer, t, t, answeredIn);
        }
    }

    function testFuzz_differential_v1AndV2Agree(
        uint256 seed,
        uint8 dir,
        uint64 horizon,
        uint32 gap,
        uint16 band,
        uint256 when,
        uint80 entry,
        uint80 exit,
        bool exactRounds
    ) public {
        Case memory k;
        k.dir = uint8(bound(dir, 0, 3)); // 0 and 3 are invalid directions
        k.horizon = uint64(bound(horizon, 5 minutes, 2 days));
        gap = uint32(bound(gap, 1 minutes, 6 hours));
        band = uint16(bound(band, 0, 1000));

        vm.startPrank(owner);
        v1.setDefaults(gap, band);
        poc.setDefaults(gap, band);
        vm.stopPrank();

        // Seal the same call in both contracts, in the same block.
        k.sealedAt = vm.getBlockTimestamp();
        uint64 revealBy = uint64(k.sealedAt + k.horizon + gap + 1 hours);
        bytes32 c1 = v1.computeCommitment(alice, ID, address(feed), k.dir, SALT);
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(feed), k.dir, 0, 0);
        bytes32 c2 = _commit(o);
        vm.startPrank(alice);
        v1.seal(ID, c1, k.horizon, revealBy);
        poc.seal(ID, c2, k.horizon, revealBy);
        vm.stopPrank();

        k.rounds = _writeRounds(seed, k.sealedAt, k.horizon, gap);
        if (exactRounds && k.rounds != 0) {
            k.entry = _find(k.sealedAt, k.rounds);
            k.exit = _find(k.sealedAt + k.horizon, k.rounds);
        } else {
            k.entry = uint80(bound(entry, 0, uint256(k.rounds) + 2));
            k.exit = uint80(bound(exit, 0, uint256(k.rounds) + 2));
        }
        o.proof = _rounds(k.entry, k.exit);

        // Mostly inside the reveal window, sometimes before the horizon or after the deadline.
        vm.warp(bound(when, k.sealedAt + k.horizon - 10 minutes, uint256(revealBy) + 10 minutes));

        (bool ok1, bytes memory ret1) =
            address(v1).call(abi.encodeCall(v1.reveal, (alice, ID, address(feed), k.dir, SALT, k.entry, k.exit)));
        (bool ok2, bytes memory ret2) = address(poc).call(abi.encodeCall(poc.reveal, (o)));

        assertEq(ok1, ok2, "one version revealed, the other reverted");
        assertEq(ret1, ret2, "different outcome or revert message");

        ProofOfCall.Call memory a = v1.getCall(alice, ID);
        ProofOfCallV2.Call memory b = poc.getCall(alice, ID);
        assertEq(uint8(a.outcome), uint8(b.outcome), "outcome");
        assertEq(uint8(a.voidReason), b.voidReason, "void reason");
        assertEq(a.entryPrice, b.entryValue, "entry price");
        assertEq(a.exitPrice, b.exitValue, "exit price");
        assertEq(a.sealedAt, b.sealedAt);
        assertEq(a.maxGap, b.maxGap);
        assertEq(a.flatBandBps, b.flatBandBps);

        ProofOfCall.Scorecard memory s1 = v1.scorecard(alice);
        ProofOfCallV2.Scorecard memory s2 = poc.scorecard(alice);
        assertEq(abi.encode(s1), abi.encode(s2), "scorecard");
        if (ok1) {
            assertEq(a.feed, b.source);
            assertEq(a.direction, b.prediction);
        }
    }

    /// The differential fuzz test must actually reach every outcome, not only reverts.
    function test_differential_reachesEveryOutcome() public {
        uint256[6] memory seen;
        for (uint256 seed = 0; seed < 400; ++seed) {
            uint256 snap = vm.snapshotState();
            uint8 dir = uint8(1 + seed % 2);
            uint256 s = vm.getBlockTimestamp();
            ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(feed), dir, 0, 0);
            _sealOpening(o, H);
            uint80 n = _writeRounds(seed, s, H, GAP);
            if (n != 0) {
                o.proof = _rounds(_find(s, n), _find(s + H, n));
                vm.warp(s + H + GAP + 1);
                try poc.reveal(o) returns (Outcome out) {
                    seen[uint8(out)]++;
                } catch {
                    seen[0]++;
                }
            }
            vm.revertToState(snap);
        }
        assertGt(seen[uint8(Outcome.Hit)], 0, "no HIT generated");
        assertGt(seen[uint8(Outcome.Miss)], 0, "no MISS generated");
        assertGt(seen[uint8(Outcome.Void)], 0, "no VOID generated");
    }
}
