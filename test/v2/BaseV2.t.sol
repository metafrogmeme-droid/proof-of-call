// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {Outcome, VoidReasons} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {GovernorOutcomeResolver} from "../../src/v2/resolvers/GovernorOutcomeResolver.sol";
import {BinaryOutcomeResolver} from "../../src/v2/resolvers/BinaryOutcomeResolver.sol";
import {MockAggregatorV3} from "../../src/mocks/MockAggregatorV3.sol";
import {MockGovernor, MockBinarySource} from "./utils/V2Mocks.sol";

abstract contract BaseV2Test is Test {
    ProofOfCallV2 internal poc;
    AggregatorV3Resolver internal priceResolver;
    GovernorOutcomeResolver internal govResolver;
    BinaryOutcomeResolver internal binResolver;
    MockAggregatorV3 internal btc;
    MockAggregatorV3 internal eth;
    MockGovernor internal gov;
    MockBinarySource internal bin;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice"); // publisher
    address internal bob = makeAddr("bob"); // second publisher / bystander

    uint32 internal constant GAP = 1 hours;
    uint16 internal constant BAND = 10; // 0.10 %
    uint64 internal constant H = 4 hours;
    uint256 internal constant T0 = 1_800_000_000;
    bytes32 internal constant SALT = keccak256("salt");
    bytes32 internal constant ID = keccak256("call-1");

    uint8 internal constant UP = 1;
    uint8 internal constant DOWN = 2;
    uint8 internal constant YES = 1;
    uint8 internal constant NO = 2;

    function setUp() public virtual {
        vm.warp(T0);
        btc = new MockAggregatorV3("BTC / USD");
        eth = new MockAggregatorV3("ETH / USD");
        gov = new MockGovernor();
        bin = new MockBinarySource();
        priceResolver = new AggregatorV3Resolver();
        govResolver = new GovernorOutcomeResolver();
        binResolver = new BinaryOutcomeResolver();
        poc = new ProofOfCallV2(owner, GAP, BAND);

        address[] memory resolvers = new address[](3);
        resolvers[0] = address(priceResolver);
        resolvers[1] = address(govResolver);
        resolvers[2] = address(binResolver);
        address[] memory feeds = new address[](2);
        feeds[0] = address(btc);
        feeds[1] = address(eth);
        vm.startPrank(owner);
        poc.addResolvers(resolvers);
        poc.addSources(address(priceResolver), feeds);
        poc.addSources(address(govResolver), _one(address(gov)));
        poc.addSources(address(binResolver), _one(address(bin)));
        vm.stopPrank();

        // Some history before any seal.
        btc.pushRound(60_000e8, T0 - 2 hours);
        btc.pushRound(60_100e8, T0 - 1 hours);
        eth.pushRound(3000e8, T0 - 30 minutes);
        vm.warp(T0 + 1 hours);
    }

    // ------------------------------------------------------------------ helpers

    function _one(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _revealBy(uint256 sealedAt, uint64 horizon) internal pure returns (uint64) {
        return uint64(sealedAt + horizon + GAP + 1 hours);
    }

    function _rounds(uint80 entry, uint80 exit) internal pure returns (bytes memory) {
        return abi.encode(entry, exit);
    }

    function _opening(
        address publisher,
        bytes32 id,
        address resolver,
        address source,
        bytes32 questionId,
        uint8 prediction,
        bytes memory proof
    ) internal pure returns (ProofOfCallV2.Opening memory) {
        return ProofOfCallV2.Opening(publisher, id, resolver, source, questionId, prediction, SALT, proof);
    }

    function _priceOpening(address publisher, bytes32 id, address feed, uint8 dir, uint80 entry, uint80 exit)
        internal
        view
        returns (ProofOfCallV2.Opening memory)
    {
        return _opening(publisher, id, address(priceResolver), feed, bytes32(0), dir, _rounds(entry, exit));
    }

    function _commit(ProofOfCallV2.Opening memory o) internal view returns (bytes32) {
        return poc.computeCommitment(o.publisher, o.callId, o.resolver, o.source, o.questionId, o.prediction, o.salt);
    }

    /// Seal `o` as its publisher with horizon `horizon` and the shortest allowed reveal window.
    function _sealOpening(ProofOfCallV2.Opening memory o, uint64 horizon) internal returns (uint256 sealedAt) {
        sealedAt = vm.getBlockTimestamp();
        bytes32 c = _commit(o); // computed before the prank
        vm.prank(o.publisher);
        poc.seal(o.callId, c, horizon, _revealBy(sealedAt, horizon));
    }

    /// Seal a price call with the default horizon.
    function _seal(address publisher, bytes32 id, address feed, uint8 dir) internal returns (uint256 sealedAt) {
        return _sealOpening(_priceOpening(publisher, id, feed, dir, 0, 0), H);
    }

    function _reveal(address publisher, bytes32 id, address feed, uint8 dir, uint80 entry, uint80 exit)
        internal
        returns (Outcome)
    {
        return poc.reveal(_priceOpening(publisher, id, feed, dir, entry, exit));
    }

    /// Standard scenario on BTC: seal now, entry round 10 minutes later at `p0`, exit round
    /// 5 minutes after the horizon at `p1`. Returns (entryRound, exitRound), warped past the horizon.
    function _scenario(uint8 dir, int256 p0, int256 p1) internal returns (uint80 entryRound, uint80 exitRound) {
        return _scenarioFor(alice, ID, dir, p0, p1);
    }

    function _scenarioFor(address publisher, bytes32 id, uint8 dir, int256 p0, int256 p1)
        internal
        returns (uint80 entryRound, uint80 exitRound)
    {
        uint256 s = _seal(publisher, id, address(btc), dir);
        entryRound = btc.pushRound(p0, s + 10 minutes);
        btc.pushRound((p0 + p1) / 2, s + 2 hours);
        exitRound = btc.pushRound(p1, s + H + 5 minutes);
        vm.warp(s + H + 10 minutes);
    }

    function _eq(Outcome a, Outcome b) internal pure {
        assertEq(uint8(a), uint8(b), "outcome");
    }

    function _settled(ProofOfCallV2.Scorecard memory c) internal pure returns (uint256) {
        return uint256(c.hits) + c.misses + c.flats + c.voids;
    }
}
