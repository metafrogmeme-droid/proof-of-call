// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProofOfCallV2} from "../../src/v2/ProofOfCallV2.sol";
import {AggregatorV3Resolver} from "../../src/v2/resolvers/AggregatorV3Resolver.sol";
import {GovernorOutcomeResolver} from "../../src/v2/resolvers/GovernorOutcomeResolver.sol";
import {BinaryOutcomeResolver} from "../../src/v2/resolvers/BinaryOutcomeResolver.sol";

/// @notice Walks the runtime bytecode of the v2 core and of every resolver and fails on any opcode that
///         could move value, run foreign code in our context, create contracts, self-destruct or write
///         transient storage. External reads compile to STATICCALL (0xFA), the only call opcode allowed.
///         The resolvers must also be free of SSTORE and SLOAD: they have no state at all.
contract BytecodeV2Test is Test {
    function _walk(bytes memory code, bool stateless) internal pure returns (bool sawStaticcall) {
        uint256 end = code.length;
        // Strip the CBOR metadata: its length is stored big-endian in the last two bytes.
        uint256 metaLen = (uint256(uint8(code[end - 2])) << 8) | uint256(uint8(code[end - 1]));
        end -= metaLen + 2;

        for (uint256 i = 0; i < end; ++i) {
            uint8 op = uint8(code[i]);
            if (op >= 0x60 && op <= 0x7f) {
                i += op - 0x5f; // skip PUSH1..PUSH32 immediates
                continue;
            }
            assertTrue(op != 0xf0, "CREATE found");
            assertTrue(op != 0xf1, "CALL found");
            assertTrue(op != 0xf2, "CALLCODE found");
            assertTrue(op != 0xf4, "DELEGATECALL found");
            assertTrue(op != 0xf5, "CREATE2 found");
            assertTrue(op != 0xff, "SELFDESTRUCT found");
            assertTrue(op != 0x5f, "PUSH0 found (evm_version must stay paris for QIE)");
            assertTrue(op != 0x5c && op != 0x5d && op != 0x5e && op != 0x49 && op != 0x4a, "Cancun opcode found");
            if (stateless) {
                assertTrue(op != 0x55, "SSTORE found in a resolver");
                assertTrue(op != 0x54, "SLOAD found in a resolver");
            }
            if (op == 0xfa) sawStaticcall = true;
        }
    }

    function test_core_runtimeHasNoValueMovingOrCodeRunningOpcodes() public {
        ProofOfCallV2 poc = new ProofOfCallV2(address(this), 1 hours, 10);
        assertTrue(_walk(address(poc).code, false), "expected STATICCALL for resolver calls");
    }

    function test_resolvers_runtimeIsStatelessAndReadOnly() public {
        assertTrue(_walk(address(new AggregatorV3Resolver()).code, true), "expected STATICCALL for feed reads");
        assertTrue(_walk(address(new GovernorOutcomeResolver()).code, true), "expected STATICCALL for governor reads");
        assertTrue(_walk(address(new BinaryOutcomeResolver()).code, true), "expected STATICCALL for source reads");
    }

    /// EIP-170: every contract fits the 24,576 byte limit with room to spare.
    function test_runtimeSizesAreWellBelowTheLimit() public {
        assertLt(address(new ProofOfCallV2(address(this), 1 hours, 10)).code.length, 20_000);
        assertLt(address(new AggregatorV3Resolver()).code.length, 8000);
        assertLt(address(new GovernorOutcomeResolver()).code.length, 8000);
        assertLt(address(new BinaryOutcomeResolver()).code.length, 8000);
    }
}
