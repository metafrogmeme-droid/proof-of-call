// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IGovernorLike} from "../../../src/v2/interfaces/IGovernorLike.sol";
import {IBinaryOutcomeSource} from "../../../src/v2/interfaces/IBinaryOutcomeSource.sol";
import {IOutcomeResolver, Outcome} from "../../../src/v2/interfaces/IOutcomeResolver.sol";
import {ProofOfCallV2} from "../../../src/v2/ProofOfCallV2.sol";

/// @dev A governor with OpenZeppelin semantics: a proposal is Active until its deadline has passed, then
///      shows its final state. `force` overrides the state for edge cases.
contract MockGovernor is IGovernorLike {
    struct Proposal {
        uint256 deadline;
        uint8 finalState;
        bool exists;
        bool forced;
        uint8 forcedState;
    }

    mapping(uint256 => Proposal) internal proposals;
    bool public blockNumberClock;
    bool public clockReverts;
    bool public deadlineReverts;
    bool public stateReverts;

    function propose(uint256 id, uint256 deadline, uint8 finalState) external {
        proposals[id] = Proposal(deadline, finalState, true, false, 0);
    }

    function setDeadline(uint256 id, uint256 deadline) external {
        proposals[id].deadline = deadline;
    }

    function force(uint256 id, uint8 state_) external {
        proposals[id].forced = true;
        proposals[id].forcedState = state_;
    }

    function setBlockNumberClock(bool on) external {
        blockNumberClock = on;
    }

    function setReverts(bool clock_, bool deadline_, bool state_) external {
        (clockReverts, deadlineReverts, stateReverts) = (clock_, deadline_, state_);
    }

    function state(uint256 id) external view returns (uint8) {
        require(!stateReverts, "GOVMOCK: state");
        Proposal memory p = proposals[id];
        require(p.exists, "GOVMOCK: unknown proposal");
        if (p.forced) return p.forcedState;
        return block.timestamp <= p.deadline ? 1 : p.finalState;
    }

    function proposalDeadline(uint256 id) external view returns (uint256) {
        require(!deadlineReverts, "GOVMOCK: deadline");
        return proposals[id].deadline; // 0 for an unknown proposal, like OpenZeppelin v5
    }

    function clock() external view returns (uint48) {
        require(!clockReverts, "GOVMOCK: clock");
        return uint48(blockNumberClock ? block.number : block.timestamp);
    }
}

/// @dev A well-behaved binary outcome source (write-once, stamped with the block time), plus `force` to
///      model sources that break those rules.
contract MockBinarySource is IBinaryOutcomeSource {
    struct Q {
        uint8 status;
        uint64 resolvedAt;
    }

    mapping(bytes32 => Q) internal questions;
    bool public reverting;

    function resolve(bytes32 id, uint8 status) external {
        require(questions[id].status == 0, "BINMOCK: already resolved");
        require(status != 0, "BINMOCK: zero status");
        questions[id] = Q(status, uint64(block.timestamp));
    }

    function force(bytes32 id, uint8 status, uint64 resolvedAt) external {
        questions[id] = Q(status, resolvedAt);
    }

    function setReverting(bool on) external {
        reverting = on;
    }

    function outcomeOf(bytes32 id) external view returns (uint8, uint64) {
        require(!reverting, "BINMOCK: reverting");
        Q memory q = questions[id];
        return (q.status, q.resolvedAt);
    }
}

/// @dev A resolver that answers whatever raw words it is told to, to test how the core validates answers.
contract ScriptedResolver {
    uint256 public version = 1;
    uint256 public rawOutcome = 1;
    uint256 public rawReason;
    int256 public entryValue;
    int256 public exitValue;
    /// 0 answer normally, 1 revert with a message, 2 revert without data, 3 return 3 words, 4 return 5 words,
    /// 5 return nothing, 6 burn all gas, 7 custom error
    uint8 public mode;

    error Custom(uint256 code);

    function set(uint256 outcome_, uint256 reason_, int256 entry_, int256 exit_) external {
        (rawOutcome, rawReason, entryValue, exitValue) = (outcome_, reason_, entry_, exit_);
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function setVersion(uint256 v) external {
        version = v;
    }

    function resolverInterfaceVersion() external view returns (uint256) {
        return version;
    }

    function resolverKind() external pure returns (string memory) {
        return "ScriptedResolver";
    }

    function resolve(IOutcomeResolver.Query calldata, bytes calldata) external view {
        uint8 m = mode;
        if (m == 1) revert("SCRIPTED: no");
        if (m == 7) revert Custom(42);
        if (m == 6) {
            while (true) {}
        }
        (uint256 a, uint256 b, int256 c, int256 d) = (rawOutcome, rawReason, entryValue, exitValue);
        assembly {
            if eq(m, 2) { revert(0, 0) }
            if eq(m, 5) { return(0, 0) }
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            mstore(add(p, 0x60), d)
            mstore(add(p, 0x80), 7)
            if eq(m, 3) { return(p, 0x60) }
            if eq(m, 4) { return(p, 0xa0) }
            return(p, 0x80)
        }
    }
}

/// @dev A resolver that tries to change state while resolving: write its own storage, or re-enter the core.
///      Under STATICCALL both must fail. Declared non-view on purpose; it has the same selector.
contract MeddlingResolver {
    ProofOfCallV2 public immutable poc;
    uint256 public counter;
    bool public reenter;

    constructor(ProofOfCallV2 poc_) {
        poc = poc_;
    }

    function setReenter(bool on) external {
        reenter = on;
    }

    function resolverInterfaceVersion() external pure returns (uint256) {
        return 1;
    }

    function resolve(IOutcomeResolver.Query calldata, bytes calldata)
        external
        returns (Outcome, uint8, int128, int128)
    {
        if (reenter) {
            poc.seal(keccak256("reentered"), keccak256("c"), 1 hours, uint64(block.timestamp + 4 hours));
        } else {
            counter++;
        }
        return (Outcome.Hit, 0, 0, 0);
    }
}

/// @dev What a Multicall-style relay does: forward calls, so the target sees the relay as msg.sender.
contract Relay {
    function forward(address target, bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = target.call(data);
        require(ok, "RELAY: call failed");
        return ret;
    }
}

/// @dev Tries to push value into a contract.
contract ValueSender {
    function send(address to, uint256 amount) external returns (bool ok) {
        (ok,) = to.call{value: amount}("");
    }

    receive() external payable {}
}
