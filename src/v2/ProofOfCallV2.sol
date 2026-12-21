// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutcomeResolver, Outcome} from "./interfaces/IOutcomeResolver.sol";

/// @title ProofOfCallV2
/// @notice Sealed, on-chain-scored forecasts with public per-publisher scorecards: the ProofOfCall v1
///         commit-reveal primitive with batching and pluggable outcome resolvers.
///
/// UNAUDITED DRAFT. Not deployed anywhere. See docs/v2-design.md before using this for anything.
///
/// Lifecycle of a call (unchanged from v1):
///   1. seal    - the publisher stores a hash commitment. Resolver, source, question and prediction stay
///                hidden. `sealedAt` is always `block.timestamp`, so a call cannot be backdated.
///   2. reveal  - after the horizon, anyone holding the opening reveals it with a resolver-specific proof.
///                The resolver named in the opening scores the call HIT / MISS / FLAT, or VOID when its
///                source stalled or gave unusable data.
///   3. expire  - a call not revealed by its deadline can be expired by anyone and counts as a MISS.
///
/// New in v2:
///   - `sealBatch` / `revealBatch` / `expireBatch`, bounded. The publisher of a seal is always
///     `msg.sender`; there is no publisher argument, so batching needs no Multicall-style relay (which
///     would seal in the relay's namespace, open to everyone).
///   - Outcome resolvers (`IOutcomeResolver`): stateless adapters for price feeds, governors and binary
///     on-chain outcomes. Resolvers and their sources are allowlisted by the owner with timestamps, and a
///     call can only be opened against a (resolver, source) pair that was listed when it was sealed.
///
/// Hard properties (unchanged from v1): accepts no value and holds no funds, is not upgradeable, makes only
/// STATICCALLs, and the owner can only manage the allowlists and the defaults for new seals. Settings are
/// snapshotted per call at seal time, so no owner action changes how an existing call is scored.
contract ProofOfCallV2 {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Call {
        bytes32 commitment;
        uint64 sealedAt;
        uint64 horizon;
        uint64 revealBy;
        uint32 maxGap;
        uint16 flatBandBps;
        Outcome outcome;
        uint8 voidReason; // a VoidReasons code, non-zero only when outcome is Void
        address resolver;
        uint8 prediction;
        address source;
        bytes32 questionId;
        int128 entryValue; // resolver evidence, e.g. the entry price; shares a slot with exitValue
        int128 exitValue; // resolver evidence, e.g. the exit price
    }

    struct Scorecard {
        uint64 sealedCalls;
        uint64 hits;
        uint64 misses; // includes expired calls
        uint64 flats;
        uint64 voids;
        uint64 expiries;
    }

    struct ListState {
        uint64 addedAt;
        uint64 retiredAt; // 0 while active
    }

    struct SealItem {
        bytes32 callId;
        bytes32 commitment;
        uint64 horizon;
        uint64 revealBy;
    }

    /// @notice Everything needed to open one call. `proof` is not part of the commitment: it is evidence
    ///         the resolver verifies, like the two round ids of a v1 reveal.
    struct Opening {
        address publisher;
        bytes32 callId;
        address resolver;
        address source;
        bytes32 questionId;
        uint8 prediction;
        bytes32 salt;
        bytes proof;
    }

    struct CallRef {
        address publisher;
        bytes32 callId;
    }

    /// @notice Per-item result of `revealBatch`. Anything other than `Revealed` changed no state.
    enum RevealStatus {
        Revealed,
        UnknownCall,
        AlreadySettled,
        HorizonNotReached,
        WindowClosed,
        WrongOpening,
        ProofTooLong,
        ResolverNotAllowed,
        SourceNotAllowed,
        ResolverReverted, // malformed proof, outcome not final yet, or unreadable source
        BadResolution // the resolver returned something outside its contract
    }

    /// @dev What a resolver returned, after validation.
    struct Resolution {
        Outcome outcome;
        uint8 voidReason;
        int128 entryValue;
        int128 exitValue;
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint256 public constant BPS = 10_000;
    uint64 public constant MIN_HORIZON = 5 minutes;
    uint64 public constant MAX_HORIZON = 366 days;
    uint64 public constant MIN_REVEAL_WINDOW = 1 hours;
    uint64 public constant MAX_REVEAL_WINDOW = 30 days;
    uint32 public constant MIN_MAX_GAP = 1 minutes;
    uint32 public constant MAX_MAX_GAP = 7 days;
    uint16 public constant MAX_FLAT_BAND_BPS = 1000;
    /// @dev Bound of the only admin loops (resolvers or sources added in one transaction).
    uint256 public constant MAX_LIST_PER_TX = 32;
    uint256 public constant MAX_SEAL_BATCH = 64;
    uint256 public constant MAX_REVEAL_BATCH = 32;
    uint256 public constant MAX_EXPIRE_BATCH = 64;
    /// @dev Proofs are copied to memory, passed to the resolver and logged; keep each one small.
    uint256 public constant MAX_PROOF_BYTES = 512;
    uint256 public constant RESOLVER_INTERFACE_VERSION = 1;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    address public owner;
    address public pendingOwner;

    /// @notice Defaults copied into each new call at seal time.
    uint32 public defaultMaxGap;
    uint16 public defaultFlatBandBps;

    mapping(address resolver => ListState) internal _resolvers;
    mapping(address resolver => mapping(address source => ListState)) internal _sources;
    mapping(address publisher => mapping(bytes32 callId => Call)) internal _calls;
    mapping(address publisher => Scorecard) internal _scorecards;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @dev Same signature as the v1 `Sealed` event. Emitted once per call, by `seal` and by `sealBatch`.
    event Sealed(
        address indexed publisher,
        bytes32 indexed callId,
        bytes32 commitment,
        uint64 sealedAt,
        uint64 horizon,
        uint64 revealBy,
        uint32 maxGap,
        uint16 flatBandBps
    );
    event Revealed(
        address indexed publisher,
        bytes32 indexed callId,
        address indexed resolver,
        address source,
        bytes32 questionId,
        uint8 prediction,
        Outcome outcome,
        uint8 voidReason,
        int128 entryValue,
        int128 exitValue,
        bytes proof
    );
    /// @dev Same signature as the v1 `Expired` event.
    event Expired(address indexed publisher, bytes32 indexed callId, address indexed caller);
    event ResolverAdded(address indexed resolver);
    event ResolverRetired(address indexed resolver);
    event SourceAdded(address indexed resolver, address indexed source);
    event SourceRetired(address indexed resolver, address indexed source);
    event DefaultsUpdated(uint32 maxGap, uint16 flatBandBps);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ---------------------------------------------------------------------
    // Construction and admin
    // ---------------------------------------------------------------------

    modifier onlyOwner() {
        require(msg.sender == owner, "POC: not owner");
        _;
    }

    constructor(address initialOwner, uint32 maxGap, uint16 flatBandBps) {
        require(initialOwner != address(0), "POC: zero owner");
        owner = initialOwner;
        emit OwnershipTransferred(address(0), initialOwner);
        _setDefaults(maxGap, flatBandBps);
    }

    /// @notice List resolvers. A listed or retired resolver can never be listed again.
    function addResolvers(address[] calldata resolvers) external onlyOwner {
        require(resolvers.length <= MAX_LIST_PER_TX, "POC: too many resolvers");
        for (uint256 i = 0; i < resolvers.length; ++i) {
            address resolver = resolvers[i];
            require(resolver.code.length != 0, "POC: resolver has no code");
            require(_resolvers[resolver].addedAt == 0, "POC: resolver already listed");
            try IOutcomeResolver(resolver).resolverInterfaceVersion() returns (uint256 v) {
                require(v == RESOLVER_INTERFACE_VERSION, "POC: not a resolver");
            } catch {
                revert("POC: not a resolver");
            }
            _resolvers[resolver].addedAt = uint64(block.timestamp);
            emit ResolverAdded(resolver);
        }
    }

    /// @notice Retire a resolver. Calls sealed before this block can still be revealed through it.
    function retireResolver(address resolver) external onlyOwner {
        ListState storage s = _resolvers[resolver];
        require(s.addedAt != 0, "POC: resolver not listed");
        require(s.retiredAt == 0, "POC: resolver already retired");
        s.retiredAt = uint64(block.timestamp);
        emit ResolverRetired(resolver);
    }

    /// @notice List outcome sources (price feeds, governors, ...) for an active resolver. A source listed
    ///         or retired for a resolver can never be listed for it again.
    function addSources(address resolver, address[] calldata sources) external onlyOwner {
        ListState storage r = _resolvers[resolver];
        require(r.addedAt != 0, "POC: resolver not listed");
        require(r.retiredAt == 0, "POC: resolver retired");
        require(sources.length <= MAX_LIST_PER_TX, "POC: too many sources");
        for (uint256 i = 0; i < sources.length; ++i) {
            address source = sources[i];
            require(source.code.length != 0, "POC: source has no code");
            require(_sources[resolver][source].addedAt == 0, "POC: source already listed");
            _sources[resolver][source].addedAt = uint64(block.timestamp);
            emit SourceAdded(resolver, source);
        }
    }

    /// @notice Retire a source. Calls sealed before this block can still be revealed against it.
    function retireSource(address resolver, address source) external onlyOwner {
        ListState storage s = _sources[resolver][source];
        require(s.addedAt != 0, "POC: source not listed");
        require(s.retiredAt == 0, "POC: source already retired");
        s.retiredAt = uint64(block.timestamp);
        emit SourceRetired(resolver, source);
    }

    /// @notice Change the defaults for calls sealed from now on. Existing calls keep their snapshot.
    function setDefaults(uint32 maxGap, uint16 flatBandBps) external onlyOwner {
        _setDefaults(maxGap, flatBandBps);
    }

    /// @notice Start a two-step ownership transfer. Passing address(0) cancels a pending transfer.
    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "POC: not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Give up ownership for good. The allowlists and defaults are then frozen.
    function renounceOwnership() external onlyOwner {
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
        pendingOwner = address(0);
    }

    // ---------------------------------------------------------------------
    // Seal
    // ---------------------------------------------------------------------

    /// @notice Seal a call in the caller's namespace.
    /// @param callId     publisher-chosen id, unique per publisher
    /// @param commitment computeCommitment(msg.sender, callId, resolver, source, questionId, prediction, salt)
    /// @param horizon    seconds from now until the call's target time
    /// @param revealBy   absolute deadline for reveal; after it anyone may expire the call
    function seal(bytes32 callId, bytes32 commitment, uint64 horizon, uint64 revealBy) external {
        _seal(callId, commitment, horizon, revealBy, defaultMaxGap, defaultFlatBandBps);
        unchecked {
            _scorecards[msg.sender].sealedCalls++;
        }
    }

    /// @notice Seal up to MAX_SEAL_BATCH calls in the caller's namespace, all with this block's timestamp.
    /// @dev Atomic: every item passes exactly the checks of `seal`, or the whole batch reverts (including
    ///      on a call id that already exists or appears twice). Only the caller can add calls to its own
    ///      namespace, so nobody else can make a batch revert.
    function sealBatch(SealItem[] calldata items) external {
        uint256 n = items.length;
        require(n != 0, "POC: empty batch");
        require(n <= MAX_SEAL_BATCH, "POC: batch too large");
        uint32 maxGap = defaultMaxGap;
        uint16 flatBandBps = defaultFlatBandBps;
        for (uint256 i = 0; i < n; ++i) {
            SealItem calldata item = items[i];
            _seal(item.callId, item.commitment, item.horizon, item.revealBy, maxGap, flatBandBps);
        }
        unchecked {
            _scorecards[msg.sender].sealedCalls += uint64(n);
        }
    }

    // ---------------------------------------------------------------------
    // Reveal
    // ---------------------------------------------------------------------

    /// @notice Reveal and score a call. Callable by anyone who holds the opening. Reverts with the exact
    ///         reason (the resolver's own message for a rejected proof) when the call cannot be scored.
    function reveal(Opening calldata o) external returns (Outcome outcome) {
        RevealStatus status;
        (status, outcome) = _reveal(o, true);
        if (status != RevealStatus.Revealed) _revertWith(status);
    }

    /// @notice Reveal up to MAX_REVEAL_BATCH calls of any publishers.
    /// @dev Not atomic, on purpose: openings are public once this transaction is pending, so anyone could
    ///      reveal one item first and make an atomic batch revert. An item that cannot be scored right now
    ///      is skipped without any state change and without an event, and its status is returned (simulate
    ///      with eth_call to read it). The call stays open and can be revealed later with `reveal`.
    function revealBatch(Opening[] calldata items) external returns (RevealStatus[] memory statuses) {
        uint256 n = items.length;
        require(n != 0, "POC: empty batch");
        require(n <= MAX_REVEAL_BATCH, "POC: batch too large");
        statuses = new RevealStatus[](n);
        for (uint256 i = 0; i < n; ++i) {
            (statuses[i],) = _reveal(items[i], false);
        }
    }

    // ---------------------------------------------------------------------
    // Expire
    // ---------------------------------------------------------------------

    /// @notice Close a call that was not revealed by its deadline. Counts as a MISS. Callable by anyone.
    function expire(address publisher, bytes32 callId) external {
        Call storage c = _calls[publisher][callId];
        require(c.sealedAt != 0, "POC: unknown call");
        require(c.outcome == Outcome.Open, "POC: already settled");
        require(block.timestamp > c.revealBy, "POC: reveal window open");
        _expire(c, publisher, callId);
    }

    /// @notice Expire up to MAX_EXPIRE_BATCH calls. Items that cannot be expired (unknown, settled, reveal
    ///         window still open) are skipped without any state change.
    /// @return expired true for each item that was expired by this transaction
    function expireBatch(CallRef[] calldata refs) external returns (bool[] memory expired) {
        uint256 n = refs.length;
        require(n != 0, "POC: empty batch");
        require(n <= MAX_EXPIRE_BATCH, "POC: batch too large");
        expired = new bool[](n);
        for (uint256 i = 0; i < n; ++i) {
            CallRef calldata ref = refs[i];
            Call storage c = _calls[ref.publisher][ref.callId];
            if (c.sealedAt == 0 || c.outcome != Outcome.Open || block.timestamp <= c.revealBy) continue;
            _expire(c, ref.publisher, ref.callId);
            expired[i] = true;
        }
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice The commitment a publisher must seal. Binds chain, contract, publisher, id, resolver, source,
    ///         question, prediction and salt.
    function computeCommitment(
        address publisher,
        bytes32 callId,
        address resolver,
        address source,
        bytes32 questionId,
        uint8 prediction,
        bytes32 salt
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(block.chainid, address(this), publisher, callId, resolver, source, questionId, prediction, salt)
        );
    }

    function getCall(address publisher, bytes32 callId) external view returns (Call memory) {
        return _calls[publisher][callId];
    }

    function scorecard(address publisher) external view returns (Scorecard memory) {
        return _scorecards[publisher];
    }

    function resolverState(address resolver) external view returns (ListState memory) {
        return _resolvers[resolver];
    }

    function sourceState(address resolver, address source) external view returns (ListState memory) {
        return _sources[resolver][source];
    }

    /// @notice True if `resolver` was on the allowlist at time `t`.
    function isResolverAllowedAt(address resolver, uint256 t) public view returns (bool) {
        return _listedAt(_resolvers[resolver], t);
    }

    /// @notice True if `source` was on `resolver`'s source list at time `t` (says nothing about the resolver).
    function isSourceAllowedAt(address resolver, address source, uint256 t) public view returns (bool) {
        return _listedAt(_sources[resolver][source], t);
    }

    /// @notice True if a call sealed at time `t` can be opened against this (resolver, source) pair.
    function isRouteAllowedAt(address resolver, address source, uint256 t) external view returns (bool) {
        return isResolverAllowedAt(resolver, t) && isSourceAllowedAt(resolver, source, t);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _setDefaults(uint32 maxGap, uint16 flatBandBps) internal {
        require(maxGap >= MIN_MAX_GAP && maxGap <= MAX_MAX_GAP, "POC: max gap out of range");
        require(flatBandBps <= MAX_FLAT_BAND_BPS, "POC: flat band too wide");
        defaultMaxGap = maxGap;
        defaultFlatBandBps = flatBandBps;
        emit DefaultsUpdated(maxGap, flatBandBps);
    }

    function _listedAt(ListState memory s, uint256 t) internal pure returns (bool) {
        return s.addedAt != 0 && s.addedAt <= t && (s.retiredAt == 0 || s.retiredAt > t);
    }

    /// @dev The publisher is `msg.sender`, never an argument. Does not touch the scorecard.
    function _seal(
        bytes32 callId,
        bytes32 commitment,
        uint64 horizon,
        uint64 revealBy,
        uint32 maxGap,
        uint16 flatBandBps
    ) internal {
        require(commitment != bytes32(0), "POC: zero commitment");
        Call storage c = _calls[msg.sender][callId];
        require(c.sealedAt == 0, "POC: call exists");
        require(horizon >= MIN_HORIZON && horizon <= MAX_HORIZON, "POC: horizon out of range");

        uint256 target = block.timestamp + horizon;
        require(uint256(revealBy) >= target + maxGap + MIN_REVEAL_WINDOW, "POC: reveal window too short");
        require(uint256(revealBy) <= target + maxGap + MAX_REVEAL_WINDOW, "POC: reveal window too long");

        c.commitment = commitment;
        c.sealedAt = uint64(block.timestamp);
        c.horizon = horizon;
        c.revealBy = revealBy;
        c.maxGap = maxGap;
        c.flatBandBps = flatBandBps;

        emit Sealed(msg.sender, callId, commitment, uint64(block.timestamp), horizon, revealBy, maxGap, flatBandBps);
    }

    /// @dev Checks, in order: call exists, not settled, timing, the opening hashes to the commitment, proof
    ///      size, resolver and source were listed at seal time, then the resolver's verdict.
    ///      `strict` re-raises a resolver revert with its own message; otherwise it becomes a status.
    ///      No state is written unless the status is `Revealed`.
    function _reveal(Opening calldata o, bool strict) internal returns (RevealStatus, Outcome) {
        Call storage c = _calls[o.publisher][o.callId];
        uint256 sealedAt = c.sealedAt;
        if (sealedAt == 0) return (RevealStatus.UnknownCall, Outcome.Open);
        if (c.outcome != Outcome.Open) return (RevealStatus.AlreadySettled, c.outcome);

        uint256 target = sealedAt + c.horizon;
        if (block.timestamp < target) return (RevealStatus.HorizonNotReached, Outcome.Open);
        if (block.timestamp > c.revealBy) return (RevealStatus.WindowClosed, Outcome.Open);
        if (
            computeCommitment(o.publisher, o.callId, o.resolver, o.source, o.questionId, o.prediction, o.salt)
                != c.commitment
        ) return (RevealStatus.WrongOpening, Outcome.Open);
        if (o.proof.length > MAX_PROOF_BYTES) return (RevealStatus.ProofTooLong, Outcome.Open);
        if (!isResolverAllowedAt(o.resolver, sealedAt)) return (RevealStatus.ResolverNotAllowed, Outcome.Open);
        if (!isSourceAllowedAt(o.resolver, o.source, sealedAt)) return (RevealStatus.SourceNotAllowed, Outcome.Open);

        (RevealStatus status, Resolution memory r) = _resolve(c, o, uint64(target), strict);
        if (status != RevealStatus.Revealed) return (status, Outcome.Open);

        Scorecard storage card = _scorecards[o.publisher];
        unchecked {
            if (r.outcome == Outcome.Hit) card.hits++;
            else if (r.outcome == Outcome.Miss) card.misses++;
            else if (r.outcome == Outcome.Flat) card.flats++;
            else card.voids++;
        }

        c.outcome = r.outcome;
        c.voidReason = r.voidReason;
        c.resolver = o.resolver;
        c.prediction = o.prediction;
        c.source = o.source;
        if (o.questionId != bytes32(0)) c.questionId = o.questionId;
        if (r.entryValue != 0 || r.exitValue != 0) {
            c.entryValue = r.entryValue;
            c.exitValue = r.exitValue;
        }

        _emitRevealed(o, r);
        return (RevealStatus.Revealed, r.outcome);
    }

    /// @dev One STATICCALL to the resolver, with the call's seal-time snapshot. The answer is decoded as raw
    ///      words and range-checked here, so a misbehaving resolver cannot write an invalid outcome and
    ///      cannot make a batch revert by returning malformed data.
    function _resolve(Call storage c, Opening calldata o, uint64 target, bool strict)
        internal
        view
        returns (RevealStatus, Resolution memory r)
    {
        IOutcomeResolver.Query memory q = IOutcomeResolver.Query({
            source: o.source,
            questionId: o.questionId,
            prediction: o.prediction,
            sealedAt: c.sealedAt,
            target: target,
            maxGap: c.maxGap,
            flatBandBps: c.flatBandBps
        });
        (bool ok, bytes memory ret) = o.resolver.staticcall(abi.encodeCall(IOutcomeResolver.resolve, (q, o.proof)));
        if (!ok) {
            if (strict) _bubble(ret);
            return (RevealStatus.ResolverReverted, r);
        }
        if (ret.length != 128) return (RevealStatus.BadResolution, r);

        (uint256 rawOutcome, uint256 rawReason, int256 entryValue, int256 exitValue) =
            abi.decode(ret, (uint256, uint256, int256, int256));
        bool isVoid = rawOutcome == uint256(Outcome.Void);
        if (
            rawOutcome < uint256(Outcome.Hit) || rawOutcome > uint256(Outcome.Void) || rawReason > type(uint8).max
                || isVoid != (rawReason != 0) || !_fitsInt128(entryValue) || !_fitsInt128(exitValue)
        ) return (RevealStatus.BadResolution, r);

        // All four words were range-checked above, so none of these casts can truncate.
        r.outcome = Outcome(uint8(rawOutcome));
        r.voidReason = uint8(rawReason);
        r.entryValue = int128(entryValue);
        r.exitValue = int128(exitValue);
        return (RevealStatus.Revealed, r);
    }

    function _fitsInt128(int256 v) internal pure returns (bool) {
        return v >= type(int128).min && v <= type(int128).max;
    }

    function _emitRevealed(Opening calldata o, Resolution memory r) internal {
        emit Revealed(
            o.publisher,
            o.callId,
            o.resolver,
            o.source,
            o.questionId,
            o.prediction,
            r.outcome,
            r.voidReason,
            r.entryValue,
            r.exitValue,
            o.proof
        );
    }

    function _expire(Call storage c, address publisher, bytes32 callId) internal {
        c.outcome = Outcome.Expired;
        Scorecard storage card = _scorecards[publisher];
        unchecked {
            card.misses++;
            card.expiries++;
        }
        emit Expired(publisher, callId, msg.sender);
    }

    /// @dev Re-raise a resolver's revert data unchanged.
    function _bubble(bytes memory revertData) internal pure {
        require(revertData.length != 0, "POC: resolver reverted");
        assembly ("memory-safe") {
            revert(add(revertData, 0x20), mload(revertData))
        }
    }

    function _revertWith(RevealStatus status) internal pure {
        if (status == RevealStatus.UnknownCall) revert("POC: unknown call");
        if (status == RevealStatus.AlreadySettled) revert("POC: already settled");
        if (status == RevealStatus.HorizonNotReached) revert("POC: horizon not reached");
        if (status == RevealStatus.WindowClosed) revert("POC: reveal window closed");
        if (status == RevealStatus.WrongOpening) revert("POC: wrong opening");
        if (status == RevealStatus.ProofTooLong) revert("POC: proof too long");
        if (status == RevealStatus.ResolverNotAllowed) revert("POC: resolver not allowed");
        if (status == RevealStatus.SourceNotAllowed) revert("POC: source not allowed");
        if (status == RevealStatus.ResolverReverted) revert("POC: resolver reverted");
        revert("POC: bad resolution");
    }
}
