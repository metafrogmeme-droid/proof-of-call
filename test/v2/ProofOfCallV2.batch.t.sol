// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {Outcome} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {ScriptedResolver, Relay} from "./utils/V2Mocks.sol";

abstract contract BatchBase is BaseV2Test {
    /// `n` openings of `publisher` on BTC, ids 0..n-1 offset by `salt`, directions alternating UP / DOWN.
    function _openings(address publisher, uint256 n, uint256 idBase)
        internal
        view
        returns (ProofOfCallV2.Opening[] memory os)
    {
        os = new ProofOfCallV2.Opening[](n);
        for (uint256 i = 0; i < n; ++i) {
            os[i] = _priceOpening(publisher, bytes32(idBase + i), address(btc), i % 2 == 0 ? UP : DOWN, 0, 0);
        }
    }

    function _items(ProofOfCallV2.Opening[] memory os, uint64 horizon)
        internal
        view
        returns (ProofOfCallV2.SealItem[] memory items)
    {
        items = new ProofOfCallV2.SealItem[](os.length);
        uint64 rb = _revealBy(vm.getBlockTimestamp(), horizon);
        for (uint256 i = 0; i < os.length; ++i) {
            items[i] = ProofOfCallV2.SealItem(os[i].callId, _commit(os[i]), horizon, rb);
        }
    }

    /// Seal `n` BTC calls of `publisher` in one batch, push an entry and an exit round (price up), move past
    /// the horizon and return the openings with their proofs filled in. Even ids are UP (HIT), odd DOWN (MISS).
    function _sealedBatch(address publisher, uint256 n, uint256 idBase)
        internal
        returns (ProofOfCallV2.Opening[] memory os)
    {
        os = _openings(publisher, n, idBase);
        ProofOfCallV2.SealItem[] memory items = _items(os, H);
        uint256 s = vm.getBlockTimestamp();
        vm.prank(publisher);
        poc.sealBatch(items);
        uint80 e = btc.pushRound(60_000e8, s + 10 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H + 5 minutes);
        for (uint256 i = 0; i < n; ++i) {
            os[i].proof = _rounds(e, x);
        }
        vm.warp(s + H + 10 minutes);
    }

    function _snapshotOf(address publisher, bytes32 id) internal view returns (bytes32) {
        return keccak256(abi.encode(poc.getCall(publisher, id), poc.scorecard(publisher)));
    }
}

contract ProofOfCallV2SealBatchTest is BatchBase {
    function test_sealBatch_storesEveryCall() public {
        ProofOfCallV2.Opening[] memory os = _openings(alice, 5, 100);
        ProofOfCallV2.SealItem[] memory items = _items(os, H);
        items[3].horizon = 2 days; // items may differ in horizon and deadline
        items[3].revealBy = _revealBy(block.timestamp, 2 days) + 7 days;
        uint256 s = block.timestamp;
        vm.prank(alice);
        poc.sealBatch(items);

        for (uint256 i = 0; i < 5; ++i) {
            ProofOfCallV2.Call memory c = poc.getCall(alice, items[i].callId);
            assertEq(c.commitment, items[i].commitment);
            assertEq(c.sealedAt, s); // anti-backdating: every item gets the block time
            assertEq(c.horizon, items[i].horizon);
            assertEq(c.revealBy, items[i].revealBy);
            assertEq(c.maxGap, GAP);
            assertEq(c.flatBandBps, BAND);
            _eq(c.outcome, Outcome.Open);
        }
        assertEq(poc.scorecard(alice).sealedCalls, 5);
    }

    /// One `Sealed` event per call, identical to what `seal` emits, in item order.
    function test_sealBatch_emitsTheSameSealedEventPerCall() public {
        ProofOfCallV2.Opening[] memory os = _openings(alice, 4, 0);
        ProofOfCallV2.SealItem[] memory items = _items(os, H);
        uint256 s = block.timestamp;

        // Reference: the same four calls sealed one by one.
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.startPrank(alice);
        for (uint256 i = 0; i < 4; ++i) {
            poc.seal(items[i].callId, items[i].commitment, items[i].horizon, items[i].revealBy);
        }
        vm.stopPrank();
        Vm.Log[] memory single = vm.getRecordedLogs();
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        poc.sealBatch(items);
        Vm.Log[] memory batch = vm.getRecordedLogs();

        assertEq(batch.length, 4);
        assertEq(single.length, 4);
        for (uint256 i = 0; i < 4; ++i) {
            assertEq(batch[i].emitter, address(poc));
            assertEq(batch[i].topics.length, 3);
            assertEq(batch[i].topics[0], ProofOfCallV2.Sealed.selector);
            assertEq(batch[i].topics[1], bytes32(uint256(uint160(alice))));
            assertEq(batch[i].topics[2], items[i].callId);
            assertEq(batch[i].data, abi.encode(items[i].commitment, uint64(s), H, items[i].revealBy, GAP, BAND));
            assertEq(
                keccak256(abi.encode(batch[i].topics, batch[i].data)),
                keccak256(abi.encode(single[i].topics, single[i].data))
            );
        }
    }

    function test_sealBatch_singleItem() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 1, 0), H);
        vm.prank(alice);
        poc.sealBatch(items);
        assertEq(poc.scorecard(alice).sealedCalls, 1);
    }

    function test_sealBatch_maxSize() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 64, 0), H);
        vm.prank(alice);
        poc.sealBatch(items);
        assertEq(poc.scorecard(alice).sealedCalls, 64);
        assertEq(poc.getCall(alice, bytes32(uint256(63))).sealedAt, block.timestamp);
    }

    function test_sealBatch_revert_tooLarge() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 65, 0), H);
        vm.expectRevert(bytes("POC: batch too large"));
        vm.prank(alice);
        poc.sealBatch(items);
    }

    function test_sealBatch_revert_empty() public {
        vm.expectRevert(bytes("POC: empty batch"));
        vm.prank(alice);
        poc.sealBatch(new ProofOfCallV2.SealItem[](0));
    }

    /// Atomic: one bad item anywhere reverts the whole batch with that item's reason; nothing is stored.
    function test_sealBatch_atomic_oneBadItemRevertsAll() public {
        uint256 s = block.timestamp;
        for (uint256 bad = 0; bad < 6; ++bad) {
            for (uint256 kind = 0; kind < 4; ++kind) {
                ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 6, 0), H);
                bytes memory reason;
                if (kind == 0) {
                    items[bad].commitment = bytes32(0);
                    reason = "POC: zero commitment";
                } else if (kind == 1) {
                    items[bad].horizon = 5 minutes - 1;
                    reason = "POC: horizon out of range";
                } else if (kind == 2) {
                    items[bad].revealBy = uint64(s + H + GAP + 1 hours - 1);
                    reason = "POC: reveal window too short";
                } else {
                    items[bad].revealBy = uint64(s + H + GAP + 30 days + 1);
                    reason = "POC: reveal window too long";
                }
                vm.expectRevert(reason);
                vm.prank(alice);
                poc.sealBatch(items);
            }
        }
        assertEq(poc.scorecard(alice).sealedCalls, 0);
        for (uint256 i = 0; i < 6; ++i) {
            assertEq(poc.getCall(alice, bytes32(i)).sealedAt, 0);
        }
    }

    function test_sealBatch_revert_duplicateIdInBatch() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 4, 0), H);
        items[3].callId = items[1].callId;
        vm.expectRevert(bytes("POC: call exists"));
        vm.prank(alice);
        poc.sealBatch(items);
        assertEq(poc.scorecard(alice).sealedCalls, 0);
        assertEq(poc.getCall(alice, items[0].callId).sealedAt, 0);
    }

    function test_sealBatch_revert_idAlreadySealed() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 4, 0), H);
        vm.startPrank(alice);
        poc.seal(items[2].callId, keccak256("earlier"), H, items[2].revealBy);
        vm.expectRevert(bytes("POC: call exists"));
        poc.sealBatch(items);
        vm.stopPrank();
        assertEq(poc.scorecard(alice).sealedCalls, 1);
        assertEq(poc.getCall(alice, items[2].callId).commitment, keccak256("earlier")); // not overwritten
    }

    /// Another publisher using the same ids cannot make a batch revert: namespaces are separate.
    function test_sealBatch_cannotBeBlockedByAnotherPublisher() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 4, 0), H);
        vm.prank(bob); // bob front-runs with alice's ids and commitments
        poc.sealBatch(items);
        vm.prank(alice);
        poc.sealBatch(items);
        assertEq(poc.scorecard(alice).sealedCalls, 4);
        assertEq(poc.scorecard(bob).sealedCalls, 4);
    }

    /// The publisher is msg.sender, nothing else: a batch never writes to another namespace.
    function test_sealBatch_onlyWritesTheCallersNamespace() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 3, 0), H);
        vm.prank(bob);
        poc.sealBatch(items);
        assertEq(poc.scorecard(alice).sealedCalls, 0);
        assertEq(poc.getCall(alice, items[0].callId).sealedAt, 0);
        assertEq(poc.scorecard(bob).sealedCalls, 3);
    }

    /// Why batching is built in. Through a Multicall-style relay the publisher would be the relay: the
    /// calls land in the relay's namespace, which anyone can write to, and the publisher's own openings
    /// (bound to her address) can never be revealed there. `sealBatch` keeps msg.sender = publisher.
    function test_sealBatch_relayedSealsDoNotReachThePublishersNamespace() public {
        Relay relay = new Relay();
        ProofOfCallV2.Opening[] memory os = _openings(alice, 2, 0);
        ProofOfCallV2.SealItem[] memory items = _items(os, H);
        uint256 s = block.timestamp;
        vm.prank(alice);
        relay.forward(address(poc), abi.encodeCall(poc.sealBatch, (items)));

        assertEq(poc.scorecard(alice).sealedCalls, 0);
        assertEq(poc.scorecard(address(relay)).sealedCalls, 2);

        btc.pushRound(60_000e8, s + 10 minutes);
        btc.pushRound(61_000e8, s + H + 5 minutes);
        vm.warp(s + H + 10 minutes);
        os[0].proof = _rounds(3, 4);
        vm.expectRevert(bytes("POC: unknown call")); // not in alice's namespace
        poc.reveal(os[0]);
        os[0].publisher = address(relay);
        vm.expectRevert(bytes("POC: wrong opening")); // and her commitment does not open in the relay's
        poc.reveal(os[0]);
    }

    function test_sealBatch_usesTheDefaultsOfItsBlock() public {
        vm.prank(owner);
        poc.setDefaults(2 hours, 33);
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 2, 0), H);
        items[0].revealBy += 1 hours; // the window has to cover the 2 hour gap
        items[1].revealBy += 1 hours;
        vm.prank(alice);
        poc.sealBatch(items);
        vm.prank(owner);
        poc.setDefaults(GAP, BAND);
        assertEq(poc.getCall(alice, items[1].callId).maxGap, 2 hours);
        assertEq(poc.getCall(alice, items[1].callId).flatBandBps, 33);
    }

    function test_sealBatch_revert_withValue() public {
        ProofOfCallV2.SealItem[] memory items = _items(_openings(alice, 2, 0), H);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(poc).call{value: 1}(abi.encodeCall(poc.sealBatch, (items)));
        assertFalse(ok);
        assertEq(address(poc).balance, 0);
    }

    /// More than 50 seals in one hour from one publisher key, in two transactions.
    function test_sealBatch_moreThanFiftySealsPerHour() public {
        ProofOfCallV2.SealItem[] memory first = _items(_openings(alice, 64, 0), H);
        vm.prank(alice);
        poc.sealBatch(first);
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        ProofOfCallV2.SealItem[] memory second = _items(_openings(alice, 64, 1000), H);
        vm.prank(alice);
        poc.sealBatch(second);
        assertEq(poc.scorecard(alice).sealedCalls, 128);
    }
}

contract ProofOfCallV2RevealBatchTest is BatchBase {
    function _s(ProofOfCallV2.RevealStatus a, ProofOfCallV2.RevealStatus b) internal pure {
        assertEq(uint8(a), uint8(b), "status");
    }

    function test_revealBatch_scoresEveryCall() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 6, 0);
        vm.recordLogs();
        vm.prank(bob); // anyone holding the openings
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(st.length, 6);
        assertEq(logs.length, 6);
        for (uint256 i = 0; i < 6; ++i) {
            _s(st[i], ProofOfCallV2.RevealStatus.Revealed);
            ProofOfCallV2.Call memory c = poc.getCall(alice, os[i].callId);
            _eq(c.outcome, i % 2 == 0 ? Outcome.Hit : Outcome.Miss);
            assertEq(c.entryValue, 60_000e8);
            assertEq(c.exitValue, 61_000e8);
            assertEq(c.resolver, address(priceResolver));
            assertEq(c.source, address(btc));
            assertEq(c.prediction, i % 2 == 0 ? UP : DOWN);
            assertEq(logs[i].topics[0], ProofOfCallV2.Revealed.selector);
            assertEq(logs[i].topics[2], os[i].callId);
        }
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.hits, 3);
        assertEq(card.misses, 3);
        assertEq(_settled(poc.scorecard(bob)), 0);
    }

    /// The batch gives exactly the state that single reveals give.
    function test_revealBatch_sameResultAsSingleReveals() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 5, 0);
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 5; ++i) {
            poc.reveal(os[i]);
        }
        bytes32[] memory expected = new bytes32[](5);
        for (uint256 i = 0; i < 5; ++i) {
            expected[i] = _snapshotOf(alice, os[i].callId);
        }
        vm.revertToState(snap);
        poc.revealBatch(os);
        for (uint256 i = 0; i < 5; ++i) {
            assertEq(_snapshotOf(alice, os[i].callId), expected[i]);
        }
    }

    function test_revealBatch_severalPublishersAndResolvers() public {
        // alice: two BTC calls; bob: a governor call and a binary call, all sealed in the same block.
        uint256 s = vm.getBlockTimestamp();
        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](4);
        os[0] = _priceOpening(alice, bytes32(uint256(1)), address(btc), UP, 0, 0);
        os[1] = _priceOpening(alice, bytes32(uint256(2)), address(eth), DOWN, 0, 0);
        os[2] = _opening(bob, bytes32(uint256(1)), address(govResolver), address(gov), bytes32(uint256(77)), 1, "");
        os[3] = _opening(bob, bytes32(uint256(2)), address(binResolver), address(bin), keccak256("q"), NO, "");
        for (uint256 i = 0; i < 4; ++i) {
            _sealOpening(os[i], H);
        }
        gov.propose(77, s + 2 hours, 4); // succeeds
        os[0].proof = _rounds(btc.pushRound(60_000e8, s + 1), btc.pushRound(61_000e8, s + H));
        os[1].proof = _rounds(eth.pushRound(3000e8, s + 1), eth.pushRound(3100e8, s + H));
        vm.warp(s + 1 hours);
        bin.resolve(keccak256("q"), 3); // invalid
        vm.warp(s + H);

        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        for (uint256 i = 0; i < 4; ++i) {
            _s(st[i], ProofOfCallV2.RevealStatus.Revealed);
        }
        _eq(poc.getCall(alice, bytes32(uint256(1))).outcome, Outcome.Hit);
        _eq(poc.getCall(alice, bytes32(uint256(2))).outcome, Outcome.Miss);
        _eq(poc.getCall(bob, bytes32(uint256(1))).outcome, Outcome.Hit);
        _eq(poc.getCall(bob, bytes32(uint256(2))).outcome, Outcome.Void);
        assertEq(poc.scorecard(alice).hits, 1);
        assertEq(poc.scorecard(alice).misses, 1);
        assertEq(poc.scorecard(bob).hits, 1);
        assertEq(poc.scorecard(bob).voids, 1);
    }

    /// Every way an item can fail is reported as a status and changes nothing; the rest still settles.
    function test_revealBatch_skipsItemsThatCannotBeScored() public {
        ScriptedResolver scripted = new ScriptedResolver();
        AggregatorV3Resolver unlisted = new AggregatorV3Resolver();
        vm.startPrank(owner);
        poc.addResolvers(_one(address(scripted)));
        poc.addSources(address(scripted), _one(address(bin)));
        vm.stopPrank();
        scripted.set(0, 0, 0, 0); // answers "Open": outside its contract

        // Extra calls sealed in the same block as the batch, each broken in its own way.
        uint256 s = vm.getBlockTimestamp();
        ProofOfCallV2.Opening memory unlistedResolver =
            _opening(alice, keccak256("a"), address(unlisted), address(btc), 0, UP, _rounds(3, 4));
        ProofOfCallV2.Opening memory unlistedSource =
            _opening(alice, keccak256("b"), address(priceResolver), address(gov), 0, UP, _rounds(3, 4));
        ProofOfCallV2.Opening memory badAnswer =
            _opening(alice, keccak256("c"), address(scripted), address(bin), 0, UP, "");
        _sealOpening(unlistedResolver, H);
        _sealOpening(unlistedSource, H);
        _sealOpening(badAnswer, H);
        ProofOfCallV2.Opening[] memory good = _sealedBatch(alice, 6, 0);
        assertEq(s + H + 10 minutes, vm.getBlockTimestamp());
        poc.reveal(good[1]);

        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](11);
        os[0] = good[0];
        os[1] = good[1]; // already revealed above
        os[2] = _priceOpening(alice, keccak256("never sealed"), address(btc), UP, 3, 4);
        os[3] = _priceOpening(alice, good[3].callId, address(btc), UP, 3, 4); // sealed DOWN
        os[4] = _priceOpening(alice, good[4].callId, address(btc), UP, 3, 4);
        os[4].proof = new bytes(513);
        os[5] = unlistedResolver;
        os[6] = unlistedSource;
        os[7] = _priceOpening(alice, good[5].callId, address(btc), DOWN, 2, 4); // entry round before the seal
        os[8] = badAnswer;
        os[9] = good[2];
        os[10] = good[0]; // a duplicate of item 0

        bytes32[] memory before = new bytes32[](11);
        for (uint256 i = 0; i < 11; ++i) {
            before[i] = keccak256(abi.encode(poc.getCall(os[i].publisher, os[i].callId)));
        }
        vm.recordLogs();
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);

        _s(st[0], ProofOfCallV2.RevealStatus.Revealed);
        _s(st[1], ProofOfCallV2.RevealStatus.AlreadySettled);
        _s(st[2], ProofOfCallV2.RevealStatus.UnknownCall);
        _s(st[3], ProofOfCallV2.RevealStatus.WrongOpening);
        _s(st[4], ProofOfCallV2.RevealStatus.ProofTooLong);
        _s(st[5], ProofOfCallV2.RevealStatus.ResolverNotAllowed);
        _s(st[6], ProofOfCallV2.RevealStatus.SourceNotAllowed);
        _s(st[7], ProofOfCallV2.RevealStatus.ResolverReverted);
        _s(st[8], ProofOfCallV2.RevealStatus.BadResolution);
        _s(st[9], ProofOfCallV2.RevealStatus.Revealed);
        _s(st[10], ProofOfCallV2.RevealStatus.AlreadySettled);

        assertEq(vm.getRecordedLogs().length, 2, "only the two revealed items emit");
        for (uint256 i = 1; i <= 8; ++i) {
            assertEq(
                keccak256(abi.encode(poc.getCall(os[i].publisher, os[i].callId))), before[i], "skipped item changed"
            );
        }
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.sealedCalls, 9);
        assertEq(card.hits, 2); // good[0], good[2]
        assertEq(card.misses, 1); // good[1], revealed before the batch
        assertEq(_settled(card), 3);

        // The skipped calls are still open and can be revealed properly afterwards.
        _eq(poc.reveal(good[3]), Outcome.Miss);
        _eq(poc.reveal(good[5]), Outcome.Miss);
    }

    function test_revealBatch_timingStatuses() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 2, 0);
        uint256 revealBy = poc.getCall(alice, os[0].callId).revealBy;
        uint256 sealedAt = poc.getCall(alice, os[0].callId).sealedAt;

        vm.warp(sealedAt + H - 1);
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        _s(st[0], ProofOfCallV2.RevealStatus.HorizonNotReached);
        _s(st[1], ProofOfCallV2.RevealStatus.HorizonNotReached);

        vm.warp(revealBy + 1);
        st = poc.revealBatch(os);
        _s(st[0], ProofOfCallV2.RevealStatus.WindowClosed);
        _s(st[1], ProofOfCallV2.RevealStatus.WindowClosed);
        assertEq(_settled(poc.scorecard(alice)), 0);

        vm.warp(revealBy);
        st = poc.revealBatch(os);
        _s(st[0], ProofOfCallV2.RevealStatus.Revealed);
        _s(st[1], ProofOfCallV2.RevealStatus.Revealed);
    }

    /// Someone who sees the pending batch reveals one of its items first: the batch still goes through.
    function test_revealBatch_survivesAFrontRunReveal() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 8, 0);
        vm.prank(bob);
        poc.reveal(os[5]);
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        for (uint256 i = 0; i < 8; ++i) {
            _s(st[i], i == 5 ? ProofOfCallV2.RevealStatus.AlreadySettled : ProofOfCallV2.RevealStatus.Revealed);
        }
        assertEq(_settled(poc.scorecard(alice)), 8);
    }

    function test_revealBatch_duplicateItemsCountOnce() public {
        ProofOfCallV2.Opening[] memory one = _sealedBatch(alice, 1, 0);
        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](3);
        (os[0], os[1], os[2]) = (one[0], one[0], one[0]);
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        _s(st[0], ProofOfCallV2.RevealStatus.Revealed);
        _s(st[1], ProofOfCallV2.RevealStatus.AlreadySettled);
        _s(st[2], ProofOfCallV2.RevealStatus.AlreadySettled);
        assertEq(poc.scorecard(alice).hits, 1);
        assertEq(_settled(poc.scorecard(alice)), 1);
    }

    /// A batch in which nothing can be scored succeeds and changes nothing.
    function test_revealBatch_allSkipped() public {
        ProofOfCallV2.Opening[] memory os = _openings(alice, 3, 0);
        vm.recordLogs();
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        assertEq(vm.getRecordedLogs().length, 0);
        for (uint256 i = 0; i < 3; ++i) {
            _s(st[i], ProofOfCallV2.RevealStatus.UnknownCall);
        }
    }

    function test_revealBatch_maxSize() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 32, 0);
        ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
        assertEq(st.length, 32);
        assertEq(_settled(poc.scorecard(alice)), 32);
    }

    function test_revealBatch_revert_tooLarge() public {
        ProofOfCallV2.Opening[] memory os = _openings(alice, 33, 0);
        vm.expectRevert(bytes("POC: batch too large"));
        poc.revealBatch(os);
    }

    function test_revealBatch_revert_empty() public {
        vm.expectRevert(bytes("POC: empty batch"));
        poc.revealBatch(new ProofOfCallV2.Opening[](0));
    }

    /// A resolver that reverts with or without data, or answers garbage, never reverts the batch.
    function test_revealBatch_misbehavingResolverCannotRevertTheBatch() public {
        ScriptedResolver scripted = new ScriptedResolver();
        vm.startPrank(owner);
        poc.addResolvers(_one(address(scripted)));
        poc.addSources(address(scripted), _one(address(bin)));
        vm.stopPrank();
        ProofOfCallV2.Opening memory weird = _opening(alice, keccak256("w"), address(scripted), address(bin), 0, 1, "");
        _sealOpening(weird, H);
        ProofOfCallV2.Opening[] memory good = _sealedBatch(alice, 2, 0);

        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](3);
        (os[0], os[1], os[2]) = (good[0], weird, good[1]);
        uint8[6] memory modes = [1, 2, 3, 4, 5, 7];
        for (uint256 i = 0; i < modes.length; ++i) {
            uint256 snap = vm.snapshotState();
            scripted.setMode(modes[i]);
            ProofOfCallV2.RevealStatus[] memory st = poc.revealBatch(os);
            _s(st[0], ProofOfCallV2.RevealStatus.Revealed);
            _s(
                st[1],
                modes[i] == 1 || modes[i] == 2 || modes[i] == 7
                    ? ProofOfCallV2.RevealStatus.ResolverReverted
                    : ProofOfCallV2.RevealStatus.BadResolution
            );
            _s(st[2], ProofOfCallV2.RevealStatus.Revealed);
            _eq(poc.getCall(alice, keccak256("w")).outcome, Outcome.Open);
            vm.revertToState(snap);
        }
    }

    /// An item that is not final yet (binary question unresolved, inside maxGap) is skipped and can be
    /// revealed later; skipping never turns into a VOID or a MISS.
    function test_revealBatch_notFinalYetIsSkippedNotVoided() public {
        bytes32 q = keccak256("q");
        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](1);
        os[0] = _opening(alice, ID, address(binResolver), address(bin), q, YES, "");
        uint256 s = _sealOpening(os[0], H);
        vm.warp(s + H);
        _s(poc.revealBatch(os)[0], ProofOfCallV2.RevealStatus.ResolverReverted);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Open);
        bin.resolve(q, 1);
        _s(poc.revealBatch(os)[0], ProofOfCallV2.RevealStatus.Revealed);
        _eq(poc.getCall(alice, ID).outcome, Outcome.Hit);
    }
}

contract ProofOfCallV2ExpireBatchTest is BatchBase {
    function _refs(ProofOfCallV2.Opening[] memory os) internal pure returns (ProofOfCallV2.CallRef[] memory refs) {
        refs = new ProofOfCallV2.CallRef[](os.length);
        for (uint256 i = 0; i < os.length; ++i) {
            refs[i] = ProofOfCallV2.CallRef(os[i].publisher, os[i].callId);
        }
    }

    function test_expireBatch_expiresAndCountsMisses() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 5, 0);
        vm.warp(uint256(poc.getCall(alice, os[0].callId).revealBy) + 1);
        vm.recordLogs();
        vm.prank(bob);
        bool[] memory done = poc.expireBatch(_refs(os));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length, 5);
        for (uint256 i = 0; i < 5; ++i) {
            assertTrue(done[i]);
            _eq(poc.getCall(alice, os[i].callId).outcome, Outcome.Expired);
            assertEq(logs[i].topics[0], ProofOfCallV2.Expired.selector);
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(alice))));
            assertEq(logs[i].topics[2], os[i].callId);
            assertEq(logs[i].topics[3], bytes32(uint256(uint160(bob))));
        }
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.misses, 5);
        assertEq(card.expiries, 5);
        assertEq(_settled(poc.scorecard(bob)), 0);
    }

    function test_expireBatch_skipsWhatCannotBeExpired() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 3, 0);
        poc.reveal(os[1]);
        vm.warp(uint256(poc.getCall(alice, os[0].callId).revealBy) + 1);
        // bob seals now: his reveal window is still open
        ProofOfCallV2.Opening memory open_ = _priceOpening(bob, ID, address(btc), UP, 0, 0);
        _sealOpening(open_, H);

        ProofOfCallV2.CallRef[] memory refs = new ProofOfCallV2.CallRef[](6);
        refs[0] = ProofOfCallV2.CallRef(alice, os[0].callId);
        refs[1] = ProofOfCallV2.CallRef(alice, os[1].callId); // revealed
        refs[2] = ProofOfCallV2.CallRef(alice, keccak256("unknown"));
        refs[3] = ProofOfCallV2.CallRef(bob, ID); // window open
        refs[4] = ProofOfCallV2.CallRef(alice, os[2].callId);
        refs[5] = ProofOfCallV2.CallRef(alice, os[0].callId); // duplicate

        vm.recordLogs();
        bool[] memory done = poc.expireBatch(refs);
        assertEq(vm.getRecordedLogs().length, 2);
        assertTrue(done[0]);
        assertFalse(done[1]);
        assertFalse(done[2]);
        assertFalse(done[3]);
        assertTrue(done[4]);
        assertFalse(done[5]);

        _eq(poc.getCall(alice, os[1].callId).outcome, Outcome.Miss); // the revealed result stands
        _eq(poc.getCall(bob, ID).outcome, Outcome.Open);
        ProofOfCallV2.Scorecard memory card = poc.scorecard(alice);
        assertEq(card.expiries, 2);
        assertEq(card.misses, 3);
        assertEq(poc.scorecard(bob).misses, 0);
    }

    function test_expireBatch_atTheDeadlineNothingExpires() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 2, 0);
        vm.warp(poc.getCall(alice, os[0].callId).revealBy);
        bool[] memory done = poc.expireBatch(_refs(os));
        assertFalse(done[0]);
        assertFalse(done[1]);
        assertEq(poc.scorecard(alice).expiries, 0);
    }

    function test_expireBatch_bounds() public {
        vm.expectRevert(bytes("POC: empty batch"));
        poc.expireBatch(new ProofOfCallV2.CallRef[](0));
        vm.expectRevert(bytes("POC: batch too large"));
        poc.expireBatch(new ProofOfCallV2.CallRef[](65));
        bool[] memory done = poc.expireBatch(new ProofOfCallV2.CallRef[](64));
        assertEq(done.length, 64);
    }

    function test_expireBatch_maxSize() public {
        ProofOfCallV2.Opening[] memory os = _sealedBatch(alice, 64, 0);
        vm.warp(uint256(poc.getCall(alice, os[0].callId).revealBy) + 1);
        poc.expireBatch(_refs(os));
        assertEq(poc.scorecard(alice).expiries, 64);
        assertEq(poc.scorecard(alice).misses, 64);
    }
}
