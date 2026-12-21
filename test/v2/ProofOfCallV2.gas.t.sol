// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";
import {BaseV2Test} from "./BaseV2.t.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {ProofOfCall} from "../../src/ProofOfCall.sol";
import {Outcome} from "../../src/v2/interfaces/IOutcomeResolver.sol";

/// @dev `lastCallGas` under its current name; the pinned forge-std only declares the deprecated one.
interface VmFrameGas {
    function lastFrameGas() external view returns (Vm.Gas memory);
}

/// @notice Gas benchmarks: v1 one transaction per call against v2 batches.
///
/// The contract runs in Foundry's isolate mode, so every external call below is its own transaction and
/// the gas of the last call is that transaction's full gas: the 21,000 base cost, calldata, cold storage and
/// account access, and the execution. That is what a publisher pays on chain.
///
/// Run `forge test --match-contract ProofOfCallV2GasTest -vv` to print the table in docs/v2-design.md.
/// The assertions are loose regression guards, not exact snapshots.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract ProofOfCallV2GasTest is BaseV2Test {
    ProofOfCall internal v1;
    address internal carol = makeAddr("carol");

    function setUp() public override {
        super.setUp();
        address[] memory feeds = new address[](2);
        feeds[0] = address(btc);
        feeds[1] = address(eth);
        v1 = new ProofOfCall(owner, GAP, BAND, feeds);
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    function _used() internal view returns (uint256) {
        return VmFrameGas(address(vm)).lastFrameGas().gasTotalUsed;
    }

    // ------------------------------------------------------------------ seal

    /// `n` v1 seals of one publisher, one transaction each. Returns the total gas.
    function _v1Seals(address publisher, uint256 n) internal returns (uint256 total) {
        uint64 rb = _revealBy(vm.getBlockTimestamp(), H);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 c = v1.computeCommitment(publisher, bytes32(i), address(btc), i % 2 == 0 ? UP : DOWN, SALT);
            vm.prank(publisher);
            v1.seal(bytes32(i), c, H, rb);
            total += _used();
        }
    }

    function _v2Items(address publisher, uint256 n) internal view returns (ProofOfCallV2.SealItem[] memory items) {
        items = new ProofOfCallV2.SealItem[](n);
        uint64 rb = _revealBy(vm.getBlockTimestamp(), H);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 c = _commit(_priceOpening(publisher, bytes32(i), address(btc), i % 2 == 0 ? UP : DOWN, 0, 0));
            items[i] = ProofOfCallV2.SealItem(bytes32(i), c, H, rb);
        }
    }

    function _v2SingleSeals(address publisher, uint256 n) internal returns (uint256 total) {
        ProofOfCallV2.SealItem[] memory items = _v2Items(publisher, n);
        for (uint256 i = 0; i < n; ++i) {
            vm.prank(publisher);
            poc.seal(items[i].callId, items[i].commitment, items[i].horizon, items[i].revealBy);
            total += _used();
        }
    }

    function _v2SealBatch(address publisher, uint256 n) internal returns (uint256 total) {
        ProofOfCallV2.SealItem[] memory items = _v2Items(publisher, n);
        vm.prank(publisher);
        poc.sealBatch(items);
        total = _used();
    }

    function test_gas_seal_v1SingleVsV2Batch() public {
        console2.log("=== seal: gas per call (full transaction gas / number of calls) ===");
        uint256[4] memory sizes = [uint256(8), 16, 32, 64];
        for (uint256 k = 0; k < sizes.length; ++k) {
            uint256 n = sizes[k];
            uint256 snap = vm.snapshotState();
            uint256 v1Total = _v1Seals(alice, n);
            vm.revertToState(snap);
            uint256 v2Single = _v2SingleSeals(alice, n);
            vm.revertToState(snap);
            uint256 v2Batch = _v2SealBatch(alice, n);
            assertEq(poc.scorecard(alice).sealedCalls, n);
            vm.revertToState(snap);

            console2.log("calls", n);
            console2.log("  v1 seal x n       per call", v1Total / n);
            console2.log("  v2 seal x n       per call", v2Single / n);
            console2.log("  v2 sealBatch(n)   per call", v2Batch / n);
            console2.log("  v2 sealBatch(n)   total   ", v2Batch);
            console2.log("  saving vs v1, percent     ", (v1Total - v2Batch) * 100 / v1Total);

            assertLt(v2Batch, v1Total, "a batch must be cheaper than v1 single seals");
            assertLt(v2Batch * 100, v1Total * 70, "expected at least 30% saving per call");
            // The single v2 seal stays within 1% of v1: same storage layout, same event.
            assertLt(v2Single * 100, v1Total * 101, "v2 single seal regressed against v1");
        }
    }

    /// A full batch has to fit a block comfortably.
    function test_gas_sealBatch_maxBatchFitsABlock() public {
        uint256 total = _v2SealBatch(alice, 64);
        console2.log("sealBatch(64) total gas", total);
        assertLt(total, 3_500_000);
    }

    /// More than 50 seals per hour: one transaction, against 51 in v1.
    function test_gas_seal_fiftyOneCallsInOneHour() public {
        uint256 snap = vm.snapshotState();
        uint256 v1Total = _v1Seals(alice, 51);
        vm.revertToState(snap);
        uint256 v2Batch = _v2SealBatch(alice, 51);
        console2.log("51 seals: v1, 51 transactions, total gas", v1Total);
        console2.log("51 seals: v2, 1 transaction, total gas  ", v2Batch);
        assertLt(v2Batch, v1Total);
    }

    // ------------------------------------------------------------------ reveal

    /// Seal `n` BTC calls in v1 and in v2 in the same block, publish one entry and one exit round, and move
    /// past the horizon. Returns the v2 openings.
    function _sealedInBoth(uint256 n) internal returns (ProofOfCallV2.Opening[] memory os, uint80 e, uint80 x) {
        uint256 s = vm.getBlockTimestamp();
        _v1Seals(alice, n);
        _v2SealBatch(alice, n);
        e = btc.pushRound(60_000e8, s + 10 minutes);
        x = btc.pushRound(61_000e8, s + H + 5 minutes);
        os = new ProofOfCallV2.Opening[](n);
        for (uint256 i = 0; i < n; ++i) {
            os[i] = _priceOpening(alice, bytes32(i), address(btc), i % 2 == 0 ? UP : DOWN, e, x);
        }
        vm.warp(s + H + 10 minutes);
    }

    function test_gas_reveal_v1SingleVsV2Batch() public {
        console2.log("=== reveal (price call): gas per call ===");
        uint256[3] memory sizes = [uint256(8), 16, 32];
        for (uint256 k = 0; k < sizes.length; ++k) {
            uint256 n = sizes[k];
            uint256 snap = vm.snapshotState();
            (ProofOfCallV2.Opening[] memory os, uint80 e, uint80 x) = _sealedInBoth(n);
            uint256 ready = vm.snapshotState();

            uint256 v1Total;
            for (uint256 i = 0; i < n; ++i) {
                v1.reveal(alice, bytes32(i), address(btc), i % 2 == 0 ? UP : DOWN, SALT, e, x);
                v1Total += _used();
            }
            vm.revertToState(ready);

            uint256 v2Single;
            for (uint256 i = 0; i < n; ++i) {
                poc.reveal(os[i]);
                v2Single += _used();
            }
            vm.revertToState(ready);

            poc.revealBatch(os);
            uint256 v2Batch = _used();
            assertEq(_settled(poc.scorecard(alice)), n);
            vm.revertToState(snap);

            console2.log("calls", n);
            console2.log("  v1 reveal x n      per call", v1Total / n);
            console2.log("  v2 reveal x n      per call", v2Single / n);
            console2.log("  v2 revealBatch(n)  per call", v2Batch / n);
            console2.log("  v2 revealBatch(n)  total   ", v2Batch);
            console2.log("  saving vs v1, percent      ", (v1Total - v2Batch) * 100 / v1Total);

            assertLt(v2Batch, v1Total, "a batch must be cheaper than v1 single reveals");
            assertLt(v2Batch * 100, v1Total * 75, "expected at least 25% saving per call");
            // The resolver hop costs gas, the packed evidence slot saves more: a single v2 reveal must
            // not cost more than a v1 reveal.
            assertLt(v2Single, v1Total, "v2 single reveal dearer than v1");
        }
    }

    function test_gas_revealBatch_maxBatchFitsABlock() public {
        (ProofOfCallV2.Opening[] memory os,,) = _sealedInBoth(32);
        poc.revealBatch(os);
        uint256 total = _used();
        console2.log("revealBatch(32) total gas", total);
        assertLt(total, 3_600_000);
    }

    /// Skipped items are cheap: a batch of openings that are already settled costs little per item.
    function test_gas_revealBatch_skippedItemsAreCheap() public {
        (ProofOfCallV2.Opening[] memory os,,) = _sealedInBoth(32);
        poc.revealBatch(os);
        poc.revealBatch(os); // everything already settled
        uint256 total = _used();
        console2.log("revealBatch(32), all already settled, per item", total / 32);
        assertLt(total / 32, 12_000);
    }

    /// The other resolvers, for reference.
    function test_gas_reveal_otherResolvers() public {
        uint256 s = vm.getBlockTimestamp();
        ProofOfCallV2.Opening memory g =
            _opening(alice, keccak256("gov"), address(govResolver), address(gov), bytes32(uint256(7)), 1, "");
        ProofOfCallV2.Opening memory b =
            _opening(alice, keccak256("bin"), address(binResolver), address(bin), keccak256("q"), YES, "");
        _sealOpening(g, H);
        _sealOpening(b, H);
        gov.propose(7, s + 1 hours, 4);
        vm.warp(s + 1 hours);
        bin.resolve(keccak256("q"), 1);
        vm.warp(s + H);
        _eq(poc.reveal(g), Outcome.Hit);
        console2.log("v2 reveal, governor resolver", _used());
        _eq(poc.reveal(b), Outcome.Hit);
        console2.log("v2 reveal, binary resolver  ", _used());
    }

    // ------------------------------------------------------------------ expire

    function test_gas_expire_v1SingleVsV2Batch() public {
        uint256 n = 64;
        uint256 s = vm.getBlockTimestamp();
        _v1Seals(alice, n);
        _v2SealBatch(alice, n);
        vm.warp(uint256(_revealBy(s, H)) + 1);
        uint256 ready = vm.snapshotState();

        uint256 v1Total;
        for (uint256 i = 0; i < n; ++i) {
            v1.expire(alice, bytes32(i));
            v1Total += _used();
        }
        vm.revertToState(ready);

        ProofOfCallV2.CallRef[] memory refs = new ProofOfCallV2.CallRef[](n);
        for (uint256 i = 0; i < n; ++i) {
            refs[i] = ProofOfCallV2.CallRef(alice, bytes32(i));
        }
        poc.expireBatch(refs);
        uint256 v2Batch = _used();
        assertEq(poc.scorecard(alice).expiries, n);

        console2.log("=== expire: 64 calls ===");
        console2.log("  v1 expire x 64      per call", v1Total / n);
        console2.log("  v2 expireBatch(64)  per call", v2Batch / n);
        console2.log("  saving vs v1, percent       ", (v1Total - v2Batch) * 100 / v1Total);
        assertLt(v2Batch * 100, v1Total * 50, "expected at least 50% saving per call");
    }
}
