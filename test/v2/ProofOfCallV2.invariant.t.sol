// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {Outcome} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {BinaryOutcomeResolver} from "../../src/v2/resolvers/BinaryOutcomeResolver.sol";
import {MockAggregatorV3} from "../../src/mocks/MockAggregatorV3.sol";
import {MockBinarySource} from "./utils/V2Mocks.sol";

/// @dev Drives random single and batched seals, feed updates, question resolutions, reveals, expiries and
///      owner actions (new defaults, feed rotation, retirements) across three publishers and two resolvers.
contract HandlerV2 is Test {
    ProofOfCallV2 public immutable poc;
    AggregatorV3Resolver public immutable priceResolver;
    BinaryOutcomeResolver public immutable binResolver;
    MockBinarySource public immutable bin;
    MockAggregatorV3 public feed; // the feed new price calls use; rotated by `rotateFeed`
    MockAggregatorV3[] public feeds; // every feed ever listed; all keep reporting after retirement
    address public immutable owner;

    address[3] internal publishers = [address(0xA11CE), address(0xB0B), address(0xCA401)];
    bytes32 internal constant SALT = keccak256("inv-salt");

    struct Ghost {
        address publisher;
        bytes32 id;
        bool isPrice;
        address source;
        uint8 prediction;
        bytes32 sealDigest; // the call exactly as it was stored by the seal
        bytes32 settledDigest; // the call exactly as it was stored when it settled (0 while open)
    }

    Ghost[] public ghosts;
    mapping(address => uint256) public ghostSealed;
    mapping(address => uint256) public ghostSettled;
    uint256 public settleEvents;
    uint256 public batchSeals;
    uint256 public batchReveals;
    uint256 public rotations;

    constructor(ProofOfCallV2 poc_, address owner_) {
        poc = poc_;
        owner = owner_;
        priceResolver = new AggregatorV3Resolver();
        binResolver = new BinaryOutcomeResolver();
        bin = new MockBinarySource();
        feed = new MockAggregatorV3("BTC / USD"); // the handler administers its own feeds
        feed.pushRound(60_000e8, block.timestamp);
        feeds.push(feed);
    }

    function ghostCount() external view returns (uint256) {
        return ghosts.length;
    }

    function publisherAt(uint256 i) external view returns (address) {
        return publishers[i];
    }

    // ------------------------------------------------------------------ building blocks

    function _opening(Ghost memory g) internal view returns (ProofOfCallV2.Opening memory o) {
        o.publisher = g.publisher;
        o.callId = g.id;
        o.resolver = g.isPrice ? address(priceResolver) : address(binResolver);
        o.source = g.source;
        o.questionId = g.isPrice ? bytes32(0) : g.id;
        o.prediction = g.prediction;
        o.salt = SALT;
        if (g.isPrice) {
            ProofOfCallV2.Call memory c = poc.getCall(g.publisher, g.id);
            MockAggregatorV3 f = MockAggregatorV3(g.source);
            o.proof = abi.encode(_find(f, c.sealedAt), _find(f, uint256(c.sealedAt) + c.horizon));
        }
    }

    /// First round with updatedAt >= t, else the latest round (a stall proof candidate).
    function _find(MockAggregatorV3 f, uint256 t) internal view returns (uint80) {
        uint80 latest = f.latestRound();
        for (uint80 r = 1; r <= latest; ++r) {
            (,,, uint256 u,) = f.getRoundData(r);
            if (u >= t) return r;
        }
        return latest;
    }

    function _newGhost(address p, bool isPrice, uint8 prediction) internal returns (Ghost memory g, bytes32 c) {
        g.publisher = p;
        g.id = keccak256(abi.encode(ghosts.length));
        g.isPrice = isPrice;
        g.source = isPrice ? address(feed) : address(bin);
        g.prediction = prediction;
        c = poc.computeCommitment(
            p,
            g.id,
            isPrice ? address(priceResolver) : address(binResolver),
            g.source,
            isPrice ? bytes32(0) : g.id,
            prediction,
            SALT
        );
    }

    function _record(Ghost memory g) internal {
        g.sealDigest = keccak256(abi.encode(poc.getCall(g.publisher, g.id)));
        ghosts.push(g);
        ghostSealed[g.publisher]++;
    }

    /// Bookkeeping after any reveal or expire attempt on ghost `i`.
    function _noteIfSettled(uint256 i) internal {
        Ghost storage g = ghosts[i];
        if (g.settledDigest != bytes32(0)) return;
        ProofOfCallV2.Call memory c = poc.getCall(g.publisher, g.id);
        if (c.outcome == Outcome.Open) return;
        g.settledDigest = keccak256(abi.encode(c));
        ghostSettled[g.publisher]++;
        settleEvents++;
    }

    // ------------------------------------------------------------------ actions: seal

    function seal(uint256 who, bool isPrice, uint8 prediction, uint64 horizon) external {
        address p = publishers[who % 3];
        horizon = uint64(bound(horizon, 5 minutes, 20 minutes)); // short, so that calls reach their horizon
        (Ghost memory g, bytes32 c) = _newGhost(p, isPrice, uint8(bound(prediction, 1, 2)));
        uint64 rb = uint64(block.timestamp + horizon + poc.defaultMaxGap() + 1 hours);
        vm.prank(p);
        poc.seal(g.id, c, horizon, rb);
        _record(g);
    }

    function sealBatch(uint256 who, uint8 n, uint256 seed) external {
        address p = publishers[who % 3];
        n = uint8(bound(n, 1, 6));
        ProofOfCallV2.SealItem[] memory items = new ProofOfCallV2.SealItem[](n);
        Ghost[] memory gs = new Ghost[](n);
        uint256 base = ghosts.length;
        for (uint256 i = 0; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint64 horizon = uint64(bound(r, 5 minutes, 20 minutes));
            Ghost memory g;
            g.publisher = p;
            g.id = keccak256(abi.encode(base + i));
            g.isPrice = (r >> 100) % 2 == 0;
            g.source = g.isPrice ? address(feed) : address(bin);
            g.prediction = uint8(1 + (r >> 101) % 2);
            bytes32 c = poc.computeCommitment(
                p,
                g.id,
                g.isPrice ? address(priceResolver) : address(binResolver),
                g.source,
                g.isPrice ? bytes32(0) : g.id,
                g.prediction,
                SALT
            );
            items[i] = ProofOfCallV2.SealItem(
                g.id, c, horizon, uint64(block.timestamp + horizon + poc.defaultMaxGap() + 1 hours)
            );
            gs[i] = g;
        }
        vm.prank(p);
        poc.sealBatch(items);
        for (uint256 i = 0; i < n; ++i) {
            _record(gs[i]);
        }
        batchSeals++;
    }

    // ------------------------------------------------------------------ actions: the world moves

    /// Mostly small steps with frequent feed updates (so calls get scored), sometimes a long silent gap
    /// (so calls stall, void or expire).
    function tick(uint256 dt, int256 price, uint8 mode) external {
        bool longGap = mode % 16 == 0;
        dt = longGap ? bound(dt, 1 hours, 6 hours) : bound(dt, 1, 15 minutes);
        vm.warp(block.timestamp + dt);
        if (longGap || mode % 4 == 1) return;
        price = bound(price, 59_000e8, 61_000e8);
        for (uint256 i = 0; i < feeds.length; ++i) {
            feeds[i].pushRound(price, block.timestamp);
        }
    }

    /// Resolve the question of the first unresolved binary call at or after `idx`.
    function resolveQuestion(uint256 idx, uint8 status) external {
        uint256 n = ghosts.length;
        for (uint256 k = 0; k < n; ++k) {
            Ghost memory g = ghosts[(idx % n + k) % n];
            if (g.isPrice) continue;
            (uint8 current,) = bin.outcomeOf(g.id);
            if (current != 0) continue;
            bin.resolve(g.id, uint8(bound(status, 1, 3)));
            return;
        }
    }

    // ------------------------------------------------------------------ actions: owner

    function setDefaults(uint32 maxGap, uint16 flatBandBps) external {
        vm.prank(owner);
        poc.setDefaults(uint32(bound(maxGap, 5 minutes, 2 hours)), uint16(bound(flatBandBps, 0, 100)));
    }

    /// Retire the current price feed and list a fresh one. Open calls keep their old feed.
    function rotateFeed() external {
        if (rotations >= 4) return;
        MockAggregatorV3 next = new MockAggregatorV3("BTC / USD");
        next.pushRound(60_000e8, block.timestamp);
        address[] memory list = new address[](1);
        list[0] = address(next);
        vm.startPrank(owner);
        poc.retireSource(address(priceResolver), address(feed));
        poc.addSources(address(priceResolver), list);
        vm.stopPrank();
        feed = next;
        feeds.push(next);
        rotations++;
    }

    // ------------------------------------------------------------------ actions: settle

    /// The first open call at or after `idx` whose horizon has passed; `idx` itself if there is none.
    function _ripe(uint256 idx) internal view returns (uint256) {
        uint256 n = ghosts.length;
        for (uint256 k = 0; k < n; ++k) {
            uint256 i = (idx % n + k) % n;
            ProofOfCallV2.Call memory c = poc.getCall(ghosts[i].publisher, ghosts[i].id);
            if (c.outcome == Outcome.Open && block.timestamp >= uint256(c.sealedAt) + c.horizon) return i;
        }
        return idx % n;
    }

    function revealOne(uint256 idx) external {
        if (ghosts.length == 0) return;
        uint256 i = _ripe(idx);
        try poc.reveal(_opening(ghosts[i])) {} catch {}
        _noteIfSettled(i);
    }

    /// A batch of random openings; some are corrupted and must be skipped without effect.
    function revealBatch(uint256 seed, uint8 m) external {
        if (ghosts.length == 0) return;
        m = uint8(bound(m, 1, 6));
        ProofOfCallV2.Opening[] memory os = new ProofOfCallV2.Opening[](m);
        uint256[] memory picked = new uint256[](m);
        for (uint256 j = 0; j < m; ++j) {
            uint256 r = uint256(keccak256(abi.encode(seed, j)));
            picked[j] = j % 2 == 0 ? _ripe(r) : r % ghosts.length;
            os[j] = _opening(ghosts[picked[j]]);
            uint256 corrupt = (r >> 128) % 8;
            if (corrupt == 0) os[j].salt = bytes32(r);
            else if (corrupt == 1) os[j].prediction = os[j].prediction == 1 ? 2 : 1;
            else if (corrupt == 2) os[j].proof = abi.encode(uint80(1), uint80(1));
        }
        poc.revealBatch(os);
        for (uint256 j = 0; j < m; ++j) {
            _noteIfSettled(picked[j]);
        }
        batchReveals++;
    }

    function expireOne(uint256 idx) external {
        if (ghosts.length == 0) return;
        uint256 i = idx % ghosts.length;
        try poc.expire(ghosts[i].publisher, ghosts[i].id) {} catch {}
        _noteIfSettled(i);
    }

    function expireBatch(uint256 seed, uint8 m) external {
        if (ghosts.length == 0) return;
        m = uint8(bound(m, 1, 6));
        ProofOfCallV2.CallRef[] memory refs = new ProofOfCallV2.CallRef[](m);
        uint256[] memory picked = new uint256[](m);
        for (uint256 j = 0; j < m; ++j) {
            picked[j] = uint256(keccak256(abi.encode(seed, j))) % ghosts.length;
            refs[j] = ProofOfCallV2.CallRef(ghosts[picked[j]].publisher, ghosts[picked[j]].id);
        }
        poc.expireBatch(refs);
        for (uint256 j = 0; j < m; ++j) {
            _noteIfSettled(picked[j]);
        }
    }
}

contract ProofOfCallV2InvariantTest is Test {
    ProofOfCallV2 internal poc;
    HandlerV2 internal handler;
    address internal owner = makeAddr("owner");

    function setUp() public {
        vm.warp(1_800_000_000);
        poc = new ProofOfCallV2(owner, 1 hours, 10);
        handler = new HandlerV2(poc, owner);

        address[] memory resolvers = new address[](2);
        resolvers[0] = address(handler.priceResolver());
        resolvers[1] = address(handler.binResolver());
        address[] memory feeds = new address[](1);
        feeds[0] = address(handler.feed());
        address[] memory sources = new address[](1);
        sources[0] = address(handler.bin());
        vm.startPrank(owner);
        poc.addResolvers(resolvers);
        poc.addSources(resolvers[0], feeds);
        poc.addSources(resolvers[1], sources);
        vm.stopPrank();
        vm.warp(block.timestamp + 1);

        // Weighted: time has to pass and feeds have to report for calls to reach a scored outcome.
        bytes4[] memory selectors = new bytes4[](20);
        selectors[0] = HandlerV2.seal.selector;
        selectors[1] = HandlerV2.sealBatch.selector;
        selectors[2] = HandlerV2.setDefaults.selector;
        selectors[3] = HandlerV2.rotateFeed.selector;
        selectors[4] = HandlerV2.expireOne.selector;
        selectors[5] = HandlerV2.expireBatch.selector;
        selectors[6] = HandlerV2.resolveQuestion.selector;
        selectors[7] = HandlerV2.resolveQuestion.selector;
        selectors[8] = HandlerV2.revealBatch.selector;
        selectors[9] = HandlerV2.revealBatch.selector;
        selectors[10] = HandlerV2.revealOne.selector;
        selectors[11] = HandlerV2.revealOne.selector;
        selectors[12] = HandlerV2.revealOne.selector;
        for (uint256 i = 13; i < 20; ++i) {
            selectors[i] = HandlerV2.tick.selector;
        }
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// Every sealed call is either open or in exactly one outcome bucket, for every publisher.
    function invariant_countersAddUp() public view {
        uint256 open;
        uint256 n = handler.ghostCount();
        for (uint256 i = 0; i < n; ++i) {
            (address p, bytes32 id,,,,,) = handler.ghosts(i);
            if (poc.getCall(p, id).outcome == Outcome.Open) open++;
        }
        uint256 totalSealed;
        uint256 settled;
        for (uint256 i = 0; i < 3; ++i) {
            address p = handler.publisherAt(i);
            ProofOfCallV2.Scorecard memory c = poc.scorecard(p);
            uint256 mine = uint256(c.hits) + c.misses + c.flats + c.voids;
            totalSealed += c.sealedCalls;
            settled += mine;
            assertLe(c.expiries, c.misses);
            assertEq(c.sealedCalls, handler.ghostSealed(p));
            assertEq(mine, handler.ghostSettled(p));
        }
        assertEq(totalSealed, n);
        assertEq(totalSealed, open + settled);
    }

    /// Settling happens at most once per call (no double counting, also inside one batch).
    function invariant_settledAtMostOnce() public view {
        assertLe(handler.settleEvents(), handler.ghostCount());
    }

    /// What the seal stored never changes while the call is open, and what the settlement stored never
    /// changes afterwards: no owner action, batch, retirement or later reveal attempt rewrites a call.
    function invariant_callsAreImmutableBetweenTransitions() public view {
        uint256 n = handler.ghostCount();
        for (uint256 i = 0; i < n; ++i) {
            (address p, bytes32 id,,,, bytes32 sealDigest, bytes32 settledDigest) = handler.ghosts(i);
            ProofOfCallV2.Call memory c = poc.getCall(p, id);
            bytes32 nowDigest = keccak256(abi.encode(c));
            if (c.outcome == Outcome.Open) {
                assertEq(nowDigest, sealDigest, "open call changed");
                assertEq(settledDigest, bytes32(0));
            } else {
                assertEq(nowDigest, settledDigest, "settled call changed");
            }
        }
    }

    /// Per-call structure: seal-time snapshot within bounds, never backdated, and reveal data present
    /// exactly for revealed calls, against a (resolver, source) pair that was listed at seal time.
    function invariant_callStructure() public view {
        uint256 n = handler.ghostCount();
        for (uint256 i = 0; i < n; ++i) {
            (address p, bytes32 id,, address source, uint8 prediction,,) = handler.ghosts(i);
            ProofOfCallV2.Call memory c = poc.getCall(p, id);
            assertTrue(c.commitment != bytes32(0));
            assertGt(c.sealedAt, 0);
            assertLe(c.sealedAt, block.timestamp, "sealed in the future");
            assertGe(c.maxGap, 1 minutes);
            assertLe(c.maxGap, 7 days);
            assertLe(c.flatBandBps, 1000);
            assertGe(c.revealBy, uint256(c.sealedAt) + c.horizon + c.maxGap + 1 hours, "no time to reveal");

            bool revealed = c.outcome != Outcome.Open && c.outcome != Outcome.Expired;
            if (revealed) {
                assertTrue(poc.isRouteAllowedAt(c.resolver, c.source, c.sealedAt), "route not listed at seal time");
                assertEq(c.source, source);
                assertEq(c.prediction, prediction);
                assertEq(c.outcome == Outcome.Void, c.voidReason != 0);
            } else {
                assertEq(c.resolver, address(0));
                assertEq(c.source, address(0));
                assertEq(c.questionId, bytes32(0));
                assertEq(c.prediction, 0);
                assertEq(c.voidReason, 0);
                assertEq(c.entryValue, 0);
                assertEq(c.exitValue, 0);
            }
        }
    }

    /// Only publishers have scorecards: whoever relays, reveals, expires or administers gets nothing, and
    /// no call ever appears in a namespace that did not seal it.
    function invariant_noScorecardForNonPublishers() public view {
        address[4] memory others = [address(handler), owner, address(this), address(poc)];
        for (uint256 i = 0; i < others.length; ++i) {
            ProofOfCallV2.Scorecard memory c = poc.scorecard(others[i]);
            assertEq(uint256(c.sealedCalls) + c.hits + c.misses + c.flats + c.voids + c.expiries, 0);
        }
    }

    function invariant_holdsNoValue() public view {
        assertEq(address(poc).balance, 0);
        assertEq(address(handler.priceResolver()).balance, 0);
        assertEq(address(handler.binResolver()).balance, 0);
    }

    /// The owner cannot be changed by anything the handler does.
    function invariant_ownerUnchanged() public view {
        assertEq(poc.owner(), owner);
        assertEq(poc.pendingOwner(), address(0));
    }

    /// The handler itself must be able to reach scored outcomes, voids and expiries (a guard against a
    /// handler that silently stops exercising the settle paths).
    function test_handler_reachesEveryKindOfSettlement() public {
        handler.seal(0, true, 1, 0); // alice: price UP, 5 minute horizon
        handler.seal(1, true, 2, 0); // bob: price DOWN
        handler.seal(2, false, 1, 0); // third publisher: binary YES
        handler.sealBatch(0, 4, 7);
        handler.tick(2 minutes, 60_500e8, 2); // entry round
        handler.resolveQuestion(2, 1);
        handler.tick(6 minutes, 60_900e8, 2); // exit round for the 5 minute calls
        handler.revealOne(0);
        handler.revealOne(1);
        handler.revealOne(2);
        handler.rotateFeed();
        handler.seal(0, true, 1, 0); // on the new feed, never updated again
        handler.tick(6 hours, 0, 0); // a long silent gap: the rest stalls or expires
        handler.revealBatch(1, 6);
        handler.expireBatch(3, 6);
        handler.expireBatch(4, 6);

        uint256 hits;
        uint256 scoredMisses;
        uint256 expiries;
        for (uint256 i = 0; i < 3; ++i) {
            ProofOfCallV2.Scorecard memory c = poc.scorecard(handler.publisherAt(i));
            hits += c.hits;
            scoredMisses += c.misses - c.expiries;
            expiries += c.expiries;
        }
        assertGe(hits, 2, "price and binary hits");
        assertGe(scoredMisses, 1);
        assertGe(expiries, 1);
        assertGe(handler.settleEvents(), 4);
        invariant_countersAddUp();
        invariant_callsAreImmutableBetweenTransitions();
        invariant_callStructure();
    }
}
