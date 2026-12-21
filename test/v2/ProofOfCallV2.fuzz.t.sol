// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {Outcome} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {MockAggregatorV3} from "../../src/mocks/MockAggregatorV3.sol";
import {ScriptedResolver} from "./utils/V2Mocks.sol";

contract ProofOfCallV2FuzzTest is BaseV2Test {
    bytes32 internal constant C = keccak256("c");

    // ------------------------------------------------------------------ commitment

    /// Any change to any committed field gives a different commitment.
    function testFuzz_commitment_bindsEveryField(
        ProofOfCallV2.Opening memory a,
        ProofOfCallV2.Opening memory b,
        uint8 which
    ) public view {
        which = uint8(bound(which, 0, 6));
        ProofOfCallV2.Opening memory x = _copy(a);
        if (which == 0) {
            vm.assume(b.publisher != a.publisher);
            x.publisher = b.publisher;
        } else if (which == 1) {
            vm.assume(b.callId != a.callId);
            x.callId = b.callId;
        } else if (which == 2) {
            vm.assume(b.resolver != a.resolver);
            x.resolver = b.resolver;
        } else if (which == 3) {
            vm.assume(b.source != a.source);
            x.source = b.source;
        } else if (which == 4) {
            vm.assume(b.questionId != a.questionId);
            x.questionId = b.questionId;
        } else if (which == 5) {
            vm.assume(b.prediction != a.prediction);
            x.prediction = b.prediction;
        } else {
            vm.assume(b.salt != a.salt);
            x.salt = b.salt;
        }
        assertTrue(_commitOf(a) != _commitOf(x));
        // The proof is evidence, not part of the commitment.
        x = _copy(a);
        x.proof = b.proof;
        assertEq(_commitOf(a), _commitOf(x));
    }

    function _copy(ProofOfCallV2.Opening memory o) internal pure returns (ProofOfCallV2.Opening memory) {
        return
            ProofOfCallV2.Opening(
                o.publisher, o.callId, o.resolver, o.source, o.questionId, o.prediction, o.salt, o.proof
            );
    }

    function _commitOf(ProofOfCallV2.Opening memory o) internal view returns (bytes32) {
        return poc.computeCommitment(o.publisher, o.callId, o.resolver, o.source, o.questionId, o.prediction, o.salt);
    }

    /// A sealed call only opens with its exact salt.
    function testFuzz_reveal_wrongSaltReverts(bytes32 salt, bytes32 wrong) public {
        vm.assume(salt != wrong);
        uint256 s = block.timestamp;
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(btc), UP, 0, 0);
        o.salt = salt;
        bytes32 c = _commitOf(o);
        vm.prank(alice);
        poc.seal(ID, c, H, _revealBy(s, H));
        o.proof = _rounds(btc.pushRound(1e8, s + 1), btc.pushRound(2e8, s + H));
        vm.warp(s + H);
        o.salt = wrong;
        vm.expectRevert(bytes("POC: wrong opening"));
        poc.reveal(o);
        o.salt = salt; // the right salt still works afterwards
        _eq(poc.reveal(o), Outcome.Hit);
    }

    // ------------------------------------------------------------------ seal bounds

    /// The reason `seal` would give for (horizon, revealBy) sealed now, or "" if it is accepted.
    function _sealVerdict(uint64 horizon, uint64 revealBy) internal view returns (bytes memory) {
        uint256 target = vm.getBlockTimestamp() + uint256(horizon);
        if (horizon < 5 minutes || horizon > 366 days) return "POC: horizon out of range";
        if (uint256(revealBy) < target + GAP + 1 hours) return "POC: reveal window too short";
        if (uint256(revealBy) > target + GAP + 30 days) return "POC: reveal window too long";
        return "";
    }

    /// Seal accepts exactly the documented horizon / window ranges.
    function testFuzz_seal_bounds(uint64 horizon, uint64 revealBy) public {
        bytes memory verdict = _sealVerdict(horizon, revealBy);
        vm.prank(alice);
        if (verdict.length != 0) {
            vm.expectRevert(verdict);
            poc.seal(ID, C, horizon, revealBy);
            assertEq(poc.getCall(alice, ID).sealedAt, 0);
        } else {
            poc.seal(ID, C, horizon, revealBy);
            assertEq(poc.getCall(alice, ID).revealBy, revealBy);
            assertEq(poc.getCall(alice, ID).sealedAt, block.timestamp);
        }
    }

    /// Every item of a batch passes exactly the checks of `seal`: one fuzzed item at a fuzzed position
    /// makes the whole batch revert with that item's reason, or the batch is stored completely.
    function testFuzz_sealBatch_everyItemIsChecked(uint8 n, uint8 at, uint64 horizon, uint64 revealBy, bool zero)
        public
    {
        n = uint8(bound(n, 1, 64));
        at = uint8(bound(at, 0, n - 1));
        ProofOfCallV2.SealItem[] memory items = new ProofOfCallV2.SealItem[](n);
        for (uint256 i = 0; i < n; ++i) {
            items[i] = ProofOfCallV2.SealItem(bytes32(i), C, H, _revealBy(block.timestamp, H));
        }
        items[at] = ProofOfCallV2.SealItem(bytes32(uint256(at)), zero ? bytes32(0) : C, horizon, revealBy);
        bytes memory verdict = zero ? bytes("POC: zero commitment") : _sealVerdict(horizon, revealBy);

        vm.prank(alice);
        if (verdict.length != 0) {
            vm.expectRevert(verdict);
            poc.sealBatch(items);
            assertEq(poc.scorecard(alice).sealedCalls, 0);
            assertEq(poc.getCall(alice, bytes32(0)).sealedAt, 0);
        } else {
            poc.sealBatch(items);
            assertEq(poc.scorecard(alice).sealedCalls, n);
            assertEq(poc.getCall(alice, bytes32(uint256(at))).revealBy, revealBy);
        }
    }

    /// A batch leaves exactly the state that the same seals sent one by one leave.
    function testFuzz_sealBatch_equalsSingleSeals(uint8 n, uint256 seed, address publisher) public {
        n = uint8(bound(n, 1, 64));
        ProofOfCallV2.SealItem[] memory items = new ProofOfCallV2.SealItem[](n);
        for (uint256 i = 0; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint64 horizon = uint64(bound(r, 5 minutes, 366 days));
            uint64 rb = uint64(block.timestamp + horizon + GAP + bound(r >> 64, 1 hours, 30 days));
            items[i] = ProofOfCallV2.SealItem(bytes32(i), keccak256(abi.encode(r)), horizon, rb);
        }

        uint256 snap = vm.snapshotState();
        vm.startPrank(publisher);
        for (uint256 i = 0; i < n; ++i) {
            poc.seal(items[i].callId, items[i].commitment, items[i].horizon, items[i].revealBy);
        }
        vm.stopPrank();
        bytes32 expected = _digest(publisher, n);
        vm.revertToState(snap);

        vm.prank(publisher);
        poc.sealBatch(items);
        assertEq(_digest(publisher, n), expected);
        if (publisher != alice) assertEq(poc.scorecard(alice).sealedCalls, 0);
    }

    function _digest(address publisher, uint256 n) internal view returns (bytes32 d) {
        d = keccak256(abi.encode(poc.scorecard(publisher)));
        for (uint256 i = 0; i < n; ++i) {
            d = keccak256(abi.encode(d, poc.getCall(publisher, bytes32(i))));
        }
    }

    // ------------------------------------------------------------------ timing

    /// Reveal works exactly inside [sealedAt + horizon, revealBy]; expire exactly after revealBy.
    /// `reveal` / `revealBatch` and `expire` / `expireBatch` agree on every boundary.
    function testFuzz_revealAndExpireTiming(uint64 horizon, uint256 extraWindow, uint256 when, bool batch) public {
        horizon = uint64(bound(horizon, 5 minutes, 30 days));
        extraWindow = bound(extraWindow, 0, 30 days - 1 hours);
        uint256 s = block.timestamp;
        uint64 rb = uint64(s + horizon + GAP + 1 hours + extraWindow);
        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](1);
        os[0] = _priceOpening(alice, ID, address(btc), UP, 0, 0);
        bytes32 c = _commit(os[0]);
        vm.prank(alice);
        poc.seal(ID, c, horizon, rb);
        os[0].proof = _rounds(btc.pushRound(1e8, s), btc.pushRound(2e8, s + horizon));
        ProofOfCallV2.CallRef[] memory refs = new ProofOfCallV2.CallRef[](1);
        refs[0] = ProofOfCallV2.CallRef(alice, ID);

        when = bound(when, s, uint256(rb) + 10 days);
        vm.warp(when);
        if (when < s + horizon) {
            if (batch) {
                assertEq(uint8(poc.revealBatch(os)[0]), uint8(ProofOfCallV2.RevealStatus.HorizonNotReached));
                assertFalse(poc.expireBatch(refs)[0]);
            } else {
                vm.expectRevert(bytes("POC: horizon not reached"));
                poc.reveal(os[0]);
                vm.expectRevert(bytes("POC: reveal window open"));
                poc.expire(alice, ID);
            }
            _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
        } else if (when <= rb) {
            if (batch) {
                assertFalse(poc.expireBatch(refs)[0]);
                assertEq(uint8(poc.revealBatch(os)[0]), uint8(ProofOfCallV2.RevealStatus.Revealed));
            } else {
                vm.expectRevert(bytes("POC: reveal window open"));
                poc.expire(alice, ID);
                poc.reveal(os[0]);
            }
            _eq(poc.getCall(alice, ID).outcome, Outcome.Hit);
        } else {
            if (batch) {
                assertEq(uint8(poc.revealBatch(os)[0]), uint8(ProofOfCallV2.RevealStatus.WindowClosed));
                assertTrue(poc.expireBatch(refs)[0]);
            } else {
                vm.expectRevert(bytes("POC: reveal window closed"));
                poc.reveal(os[0]);
                poc.expire(alice, ID);
            }
            _eq(poc.getCall(alice, ID).outcome, Outcome.Expired);
            assertEq(poc.scorecard(alice).misses, 1);
            assertEq(poc.scorecard(alice).expiries, 1);
        }
    }

    // ------------------------------------------------------------------ allowlist snapshot

    /// A call opens exactly when resolver and source were both listed at its seal time: added at or
    /// before the seal, and not retired at or before it. What happens after the seal never matters.
    function testFuzz_allowlist_snapshotAtSealTime(
        uint256 resolverAdded,
        uint256 sourceAdded,
        uint256 resolverRetired,
        uint256 sourceRetired,
        uint256 sealAt
    ) public {
        uint256 t0 = block.timestamp;
        resolverAdded = bound(resolverAdded, t0, t0 + 10 days);
        sourceAdded = bound(sourceAdded, resolverAdded, t0 + 10 days); // a source needs a listed resolver
        resolverRetired = bound(resolverRetired, sourceAdded, t0 + 30 days); // may be long after the seal
        sourceRetired = bound(sourceRetired, sourceAdded, t0 + 30 days);
        sealAt = bound(sealAt, t0, t0 + 20 days);

        AggregatorV3Resolver resolver = new AggregatorV3Resolver();
        MockAggregatorV3 feed = new MockAggregatorV3("FUZZ / USD");
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(resolver), address(feed), 0, UP, "");

        // Replay the five events in time order.
        uint256[5] memory times = [resolverAdded, sourceAdded, resolverRetired, sourceRetired, sealAt];
        bool[5] memory done;
        for (uint256 step = 0; step < 5; ++step) {
            uint256 next = type(uint256).max;
            uint256 idx;
            for (uint256 i = 0; i < 5; ++i) {
                // On a tie the admin event goes first (index order), the seal last.
                if (!done[i] && times[i] < next) (next, idx) = (times[i], i);
            }
            done[idx] = true;
            vm.warp(next);
            if (idx == 4) {
                bytes32 c = _commit(o);
                vm.prank(alice);
                poc.seal(ID, c, H, _revealBy(next, H));
                o.proof = _rounds(feed.pushRound(1e8, next), feed.pushRound(2e8, next + H));
            } else {
                vm.startPrank(owner);
                if (idx == 0) poc.addResolvers(_one(address(resolver)));
                else if (idx == 1) poc.addSources(address(resolver), _one(address(feed)));
                else if (idx == 2) poc.retireResolver(address(resolver));
                else poc.retireSource(address(resolver), address(feed));
                vm.stopPrank();
            }
        }

        vm.warp(sealAt + H); // back inside the reveal window, whatever came later
        bool resolverOk = resolverAdded <= sealAt && resolverRetired > sealAt;
        bool sourceOk = sourceAdded <= sealAt && sourceRetired > sealAt;
        assertEq(poc.isResolverAllowedAt(address(resolver), sealAt), resolverOk);
        assertEq(poc.isSourceAllowedAt(address(resolver), address(feed), sealAt), sourceOk);
        if (!resolverOk) {
            vm.expectRevert(bytes("POC: resolver not allowed"));
            poc.reveal(o);
        } else if (!sourceOk) {
            vm.expectRevert(bytes("POC: source not allowed"));
            poc.reveal(o);
        } else {
            _eq(poc.reveal(o), Outcome.Hit);
        }
    }

    // ------------------------------------------------------------------ resolver answers

    /// Whatever four words a resolver returns: the call is settled only if they are a valid resolution,
    /// and then exactly as returned. Otherwise nothing changes.
    function testFuzz_reveal_onlyValidResolutionsAreStored(
        uint256 rawOutcome,
        uint256 rawReason,
        int256 entryValue,
        int256 exitValue,
        bool small
    ) public {
        if (small) {
            rawOutcome = bound(rawOutcome, 0, 6);
            rawReason = bound(rawReason, 0, 2);
            // Mostly inside the int128 range the core stores, sometimes just outside it.
            entryValue = bound(entryValue, int256(type(int128).min) - 2, int256(type(int128).max) + 2);
            exitValue = bound(exitValue, int256(type(int128).min) - 2, int256(type(int128).max) + 2);
        }
        ScriptedResolver scripted = new ScriptedResolver();
        vm.startPrank(owner);
        poc.addResolvers(_one(address(scripted)));
        poc.addSources(address(scripted), _one(address(bin)));
        vm.stopPrank();
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(scripted), address(bin), 0, 0, "");
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        scripted.set(rawOutcome, rawReason, entryValue, exitValue);

        bool valid = rawOutcome >= 1 && rawOutcome <= 4 && rawReason <= 255 && ((rawOutcome == 4) == (rawReason != 0))
            && entryValue >= type(int128).min && entryValue <= type(int128).max && exitValue >= type(int128).min
            && exitValue <= type(int128).max;
        if (!valid) {
            vm.expectRevert(bytes("POC: bad resolution"));
            poc.reveal(o);
            _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
            assertEq(_settled(poc.scorecard(alice)), 0);
            return;
        }
        poc.reveal(o);
        ProofOfCallV2.Call memory c = poc.getCall(alice, ID);
        assertEq(uint8(c.outcome), rawOutcome);
        assertEq(c.voidReason, rawReason);
        assertEq(c.entryValue, entryValue);
        assertEq(c.exitValue, exitValue);
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(_settled(card), 1);
        assertEq(card.hits, rawOutcome == 1 ? 1 : 0);
        assertEq(card.misses, rawOutcome == 2 ? 1 : 0);
        assertEq(card.flats, rawOutcome == 3 ? 1 : 0);
        assertEq(card.voids, rawOutcome == 4 ? 1 : 0);
        assertEq(card.expiries, 0);
    }

    // ------------------------------------------------------------------ batch equivalence

    /// A reveal batch built from any mix of valid, corrupted and repeated openings leaves exactly the state
    /// that sending the same openings one by one (ignoring reverts) leaves, and reports which ones settled.
    function testFuzz_revealBatch_equalsSingleReveals(uint8 n, uint8 m, uint256 seed) public {
        n = uint8(bound(n, 1, 12)); // calls sealed
        m = uint8(bound(m, 1, 32)); // openings in the batch

        ProofOfCallV2.Opening[] memory sealed_ = new ProofOfCallV2.Opening[](n);
        ProofOfCallV2.SealItem[] memory items = new ProofOfCallV2.SealItem[](n);
        uint256 s = block.timestamp;
        for (uint256 i = 0; i < n; ++i) {
            sealed_[i] = _priceOpening(alice, bytes32(i), address(btc), i % 2 == 0 ? UP : DOWN, 0, 0);
            items[i] = ProofOfCallV2.SealItem(bytes32(i), _commit(sealed_[i]), H, _revealBy(s, H));
        }
        vm.prank(alice);
        poc.sealBatch(items);
        uint80 e = btc.pushRound(60_000e8, s + 10 minutes);
        uint80 x = btc.pushRound(int256(bound(seed, 59_000e8, 61_000e8)), s + H + 5 minutes);
        vm.warp(s + H + 10 minutes);

        ProofOfCallV2.Opening[] memory batch = new ProofOfCallV2.Opening[](m);
        for (uint256 j = 0; j < m; ++j) {
            uint256 r = uint256(keccak256(abi.encode(seed, j)));
            batch[j] = _copy(sealed_[r % n]);
            batch[j].proof = _rounds(e, x);
            uint256 corrupt = (r >> 16) % 10;
            if (corrupt == 0) batch[j].salt = bytes32(r);
            else if (corrupt == 1) batch[j].prediction = uint8(r >> 24);
            else if (corrupt == 2) batch[j].proof = _rounds(uint80((r >> 32) % 6), uint80((r >> 40) % 6));
            else if (corrupt == 3) batch[j].publisher = bob;
            else if (corrupt == 4) batch[j].source = address(eth);
        }

        uint256 snap = vm.snapshotState();
        bool[] memory settled = new bool[](m);
        for (uint256 j = 0; j < m; ++j) {
            try poc.reveal(batch[j]) {
                settled[j] = true;
            } catch {}
        }
        bytes32 expected = _digest(alice, n);
        vm.revertToState(snap);

        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(batch);
        assertEq(_digest(alice, n), expected, "batch and single reveals disagree");
        for (uint256 j = 0; j < m; ++j) {
            assertEq(st[j] == ProofOfCallV2.RevealStatus.Revealed, settled[j], "status");
        }
        assertEq(_settled(poc.scorecard(bob)), 0);
    }
}
