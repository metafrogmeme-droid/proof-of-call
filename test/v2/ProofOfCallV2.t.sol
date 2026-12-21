// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {ProofOfCall} from "../../src/ProofOfCall.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {ScriptedResolver, MeddlingResolver, ValueSender} from "./utils/V2Mocks.sol";

contract ProofOfCallV2ConstructorTest is BaseV2Test {
    function test_constructor_setsState() public view {
        assertEq(poc.owner(), owner);
        assertEq(poc.pendingOwner(), address(0));
        assertEq(poc.defaultMaxGap(), GAP);
        assertEq(poc.defaultFlatBandBps(), BAND);
    }

    function test_constructor_emitsEvents() public {
        vm.expectEmit(true, true, false, false);
        emit ProofOfCallV2.OwnershipTransferred(address(0), owner);
        vm.expectEmit(false, false, false, true);
        emit ProofOfCallV2.DefaultsUpdated(GAP, BAND);
        new ProofOfCallV2(owner, GAP, BAND);
    }

    function test_constructor_startsWithEmptyAllowlists() public {
        ProofOfCallV2 fresh = new ProofOfCallV2(owner, GAP, BAND);
        assertFalse(fresh.isResolverAllowedAt(address(priceResolver), block.timestamp));
        assertFalse(fresh.isRouteAllowedAt(address(priceResolver), address(btc), block.timestamp));
    }

    function test_constructor_revert_zeroOwner() public {
        vm.expectRevert(bytes("POC: zero owner"));
        new ProofOfCallV2(address(0), GAP, BAND);
    }

    function test_constructor_revert_maxGapTooLow() public {
        vm.expectRevert(bytes("POC: max gap out of range"));
        new ProofOfCallV2(owner, 59, BAND);
    }

    function test_constructor_revert_maxGapTooHigh() public {
        vm.expectRevert(bytes("POC: max gap out of range"));
        new ProofOfCallV2(owner, 7 days + 1, BAND);
    }

    function test_constructor_revert_flatBandTooWide() public {
        vm.expectRevert(bytes("POC: flat band too wide"));
        new ProofOfCallV2(owner, GAP, 1001);
    }

    function test_constructor_boundsInclusive() public {
        ProofOfCallV2 p = new ProofOfCallV2(owner, 60, 1000);
        assertEq(p.defaultMaxGap(), 60);
        assertEq(p.defaultFlatBandBps(), 1000);
        p = new ProofOfCallV2(owner, 7 days, 0);
        assertEq(p.defaultMaxGap(), 7 days);
    }

    /// The limits and the outcome numbering are those of v1.
    function test_constants_matchV1() public {
        ProofOfCall v1 = new ProofOfCall(owner, GAP, BAND, new address[](0));
        assertEq(poc.BPS(), v1.BPS());
        assertEq(poc.MIN_HORIZON(), v1.MIN_HORIZON());
        assertEq(poc.MAX_HORIZON(), v1.MAX_HORIZON());
        assertEq(poc.MIN_REVEAL_WINDOW(), v1.MIN_REVEAL_WINDOW());
        assertEq(poc.MAX_REVEAL_WINDOW(), v1.MAX_REVEAL_WINDOW());
        assertEq(poc.MIN_MAX_GAP(), v1.MIN_MAX_GAP());
        assertEq(poc.MAX_MAX_GAP(), v1.MAX_MAX_GAP());
        assertEq(poc.MAX_FLAT_BAND_BPS(), v1.MAX_FLAT_BAND_BPS());
        assertEq(priceResolver.MAX_ANSWER(), v1.MAX_ANSWER());
        assertEq(priceResolver.UP(), v1.UP());
        assertEq(priceResolver.DOWN(), v1.DOWN());

        assertEq(uint8(Outcome.Open), uint8(ProofOfCall.Outcome.Open));
        assertEq(uint8(Outcome.Hit), uint8(ProofOfCall.Outcome.Hit));
        assertEq(uint8(Outcome.Miss), uint8(ProofOfCall.Outcome.Miss));
        assertEq(uint8(Outcome.Flat), uint8(ProofOfCall.Outcome.Flat));
        assertEq(uint8(Outcome.Void), uint8(ProofOfCall.Outcome.Void));
        assertEq(uint8(Outcome.Expired), uint8(ProofOfCall.Outcome.Expired));
        assertEq(VoidReasons.NONE, uint8(ProofOfCall.VoidReason.None));
        assertEq(VoidReasons.ENTRY_STALLED, uint8(ProofOfCall.VoidReason.EntryStalled));
        assertEq(VoidReasons.EXIT_STALLED, uint8(ProofOfCall.VoidReason.ExitStalled));
        assertEq(VoidReasons.ENTRY_BAD_DATA, uint8(ProofOfCall.VoidReason.EntryBadData));
        assertEq(VoidReasons.EXIT_BAD_DATA, uint8(ProofOfCall.VoidReason.ExitBadData));
    }

    function test_constants_batchBounds() public view {
        assertEq(poc.MAX_SEAL_BATCH(), 64);
        assertEq(poc.MAX_REVEAL_BATCH(), 32);
        assertEq(poc.MAX_EXPIRE_BATCH(), 64);
        assertEq(poc.MAX_LIST_PER_TX(), 32);
        assertEq(poc.MAX_PROOF_BYTES(), 512);
        assertEq(poc.RESOLVER_INTERFACE_VERSION(), 1);
    }

    /// Indexers can use one `Sealed` / `Expired` decoder for both versions.
    function test_events_sealedAndExpiredTopicsMatchV1() public pure {
        assertEq(ProofOfCallV2.Sealed.selector, ProofOfCall.Sealed.selector);
        assertEq(ProofOfCallV2.Expired.selector, ProofOfCall.Expired.selector);
    }
}

contract ProofOfCallV2OwnerTest is BaseV2Test {
    function test_setDefaults() public {
        vm.expectEmit(false, false, false, true, address(poc));
        emit ProofOfCallV2.DefaultsUpdated(2 hours, 25);
        vm.prank(owner);
        poc.setDefaults(2 hours, 25);
        assertEq(poc.defaultMaxGap(), 2 hours);
        assertEq(poc.defaultFlatBandBps(), 25);
    }

    function test_setDefaults_revert_notOwner() public {
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.setDefaults(2 hours, 25);
    }

    function test_setDefaults_revert_outOfRange() public {
        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: max gap out of range"));
        poc.setDefaults(59, 10);
        vm.expectRevert(bytes("POC: max gap out of range"));
        poc.setDefaults(7 days + 1, 10);
        vm.expectRevert(bytes("POC: flat band too wide"));
        poc.setDefaults(1 hours, 1001);
        vm.stopPrank();
    }

    /// Per-call snapshot: a later change of the defaults never reaches a sealed call.
    function test_setDefaults_doesNotChangeSealedCalls() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 60_030e8); // +5 bps: FLAT under the sealed 10 bps band
        vm.prank(owner);
        poc.setDefaults(1 minutes, 0); // would make it a HIT, and would void the 10 minute entry gap
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(c.maxGap, GAP);
        assertEq(c.flatBandBps, BAND);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Flat);
    }

    function test_setDefaults_appliesToNewSeals() public {
        vm.prank(owner);
        poc.setDefaults(2 hours, 0);
        uint256 s = vm.getBlockTimestamp();
        bytes32 c = _commit(_priceOpening(alice, ID, address(btc), UP, 0, 0));
        vm.startPrank(alice);
        vm.expectRevert(bytes("POC: reveal window too short")); // the window now has to cover the new maxGap
        poc.seal(ID, c, H, _revealBy(s, H));
        poc.seal(ID, c, H, uint64(s + H + 2 hours + 1 hours));
        vm.stopPrank();
        assertEq(poc.getCall(alice, ID).maxGap, 2 hours);
        assertEq(poc.getCall(alice, ID).flatBandBps, 0);
    }

    function test_twoStepOwnership() public {
        vm.expectEmit(true, true, false, false, address(poc));
        emit ProofOfCallV2.OwnershipTransferStarted(owner, bob);
        vm.prank(owner);
        poc.transferOwnership(bob);
        assertEq(poc.owner(), owner); // nothing changes until bob accepts
        assertEq(poc.pendingOwner(), bob);

        vm.expectRevert(bytes("POC: not pending owner"));
        vm.prank(alice);
        poc.acceptOwnership();

        vm.expectEmit(true, true, false, false, address(poc));
        emit ProofOfCallV2.OwnershipTransferred(owner, bob);
        vm.prank(bob);
        poc.acceptOwnership();
        assertEq(poc.owner(), bob);
        assertEq(poc.pendingOwner(), address(0));

        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(owner);
        poc.setDefaults(2 hours, 1);
        vm.prank(bob);
        poc.setDefaults(2 hours, 1);
    }

    function test_transferOwnership_revert_notOwner() public {
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.transferOwnership(alice);
    }

    function test_transferOwnership_cancel() public {
        vm.startPrank(owner);
        poc.transferOwnership(bob);
        poc.transferOwnership(address(0));
        vm.stopPrank();
        vm.expectRevert(bytes("POC: not pending owner"));
        vm.prank(bob);
        poc.acceptOwnership();
        assertEq(poc.owner(), owner);
    }

    function test_renounceOwnership_freezesAdminButNotCalls() public {
        vm.startPrank(owner);
        poc.transferOwnership(bob);
        vm.expectEmit(true, true, false, false, address(poc));
        emit ProofOfCallV2.OwnershipTransferred(owner, address(0));
        poc.renounceOwnership();
        vm.stopPrank();
        assertEq(poc.owner(), address(0));
        assertEq(poc.pendingOwner(), address(0));

        vm.expectRevert(bytes("POC: not pending owner"));
        vm.prank(bob);
        poc.acceptOwnership();
        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: not owner"));
        poc.setDefaults(2 hours, 1);
        vm.expectRevert(bytes("POC: not owner"));
        poc.retireResolver(address(priceResolver));
        vm.expectRevert(bytes("POC: not owner"));
        poc.addSources(address(priceResolver), new address[](0));
        vm.stopPrank();

        // Sealing, revealing and expiring keep working.
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_renounceOwnership_revert_notOwner() public {
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.renounceOwnership();
    }
}

contract ProofOfCallV2SealTest is BaseV2Test {
    bytes32 internal constant C = keccak256("commitment");

    function test_seal_storesAndEmits() public {
        uint256 s = block.timestamp;
        vm.expectEmit(true, true, false, true, address(poc));
        emit ProofOfCallV2.Sealed(alice, ID, C, uint64(s), H, _revealBy(s, H), GAP, BAND);
        vm.prank(alice);
        poc.seal(ID, C, H, _revealBy(s, H));

        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(c.commitment, C);
        assertEq(c.sealedAt, s);
        assertEq(c.horizon, H);
        assertEq(c.revealBy, _revealBy(s, H));
        assertEq(c.maxGap, GAP);
        assertEq(c.flatBandBps, BAND);
        _eq(c.outcome, Outcome.Open);
        // Nothing about the call is known on chain until reveal.
        assertEq(c.resolver, address(0));
        assertEq(c.source, address(0));
        assertEq(c.questionId, bytes32(0));
        assertEq(c.prediction, 0);
        assertEq(poc.scorecard(alice).sealedCalls, 1);
    }

    /// Anti-backdating: the seal time is the block time; no argument can set it.
    function test_seal_sealedAtIsBlockTimestamp() public {
        vm.warp(T0 + 77 days + 13);
        vm.prank(alice);
        poc.seal(ID, C, H, _revealBy(T0 + 77 days + 13, H));
        assertEq(poc.getCall(alice, ID).sealedAt, T0 + 77 days + 13);
    }

    function test_seal_namespacesArePerPublisher() public {
        uint64 rb = _revealBy(block.timestamp, H);
        vm.prank(alice);
        poc.seal(ID, C, H, rb);
        vm.prank(bob);
        poc.seal(ID, keccak256("other"), H, rb); // same id, other namespace
        assertEq(poc.getCall(alice, ID).commitment, C);
        assertEq(poc.getCall(bob, ID).commitment, keccak256("other"));
    }

    function test_seal_revert_zeroCommitment() public {
        vm.expectRevert(bytes("POC: zero commitment"));
        vm.prank(alice);
        poc.seal(ID, bytes32(0), H, _revealBy(block.timestamp, H));
    }

    function test_seal_revert_callExists() public {
        uint64 rb = _revealBy(block.timestamp, H);
        vm.startPrank(alice);
        poc.seal(ID, C, H, rb);
        vm.expectRevert(bytes("POC: call exists"));
        poc.seal(ID, keccak256("again"), H, rb);
        vm.stopPrank();
    }

    function test_seal_revert_callExistsAfterSettlement() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        _reveal(alice, ID, address(btc), UP, e, x);
        vm.expectRevert(bytes("POC: call exists"));
        vm.prank(alice);
        poc.seal(ID, C, H, _revealBy(vm.getBlockTimestamp(), H));
    }

    function test_seal_horizonBounds() public {
        uint256 s = block.timestamp;
        vm.startPrank(alice);
        vm.expectRevert(bytes("POC: horizon out of range"));
        poc.seal(ID, C, 5 minutes - 1, _revealBy(s, 5 minutes - 1));
        vm.expectRevert(bytes("POC: horizon out of range"));
        poc.seal(ID, C, 366 days + 1, _revealBy(s, 366 days + 1));
        vm.expectRevert(bytes("POC: horizon out of range"));
        poc.seal(ID, C, type(uint64).max, type(uint64).max);
        poc.seal(keccak256("min"), C, 5 minutes, _revealBy(s, 5 minutes));
        poc.seal(keccak256("max"), C, 366 days, _revealBy(s, 366 days));
        vm.stopPrank();
    }

    function test_seal_revealWindowBounds() public {
        uint256 s = block.timestamp;
        uint256 min = s + H + GAP + 1 hours;
        uint256 max = s + H + GAP + 30 days;
        vm.startPrank(alice);
        vm.expectRevert(bytes("POC: reveal window too short"));
        poc.seal(ID, C, H, uint64(min - 1));
        vm.expectRevert(bytes("POC: reveal window too long"));
        poc.seal(ID, C, H, uint64(max + 1));
        vm.expectRevert(bytes("POC: reveal window too long"));
        poc.seal(ID, C, H, type(uint64).max);
        vm.expectRevert(bytes("POC: reveal window too short"));
        poc.seal(ID, C, H, 0);
        poc.seal(keccak256("min"), C, H, uint64(min));
        poc.seal(keccak256("max"), C, H, uint64(max));
        vm.stopPrank();
    }

    function test_seal_revert_withValue() public {
        vm.deal(alice, 1 ether);
        bytes memory data = abi.encodeCall(poc.seal, (ID, C, H, _revealBy(block.timestamp, H)));
        vm.prank(alice);
        (bool ok,) = address(poc).call{value: 1}(data);
        assertFalse(ok);
        assertEq(address(poc).balance, 0);
    }
}

contract ProofOfCallV2RevealCoreTest is BaseV2Test {
    ScriptedResolver internal scripted;

    function setUp() public override {
        super.setUp();
        scripted = new ScriptedResolver();
        vm.startPrank(owner);
        poc.addResolvers(_one(address(scripted)));
        poc.addSources(address(scripted), _one(address(bin)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    function _scriptedOpening() internal view returns (ProofOfCallV2.Opening memory) {
        return _opening(alice, ID, address(scripted), address(bin), keccak256("q"), 7, hex"c0ffee");
    }

    /// Seal a call that opens against the scripted resolver, and move past its horizon.
    function _sealScripted() internal returns (ProofOfCallV2.Opening memory o) {
        o = _scriptedOpening();
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
    }

    function test_reveal_storesAndEmits() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.set(uint256(Outcome.Flat), 0, -5, 9);
        vm.expectEmit(true, true, true, true, address(poc));
        emit ProofOfCallV2.Revealed(
            alice, ID, address(scripted), address(bin), keccak256("q"), 7, Outcome.Flat, 0, -5, 9, hex"c0ffee"
        );
        vm.prank(bob); // anyone holding the opening may reveal
        _eq(poc.reveal(o), Outcome.Flat);

        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        _eq(c.outcome, Outcome.Flat);
        assertEq(c.voidReason, 0);
        assertEq(c.resolver, address(scripted));
        assertEq(c.source, address(bin));
        assertEq(c.questionId, keccak256("q"));
        assertEq(c.prediction, 7);
        assertEq(c.entryValue, -5);
        assertEq(c.exitValue, 9);
        assertEq(poc.scorecard(alice).flats, 1);
        assertEq(_settled(poc.scorecard(bob)), 0); // the revealer gets no credit
    }

    function test_reveal_eachOutcomeGoesToItsBucket() public {
        uint256[4] memory outcomes =
            [uint256(Outcome.Hit), uint256(Outcome.Miss), uint256(Outcome.Flat), uint256(Outcome.Void)];
        uint256 s = vm.getBlockTimestamp();
        ProofOfCallV2.Opening[4] memory os;
        for (uint256 i = 0; i < 4; ++i) {
            os[i] = _scriptedOpening();
            os[i].callId = bytes32(i);
            _sealOpening(os[i], H);
        }
        vm.warp(s + H);
        for (uint256 i = 0; i < 4; ++i) {
            scripted.set(outcomes[i], outcomes[i] == uint256(Outcome.Void) ? 2 : 0, 0, 0);
            assertEq(uint8(poc.reveal(os[i])), outcomes[i]);
        }
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.sealedCalls, 4);
        assertEq(card.hits, 1);
        assertEq(card.misses, 1);
        assertEq(card.flats, 1);
        assertEq(card.voids, 1);
        assertEq(card.expiries, 0);
        assertEq(poc.getCall(alice, bytes32(uint256(3))).voidReason, 2);
    }

    /// The resolver is asked with exactly the call's seal-time snapshot.
    function test_reveal_passesTheSnapshotToTheResolver() public {
        ProofOfCallV2.Opening memory o = _scriptedOpening();
        uint256 s = _sealOpening(o, H);
        vm.prank(owner);
        poc.setDefaults(3 hours, 77); // must not reach the call
        vm.warp(s + H);
        IOutcomeResolver.Query memory q =
            IOutcomeResolver.Query(address(bin), keccak256("q"), 7, uint64(s), uint64(s + H), GAP, BAND);
        vm.expectCall(address(scripted), abi.encodeCall(IOutcomeResolver.resolve, (q, bytes(hex"c0ffee"))));
        poc.reveal(o);
    }

    function test_reveal_revert_unknownCall() public {
        vm.expectRevert(bytes("POC: unknown call"));
        poc.reveal(_scriptedOpening());
    }

    function test_reveal_revert_unknownCallOtherPublisher() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        o.publisher = bob;
        vm.expectRevert(bytes("POC: unknown call"));
        poc.reveal(o);
    }

    function test_reveal_revert_doubleReveal() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        poc.reveal(o);
        vm.expectRevert(bytes("POC: already settled"));
        poc.reveal(o);
        assertEq(poc.scorecard(alice).hits, 1);
    }

    function test_reveal_revert_afterExpire() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        vm.warp(uint256(poc.getCall(alice, ID).revealBy) + 1);
        poc.expire(alice, ID);
        vm.expectRevert(bytes("POC: already settled"));
        poc.reveal(o);
    }

    function test_reveal_revert_early() public {
        ProofOfCallV2.Opening memory o = _scriptedOpening();
        uint256 s = _sealOpening(o, H);
        vm.expectRevert(bytes("POC: horizon not reached")); // same block as the seal
        poc.reveal(o);
        vm.warp(s + H - 1);
        vm.expectRevert(bytes("POC: horizon not reached"));
        poc.reveal(o);
        vm.warp(s + H);
        poc.reveal(o);
    }

    function test_reveal_atDeadlineExactly_thenClosed() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        uint256 rb = poc.getCall(alice, ID).revealBy;
        uint256 snap = vm.snapshotState();
        vm.warp(rb);
        poc.reveal(o);
        vm.revertToState(snap);
        vm.warp(rb + 1);
        vm.expectRevert(bytes("POC: reveal window closed"));
        poc.reveal(o);
    }

    function test_reveal_revert_wrongOpening_everyField() public {
        ProofOfCallV2.Opening memory good = _sealScripted();
        ProofOfCallV2.Opening memory o;

        o = _scriptedOpening();
        o.salt = keccak256("other salt");
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);

        o = _scriptedOpening();
        o.prediction = 8;
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);

        o = _scriptedOpening();
        o.questionId = keccak256("other question");
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);

        o = _scriptedOpening();
        o.source = address(btc);
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);

        o = _scriptedOpening();
        o.resolver = address(binResolver);
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);

        poc.reveal(good); // the exact opening still works
    }

    /// T1: a commitment copied into another namespace can never be opened there.
    function test_reveal_revert_openingForOtherPublisher() public {
        ProofOfCallV2.Opening memory o = _scriptedOpening();
        bytes32 c = _commit(o);
        uint256 s = vm.getBlockTimestamp();
        vm.prank(bob); // bob front-runs alice's seal with her commitment
        poc.seal(ID, c, H, _revealBy(s, H));
        vm.warp(s + H);
        o.publisher = bob;
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);
    }

    /// The proof is not part of the commitment, but it is bounded.
    function test_reveal_revert_proofTooLong() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        o.proof = new bytes(513);
        vm.expectRevert(bytes("POC: proof too long"));
        poc.reveal(o);
        o.proof = new bytes(512);
        poc.reveal(o);
    }

    function test_reveal_bubblesTheResolversRevertMessage() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.setMode(1);
        vm.expectRevert(bytes("SCRIPTED: no"));
        poc.reveal(o);
    }

    function test_reveal_bubblesACustomError() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.setMode(7);
        vm.expectRevert(abi.encodeWithSelector(ScriptedResolver.Custom.selector, 42));
        poc.reveal(o);
    }

    function test_reveal_revert_resolverRevertsWithoutData() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.setMode(2);
        vm.expectRevert(bytes("POC: resolver reverted"));
        poc.reveal(o);
    }

    function test_reveal_revert_resolverBurnsAllGas() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.setMode(6);
        vm.expectRevert(bytes("POC: resolver reverted"));
        poc.reveal{gas: 2_000_000}(o);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
    }

    function test_reveal_revert_badResolution_wrongLength() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        for (uint8 mode = 3; mode <= 5; ++mode) {
            scripted.setMode(mode);
            vm.expectRevert(bytes("POC: bad resolution"));
            poc.reveal(o);
        }
        scripted.setMode(0);
        poc.reveal(o);
    }

    function test_reveal_revert_badResolution_outcomeOutOfRange() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        uint256[4] memory bad = [uint256(Outcome.Open), uint256(Outcome.Expired), 6, type(uint256).max];
        for (uint256 i = 0; i < bad.length; ++i) {
            scripted.set(bad[i], 0, 0, 0);
            vm.expectRevert(bytes("POC: bad resolution"));
            poc.reveal(o);
        }
        scripted.set(256 + uint256(Outcome.Hit), 0, 0, 0); // would truncate to Hit
        vm.expectRevert(bytes("POC: bad resolution"));
        poc.reveal(o);
    }

    function test_reveal_revert_badResolution_voidReasonMismatch() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        scripted.set(uint256(Outcome.Void), 0, 0, 0); // void without a reason
        vm.expectRevert(bytes("POC: bad resolution"));
        poc.reveal(o);
        scripted.set(uint256(Outcome.Hit), 1, 0, 0); // a scored call with a void reason
        vm.expectRevert(bytes("POC: bad resolution"));
        poc.reveal(o);
        scripted.set(uint256(Outcome.Void), 256, 0, 0); // reason does not fit a byte
        vm.expectRevert(bytes("POC: bad resolution"));
        poc.reveal(o);
        scripted.set(uint256(Outcome.Void), 255, 0, 0);
        _eq(poc.reveal(o), Outcome.Void);
        assertEq(poc.getCall(alice, ID).voidReason, 255);
    }

    /// The two evidence values share one slot: a value outside int128 is rejected, never truncated.
    function test_reveal_revert_badResolution_evidenceOutOfRange() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        int256 max = type(int128).max;
        int256 min = type(int128).min;
        int256[2][4] memory bad =
            [[max + 1, int256(0)], [int256(0), max + 1], [min - 1, int256(0)], [int256(0), min - 1]];
        for (uint256 i = 0; i < bad.length; ++i) {
            scripted.set(uint256(Outcome.Hit), 0, bad[i][0], bad[i][1]);
            vm.expectRevert(bytes("POC: bad resolution"));
            poc.reveal(o);
        }
        scripted.set(uint256(Outcome.Hit), 0, max, min);
        poc.reveal(o);
        assertEq(poc.getCall(alice, ID).entryValue, type(int128).max);
        assertEq(poc.getCall(alice, ID).exitValue, type(int128).min);
    }

    /// A failed reveal leaves the call open and the scorecard untouched.
    function test_reveal_failureChangesNothing() public {
        ProofOfCallV2.Opening memory o = _sealScripted();
        bytes32 before = keccak256(abi.encode(poc.getCall(alice, ID), poc.scorecard(alice)));
        scripted.setMode(1);
        vm.expectRevert();
        poc.reveal(o);
        scripted.set(0, 0, 0, 0);
        scripted.setMode(0);
        vm.expectRevert();
        poc.reveal(o);
        assertEq(keccak256(abi.encode(poc.getCall(alice, ID), poc.scorecard(alice))), before);
    }

    /// The resolver is reached by STATICCALL: it cannot write its own storage or re-enter the core.
    function test_reveal_resolverCannotChangeState() public {
        MeddlingResolver meddler = new MeddlingResolver(poc);
        vm.startPrank(owner);
        poc.addResolvers(_one(address(meddler)));
        poc.addSources(address(meddler), _one(address(bin)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1);

        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(meddler), address(bin), 0, 1, "");
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);

        vm.expectRevert(bytes("POC: resolver reverted"));
        poc.reveal(o);
        assertEq(meddler.counter(), 0);

        meddler.setReenter(true);
        vm.expectRevert(bytes("POC: resolver reverted"));
        poc.reveal(o);
        assertEq(poc.getCall(address(meddler), keccak256("reentered")).sealedAt, 0);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
    }
}

contract ProofOfCallV2ExpireTest is BaseV2Test {
    function test_expire_countsAsMiss() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        vm.warp(uint256(_revealBy(s, H)) + 1);
        vm.expectEmit(true, true, true, false, address(poc));
        emit ProofOfCallV2.Expired(alice, ID, bob);
        vm.prank(bob); // anyone
        poc.expire(alice, ID);

        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.misses, 1);
        assertEq(card.expiries, 1);
        assertEq(card.sealedCalls, 1);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Expired);
        assertEq(_settled(poc.scorecard(bob)), 0);
    }

    function test_expire_revert_unknownCall() public {
        vm.expectRevert(bytes("POC: unknown call"));
        poc.expire(alice, ID);
    }

    function test_expire_revert_windowOpen() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        vm.expectRevert(bytes("POC: reveal window open"));
        poc.expire(alice, ID);
        vm.warp(_revealBy(s, H)); // the deadline itself still belongs to the reveal window
        vm.expectRevert(bytes("POC: reveal window open"));
        poc.expire(alice, ID);
    }

    function test_expire_revert_afterReveal() public {
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        _reveal(alice, ID, address(btc), UP, e, x);
        vm.warp(uint256(poc.getCall(alice, ID).revealBy) + 1);
        vm.expectRevert(bytes("POC: already settled"));
        poc.expire(alice, ID);
    }

    function test_expire_revert_double() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        vm.warp(uint256(_revealBy(s, H)) + 1);
        poc.expire(alice, ID);
        vm.expectRevert(bytes("POC: already settled"));
        poc.expire(alice, ID);
        assertEq(poc.scorecard(alice).misses, 1);
    }

    /// Fail closed: a commitment that can never be opened (here: an unlisted source) ends as a MISS.
    function test_expire_unopenableCallEndsAsMiss() public {
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(priceResolver), address(gov), 0, UP, _rounds(1, 2));
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: source not allowed"));
        poc.reveal(o);
        vm.warp(uint256(_revealBy(s, H)) + 1);
        poc.expire(alice, ID);
        assertEq(poc.scorecard(alice).misses, 1);
    }
}

contract ProofOfCallV2ValueAndViewsTest is BaseV2Test {
    function test_rejectsPlainValue() public {
        ValueSender sender = new ValueSender();
        vm.deal(address(sender), 1 ether);
        assertFalse(sender.send(address(poc), 1));
        assertFalse(sender.send(address(priceResolver), 1));
        assertFalse(sender.send(address(govResolver), 1));
        assertFalse(sender.send(address(binResolver), 1));
        assertEq(address(poc).balance, 0);
    }

    function test_rejectsUnknownSelector() public {
        (bool ok,) = address(poc).call(abi.encodeWithSignature("upgradeTo(address)", address(this)));
        assertFalse(ok);
    }

    function test_computeCommitment_matchesSpec() public view {
        bytes32 expected = keccak256(
            abi.encode(
                block.chainid,
                address(poc),
                alice,
                ID,
                address(priceResolver),
                address(btc),
                bytes32(uint256(5)),
                UP,
                SALT
            )
        );
        assertEq(
            poc.computeCommitment(alice, ID, address(priceResolver), address(btc), bytes32(uint256(5)), UP, SALT),
            expected
        );
    }

    function test_computeCommitment_bindsChainId() public {
        bytes32 a = _commit(_priceOpening(alice, ID, address(btc), UP, 0, 0));
        vm.chainId(1990);
        assertTrue(a != _commit(_priceOpening(alice, ID, address(btc), UP, 0, 0)));
    }

    function test_computeCommitment_bindsContract() public {
        ProofOfCallV2 other = new ProofOfCallV2(owner, GAP, BAND);
        assertTrue(
            poc.computeCommitment(alice, ID, address(priceResolver), address(btc), 0, UP, SALT)
                != other.computeCommitment(alice, ID, address(priceResolver), address(btc), 0, UP, SALT)
        );
    }

    /// A v1 commitment for the same call never equals the v2 one (different contract, different preimage).
    function test_computeCommitment_differsFromV1() public {
        ProofOfCall v1 = new ProofOfCall(owner, GAP, BAND, new address[](0));
        assertTrue(
            v1.computeCommitment(alice, ID, address(btc), UP, SALT)
                != poc.computeCommitment(alice, ID, address(priceResolver), address(btc), 0, UP, SALT)
        );
    }

    function test_views_unknownEntriesAreEmpty() public {
        address x = makeAddr("x");
        assertEq(poc.getCall(alice, ID).sealedAt, 0);
        assertEq(poc.scorecard(x).sealedCalls, 0);
        assertEq(poc.resolverState(x).addedAt, 0);
        assertEq(poc.sourceState(address(priceResolver), x).addedAt, 0);
        assertFalse(poc.isResolverAllowedAt(x, block.timestamp));
        assertFalse(poc.isSourceAllowedAt(address(priceResolver), x, block.timestamp));
        assertFalse(poc.isRouteAllowedAt(address(priceResolver), x, block.timestamp));
    }

    function test_resolvers_describeThemselves() public view {
        assertEq(priceResolver.resolverInterfaceVersion(), 1);
        assertEq(govResolver.resolverInterfaceVersion(), 1);
        assertEq(binResolver.resolverInterfaceVersion(), 1);
        assertEq(priceResolver.resolverKind(), "AggregatorV3Resolver");
        assertEq(govResolver.resolverKind(), "GovernorOutcomeResolver");
        assertEq(binResolver.resolverKind(), "BinaryOutcomeResolver");
    }
}
