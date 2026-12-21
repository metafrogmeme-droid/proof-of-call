// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAggregatorV3} from "../../interfaces/IAggregatorV3.sol";
import {IOutcomeResolver, Outcome, VoidReasons} from "../interfaces/IOutcomeResolver.sol";

/// @title AggregatorV3Resolver
/// @notice Scores a direction call (UP / DOWN) against a Chainlink-style `AggregatorV3` price feed, as
///         exposed by the QIE Oracle. Stateless; UNAUDITED DRAFT (docs/v2-design.md).
///
/// The round proofs and the scoring are those of ProofOfCall v1, line for line, including the revert
/// messages (`test/v2/AggregatorV3Resolver.t.sol` checks v1 and v2 against each other):
///   - `source` is the feed, `questionId` must be 0, `prediction` is UP (1) or DOWN (2);
///   - `proof` is `abi.encode(uint80 entryRound, uint80 exitRound)`;
///   - the entry round must be the first round updated at or after the seal, the exit round the first
///     round updated at or after the target; a round older than its target is only accepted as a stall
///     proof (it is the latest round and the feed has been silent for more than `maxGap`);
///   - a stalled feed or unusable data gives VOID, a move within `flatBandBps` gives FLAT.
/// `entryValue` / `exitValue` are the entry and exit prices (0 for a VOID call).
contract AggregatorV3Resolver is IOutcomeResolver {
    /// @dev Result of proving one round against one target time.
    struct RoundProof {
        bool stalled;
        bool badData;
        int256 answer;
        uint256 updatedAt;
    }

    uint8 public constant UP = 1;
    uint8 public constant DOWN = 2;
    uint256 public constant BPS = 10_000;
    /// @dev Answers above this are treated as bad data; keeps all scoring arithmetic overflow-free.
    int256 public constant MAX_ANSWER = int256(type(int128).max);

    function resolverInterfaceVersion() external pure returns (uint256) {
        return 1;
    }

    function resolverKind() external pure returns (string memory) {
        return "AggregatorV3Resolver";
    }

    /// @inheritdoc IOutcomeResolver
    function resolve(Query calldata q, bytes calldata proof)
        external
        view
        returns (Outcome outcome, uint8 voidReason, int128 entryValue, int128 exitValue)
    {
        require(q.prediction == UP || q.prediction == DOWN, "POC: bad direction");
        require(q.questionId == bytes32(0), "POC: bad question");
        require(proof.length == 64, "POC: bad proof");
        (uint256 entryRound, uint256 exitRound) = abi.decode(proof, (uint256, uint256));
        require(entryRound <= type(uint80).max && exitRound <= type(uint80).max, "POC: bad proof");

        RoundProof memory entry = _proveRound(q.source, uint80(entryRound), q.sealedAt, q.maxGap);
        RoundProof memory exit = _proveRound(q.source, uint80(exitRound), q.target, q.maxGap);

        if (entry.stalled) return (Outcome.Void, VoidReasons.ENTRY_STALLED, 0, 0);
        if (entry.badData) return (Outcome.Void, VoidReasons.ENTRY_BAD_DATA, 0, 0);
        if (exit.stalled) return (Outcome.Void, VoidReasons.EXIT_STALLED, 0, 0);
        if (exit.badData) return (Outcome.Void, VoidReasons.EXIT_BAD_DATA, 0, 0);

        // Proven answers are in (0, MAX_ANSWER] = (0, int128.max], so the casts cannot truncate.
        outcome = _score(q.prediction, entry.answer, exit.answer, q.flatBandBps);
        return (outcome, VoidReasons.NONE, int128(entry.answer), int128(exit.answer));
    }

    /// @dev Prove that `roundId` is the first round of `feed` with updatedAt >= `t`, or, if the round is
    ///      older than `t`, that it is the latest round and the feed has been silent for more than `maxGap`
    ///      past `t` (a stall). Anything else reverts, so a caller cannot pick a convenient round.
    function _proveRound(address feed, uint80 roundId, uint256 t, uint32 maxGap)
        internal
        view
        returns (RoundProof memory p)
    {
        require(roundId != 0, "POC: zero round");
        IAggregatorV3 agg = IAggregatorV3(feed);

        uint80 rid;
        int256 answer;
        uint256 updatedAt;
        uint80 answeredInRound;
        try agg.getRoundData(roundId) returns (uint80 r, int256 a, uint256, uint256 u, uint80 air) {
            (rid, answer, updatedAt, answeredInRound) = (r, a, u, air);
        } catch {
            revert("POC: round unreadable");
        }
        require(rid == roundId, "POC: round id mismatch");

        if (updatedAt < t) {
            // Only valid as a stall proof.
            uint80 latest;
            try agg.latestRoundData() returns (uint80 r, int256, uint256, uint256, uint80) {
                latest = r;
            } catch {
                revert("POC: latest round unreadable");
            }
            require(latest == roundId, "POC: round before target");
            require(block.timestamp > t + maxGap, "POC: no round after target yet");
            p.stalled = true;
            p.updatedAt = updatedAt;
            return p;
        }

        if (roundId != 1) {
            uint80 prevId;
            uint256 prevUpdatedAt;
            try agg.getRoundData(roundId - 1) returns (uint80 r, int256, uint256, uint256 u, uint80) {
                (prevId, prevUpdatedAt) = (r, u);
            } catch {
                revert("POC: previous round unreadable");
            }
            require(prevId == roundId - 1, "POC: previous round id mismatch");
            require(prevUpdatedAt < t, "POC: not first round after target");
        }

        p.updatedAt = updatedAt;
        if (
            updatedAt > block.timestamp || updatedAt - t > maxGap || answer <= 0 || answer > MAX_ANSWER
                || answeredInRound < roundId
        ) {
            // A gap above maxGap means the feed was too slow to give a fair price: fail closed.
            if (updatedAt <= block.timestamp && updatedAt - t > maxGap) p.stalled = true;
            else p.badData = true;
            return p;
        }
        p.answer = answer;
    }

    /// @dev Both prices are in (0, MAX_ANSWER], so the arithmetic below cannot overflow.
    function _score(uint8 direction, int256 entryPrice, int256 exitPrice, uint16 flatBandBps)
        internal
        pure
        returns (Outcome)
    {
        uint256 p0 = uint256(entryPrice);
        uint256 p1 = uint256(exitPrice);
        uint256 move = p1 > p0 ? p1 - p0 : p0 - p1;
        if (move * BPS <= p0 * flatBandBps) return Outcome.Flat;
        bool wentUp = p1 > p0;
        return (wentUp == (direction == UP)) ? Outcome.Hit : Outcome.Miss;
    }
}
