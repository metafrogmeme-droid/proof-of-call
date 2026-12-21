// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {Outcome} from "../../src/v2/interfaces/IOutcomeResolver.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {BinaryOutcomeResolver} from "../../src/v2/resolvers/BinaryOutcomeResolver.sol";
import {MockAggregatorV3} from "../../src/mocks/MockAggregatorV3.sol";
import {ScriptedResolver, MockBinarySource} from "./utils/V2Mocks.sol";

/// @notice The resolver and source allowlists: who can change them, and the rule that a call is opened
///         against the lists as they were when it was sealed.
contract ProofOfCallV2AllowlistTest is BaseV2Test {
    // ------------------------------------------------------------------ resolvers

    function test_addResolvers() public {
        AggregatorV3Resolver r = new AggregatorV3Resolver();
        vm.expectEmit(true, false, false, false, address(poc));
        emit ProofOfCallV2.ResolverAdded(address(r));
        vm.prank(owner);
        poc.addResolvers(_one(address(r)));
        assertEq(poc.resolverState(address(r)).addedAt, block.timestamp);
        assertEq(poc.resolverState(address(r)).retiredAt, 0);
        assertTrue(poc.isResolverAllowedAt(address(r), block.timestamp));
        assertFalse(poc.isResolverAllowedAt(address(r), block.timestamp - 1));
    }

    function test_addResolvers_revert_notOwner() public {
        address[] memory list = _one(address(new AggregatorV3Resolver()));
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.addResolvers(list);
    }

    function test_addResolvers_revert_alreadyListed() public {
        vm.expectRevert(bytes("POC: resolver already listed"));
        vm.prank(owner);
        poc.addResolvers(_one(address(priceResolver)));
    }

    function test_addResolvers_revert_duplicateInOneCall() public {
        address[] memory list = new address[](2);
        list[0] = address(new AggregatorV3Resolver());
        list[1] = list[0];
        vm.expectRevert(bytes("POC: resolver already listed"));
        vm.prank(owner);
        poc.addResolvers(list);
    }

    function test_addResolvers_revert_tooMany() public {
        vm.expectRevert(bytes("POC: too many resolvers"));
        vm.prank(owner);
        poc.addResolvers(new address[](33));
    }

    function test_addResolvers_revert_noCode() public {
        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: resolver has no code"));
        poc.addResolvers(_one(address(0)));
        vm.expectRevert(bytes("POC: resolver has no code"));
        poc.addResolvers(_one(alice));
        vm.stopPrank();
    }

    /// Listing something that is not a resolver (a price feed, a wrong interface version) is refused.
    function test_addResolvers_revert_notAResolver() public {
        ScriptedResolver wrongVersion = new ScriptedResolver();
        wrongVersion.setVersion(2);
        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: not a resolver"));
        poc.addResolvers(_one(address(btc)));
        vm.expectRevert(bytes("POC: not a resolver"));
        poc.addResolvers(_one(address(wrongVersion)));
        vm.stopPrank();
    }

    function test_retireResolver() public {
        vm.expectEmit(true, false, false, false, address(poc));
        emit ProofOfCallV2.ResolverRetired(address(priceResolver));
        vm.prank(owner);
        poc.retireResolver(address(priceResolver));
        assertEq(poc.resolverState(address(priceResolver)).retiredAt, block.timestamp);
        assertFalse(poc.isResolverAllowedAt(address(priceResolver), block.timestamp));
        assertTrue(poc.isResolverAllowedAt(address(priceResolver), block.timestamp - 1));
    }

    function test_retireResolver_reverts() public {
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.retireResolver(address(priceResolver));

        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: resolver not listed"));
        poc.retireResolver(makeAddr("x"));
        poc.retireResolver(address(priceResolver));
        vm.expectRevert(bytes("POC: resolver already retired"));
        poc.retireResolver(address(priceResolver));
        vm.stopPrank();
    }

    function test_retiredResolver_cannotBeReAdded() public {
        vm.startPrank(owner);
        poc.retireResolver(address(priceResolver));
        vm.expectRevert(bytes("POC: resolver already listed"));
        poc.addResolvers(_one(address(priceResolver)));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ sources

    function test_addSources() public {
        MockAggregatorV3 sol = new MockAggregatorV3("SOL / USD");
        vm.expectEmit(true, true, false, false, address(poc));
        emit ProofOfCallV2.SourceAdded(address(priceResolver), address(sol));
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(sol)));
        assertEq(poc.sourceState(address(priceResolver), address(sol)).addedAt, block.timestamp);
        assertTrue(poc.isSourceAllowedAt(address(priceResolver), address(sol), block.timestamp));
        assertTrue(poc.isRouteAllowedAt(address(priceResolver), address(sol), block.timestamp));
        assertFalse(poc.isRouteAllowedAt(address(priceResolver), address(sol), block.timestamp - 1));
    }

    /// A source is listed per resolver: a price feed is not a valid source for another resolver.
    function test_addSources_arePerResolver() public view {
        assertTrue(poc.isRouteAllowedAt(address(priceResolver), address(btc), block.timestamp));
        assertFalse(poc.isRouteAllowedAt(address(binResolver), address(btc), block.timestamp));
        assertFalse(poc.isRouteAllowedAt(address(govResolver), address(bin), block.timestamp));
        assertEq(poc.sourceState(address(binResolver), address(btc)).addedAt, 0);
    }

    function test_addSources_reverts() public {
        address[] memory sol = _one(address(new MockAggregatorV3("SOL / USD")));
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.addSources(address(priceResolver), sol);

        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: resolver not listed"));
        poc.addSources(makeAddr("x"), sol);
        vm.expectRevert(bytes("POC: source already listed"));
        poc.addSources(address(priceResolver), _one(address(btc)));
        vm.expectRevert(bytes("POC: source has no code"));
        poc.addSources(address(priceResolver), _one(alice));
        vm.expectRevert(bytes("POC: source has no code"));
        poc.addSources(address(priceResolver), _one(address(0)));
        vm.expectRevert(bytes("POC: too many sources"));
        poc.addSources(address(priceResolver), new address[](33));

        poc.retireResolver(address(priceResolver));
        vm.expectRevert(bytes("POC: resolver retired"));
        poc.addSources(address(priceResolver), sol);
        vm.stopPrank();
    }

    function test_addSources_maxPerCall() public {
        address[] memory list = new address[](32);
        for (uint256 i = 0; i < 32; ++i) {
            list[i] = address(new MockBinarySource());
        }
        vm.prank(owner);
        poc.addSources(address(binResolver), list);
        assertTrue(poc.isRouteAllowedAt(address(binResolver), list[31], block.timestamp));
    }

    function test_retireSource() public {
        vm.expectEmit(true, true, false, false, address(poc));
        emit ProofOfCallV2.SourceRetired(address(priceResolver), address(btc));
        vm.prank(owner);
        poc.retireSource(address(priceResolver), address(btc));
        assertFalse(poc.isSourceAllowedAt(address(priceResolver), address(btc), block.timestamp));
        assertTrue(poc.isSourceAllowedAt(address(priceResolver), address(btc), block.timestamp - 1));
        assertTrue(poc.isSourceAllowedAt(address(priceResolver), address(eth), block.timestamp)); // others unaffected
    }

    function test_retireSource_reverts() public {
        vm.expectRevert(bytes("POC: not owner"));
        vm.prank(alice);
        poc.retireSource(address(priceResolver), address(btc));

        vm.startPrank(owner);
        vm.expectRevert(bytes("POC: source not listed"));
        poc.retireSource(address(priceResolver), address(bin));
        vm.expectRevert(bytes("POC: source not listed"));
        poc.retireSource(address(binResolver), address(btc)); // listed, but for another resolver
        poc.retireSource(address(priceResolver), address(btc));
        vm.expectRevert(bytes("POC: source already retired"));
        poc.retireSource(address(priceResolver), address(btc));
        vm.expectRevert(bytes("POC: source already listed"));
        poc.addSources(address(priceResolver), _one(address(btc))); // and it cannot come back
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ snapshot at seal time

    /// Retiring a resolver never breaks a call that was sealed while it was listed.
    function test_reveal_resolverRetiredAfterSealStillWorks() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 10 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H + 5 minutes);
        vm.warp(s + 1);
        vm.prank(owner);
        poc.retireResolver(address(priceResolver));
        vm.warp(s + H + 10 minutes);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    function test_reveal_sourceRetiredAfterSealStillWorks() public {
        uint256 s = _seal(alice, ID, address(btc), UP);
        uint80 e = btc.pushRound(60_000e8, s + 10 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H + 5 minutes);
        vm.warp(s + 1);
        vm.prank(owner);
        poc.retireSource(address(priceResolver), address(btc));
        vm.warp(s + H + 10 minutes);
        _eq(_reveal(alice, ID, address(btc), UP, e, x), Outcome.Hit);
    }

    /// Both retired, and the owner gone: open calls still settle.
    function test_reveal_everythingRetiredAndOwnerRenouncedStillWorks() public {
        uint256 s = _seal(alice, ID, address(btc), DOWN);
        uint80 e = btc.pushRound(60_000e8, s + 10 minutes);
        uint80 x = btc.pushRound(61_000e8, s + H + 5 minutes);
        vm.warp(s + 1);
        vm.startPrank(owner);
        poc.retireSource(address(priceResolver), address(btc));
        poc.retireResolver(address(priceResolver));
        poc.renounceOwnership();
        vm.stopPrank();
        vm.warp(s + H + 10 minutes);
        _eq(_reveal(alice, ID, address(btc), DOWN, e, x), Outcome.Miss);
    }

    function test_reveal_revert_resolverRetiredBeforeSeal() public {
        vm.prank(owner);
        poc.retireResolver(address(priceResolver));
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: resolver not allowed"));
        _reveal(alice, ID, address(btc), UP, e, x);
    }

    /// Retirement takes effect in its own block: a call sealed in that same second is not covered.
    function test_reveal_revert_resolverRetiredInTheSealBlock() public {
        vm.prank(owner);
        poc.retireResolver(address(priceResolver));
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: resolver not allowed"));
        _reveal(alice, ID, address(btc), UP, e, x);
    }

    function test_reveal_revert_sourceRetiredBeforeSeal() public {
        vm.prank(owner);
        poc.retireSource(address(priceResolver), address(btc));
        (uint80 e, uint80 x) = _scenario(UP, 60_000e8, 61_000e8);
        vm.expectRevert(bytes("POC: source not allowed"));
        _reveal(alice, ID, address(btc), UP, e, x);
    }

    function test_reveal_revert_resolverNeverListed() public {
        AggregatorV3Resolver unlisted = new AggregatorV3Resolver();
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(unlisted), address(btc), 0, UP, _rounds(1, 2));
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: resolver not allowed"));
        poc.reveal(o);
    }

    /// A resolver or source listed after the seal does not make an old commitment openable.
    function test_reveal_revert_resolverAddedAfterSeal() public {
        AggregatorV3Resolver later = new AggregatorV3Resolver();
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(later), address(btc), 0, UP, _rounds(1, 2));
        uint256 s = _sealOpening(o, H);
        vm.warp(s + 1);
        vm.startPrank(owner);
        poc.addResolvers(_one(address(later)));
        poc.addSources(address(later), _one(address(btc)));
        vm.stopPrank();
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: resolver not allowed"));
        poc.reveal(o);
    }

    function test_reveal_revert_sourceAddedAfterSeal() public {
        MockAggregatorV3 sol = new MockAggregatorV3("SOL / USD");
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(sol), UP, 1, 2);
        uint256 s = _sealOpening(o, H);
        sol.pushRound(100e8, s + 1);
        sol.pushRound(110e8, s + H);
        vm.warp(s + 1);
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(sol)));
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: source not allowed"));
        poc.reveal(o);
    }

    /// Listed in the same block as the seal counts as listed (as for v1 feeds).
    function test_reveal_sourceAddedInTheSealBlockWorks() public {
        MockAggregatorV3 sol = new MockAggregatorV3("SOL / USD");
        vm.prank(owner);
        poc.addSources(address(priceResolver), _one(address(sol)));
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(sol), UP, 1, 2);
        uint256 s = _sealOpening(o, H);
        sol.pushRound(100e8, s + 1);
        sol.pushRound(110e8, s + H);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    /// A source listed for one resolver cannot be used through another.
    function test_reveal_revert_sourceListedForAnotherResolver() public {
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(binResolver), address(btc), 0, YES, "");
        uint256 s = _sealOpening(o, H);
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: source not allowed"));
        poc.reveal(o);
    }

    /// A publisher cannot score against a feed it scripts itself: only allowlisted sources resolve.
    function test_reveal_revert_publisherOwnedSource() public {
        vm.startPrank(alice);
        MockAggregatorV3 mine = new MockAggregatorV3("ALICE / USD");
        vm.stopPrank();
        ProofOfCallV2.Opening memory o = _priceOpening(alice, ID, address(mine), UP, 1, 2);
        uint256 s = _sealOpening(o, H);
        vm.startPrank(alice);
        mine.pushRound(1e8, s + 1);
        mine.pushRound(2e8, s + H);
        vm.stopPrank();
        vm.warp(s + H);
        vm.expectRevert(bytes("POC: source not allowed"));
        poc.reveal(o);
    }

    /// Retiring one resolver leaves calls of the others untouched, before and after.
    function test_retireResolver_doesNotAffectOtherResolvers() public {
        vm.prank(owner);
        poc.retireResolver(address(priceResolver));
        vm.warp(vm.getBlockTimestamp() + 1);

        bytes32 q = keccak256("q");
        ProofOfCallV2.Opening memory o = _opening(alice, ID, address(binResolver), address(bin), q, YES, "");
        uint256 s = _sealOpening(o, H);
        vm.warp(s + 1 hours);
        bin.resolve(q, 1);
        vm.warp(s + H);
        _eq(poc.reveal(o), Outcome.Hit);
    }

    /// A second deployment of the same resolver code is a different resolver: nothing carries over.
    function test_resolverIdentityIsTheAddress() public {
        BinaryOutcomeResolver twin = new BinaryOutcomeResolver();
        assertFalse(poc.isResolverAllowedAt(address(twin), block.timestamp));
        assertFalse(poc.isRouteAllowedAt(address(twin), address(bin), block.timestamp));
    }
}
