// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QBrainLib} from "./QBrainLib.sol";
import {BrainLearner} from "./BrainLearner.sol";
import {Q_SEEN_BIT, _packQ, _unpackQ, pseudoRandom, mixSeed, SCRIPTED_KIND, MAX_SCRIPT_MOVES, MAX_SCRIPT_DUELS, SCRIPT_SEP} from "./QRaceBase.sol";

/// @title BrainStore — the PERMANENT home of every pet brain
/// @notice Rules-modules design (research/rules-modules.md, owner direction
///         2026-09-27): brains must outlive rule changes. This contract owns ALL
///         per-car learned state — tabular Q rows (qTable/qStates), NN weight
///         words + kind + init seed, and the RPS / Lane Blotto duel brains with
///         their shared win/loss/draw record — and is deliberately NOT
///         upgradeable and holds NO game rules. Only authorized WRITERS (the
///         QRaceEngine orchestrator; a future engine version is authorized by
///         the owner with setWriter) can change it; anyone can read it.
///
///         Writers get two kinds of surface:
///           - brain OPERATIONS moved verbatim from QRaceEngine (setBrainKind,
///             resetBrain, setNNBrainWeights, breedBrains, promote*), same
///             selectors, so the engine forwards its calldata unchanged; and
///           - race LEARNING: a race is simulated against a read-only view of
///             this store (the rules module is STATICCALLed); afterwards the
///             engine hands the race image to `learn` (the TD pass runs here,
///             in place, exactly as it ran in the old engine) and commits the
///             module's in-race duel learning with commitDuels.
///
///         EXTENSIBLE HEADS: an MLP brain is trunk + action head, its layout
///         fully described by the head width (QBrainLib.mlpParams(out)). Kinds
///         2/3/4 are built in (out 4/9/10); registerKind appends new widths as
///         DATA (immutable once set) and promoteHeads grows any MLP brain into
///         a wider head — trunk and existing columns byte-exact, new columns 0.
///
///         FUTURE-PROOF LEARNING (research/rules-modules.md §4a/§4b): what is
///         width/rules-specific is the LEARNING RULE (BrainLearner's reward
///         table, image layout and per-width TD kernels trainStepMLP/9/10) and
///         the per-kind brain CODEC (init / breed / weight length). Both are
///         pluggable here without redeploying the store, PERMISSIONLESSLY
///         (owner ruling 2026-09-28, same reason as rules modules: a pet only
///         enters a version's world as a BUD, so experimental learning logic can
///         only ever touch its own world's buds):
///           - setLearner(version, learner): the rules version's AUTHOR
///             (QRaceEngine.rulesAuthor) registers its learner, set-once,
///             codehash-pinned. The learner is PURE/VIEW (ILearner.learn,
///             STATICCALLed by the race runner under LEARNER_GAS_CAP with the
///             race image; it reads current brains through this store's views)
///             and returns a DIFF; applyLearned writes a diff record only to a
///             car of that race that is bound to that version (checked HERE,
///             against the engine's binding) and is not scripted — never a
///             v1/core brain, never another version's. v1 (and any version
///             without a learner) keeps the linked BrainLearner, the protocol's
///             own code, on the trusted in-place path (byte-exact, cheaper);
///           - registerKind(kind, out) + setKindOps(kind, ops): anyone may
///             register a free kind id (>= 5) and, as its registrant, its codec
///             (set-once, codehash-pinned). The codec is PURE/VIEW
///             (IBrainKindOps.init / breed, STATICCALLed under KIND_GAS_CAP)
///             and returns the target car's new nnW words; setBrainKind /
///             resetBrain / breedBrains / setNNBrainWeights work for it — but
///             only on cars bound to a rules version >= 2 (never a core brain);
///           - Brains.ext: an extension word store per car for kinds whose
///             state does not fit nnW, readable by rules modules (extWord),
///             written only through a learner diff.
///         Nothing registered by a third party ever runs with this store's
///         write power (no DELEGATECALL); the store owner keeps only setWriter.

/// The learner of a rules version >= 2 (BrainStore.setLearner). STATICCALLed by
/// the race runner (QRaceBase.imgLearn) after every TRAINING race of that
/// version, with calldata = learn.selector | this BrainStore | simPtr | len |
/// race memory image (the QRaceBase image handoff: imgReceive / imgSim). It
/// reads current brains through the store's views (qWord / getNNBrain /
/// extWord; NN weights are also in the image as Car.model) and returns a flat
/// DIFF of 3-word records [carId, tag << 248 | key, value]:
///   tag 1 (DIFF_Q)   key = state hash (uint32), value = the packed int8[4]
///                    Q row (bits 0..31; the store sets the seen bit and pushes
///                    qStates at first sight, as the in-place learner does);
///   tag 2 (DIFF_NN)  key = nnW word index (< the car's current length);
///   tag 3 (DIFF_EXT) key = extension key.
/// Records are applied in order; a record for a car that is not in the race,
/// not bound to the version or scripted — or with an unknown tag / out-of-range
/// key — is skipped (never applied).
interface ILearner {
    function learn(address store, uint256 simPtr, uint256 len) external view returns (uint256[] memory diff);
}

/// The codec of a registered brain kind (>= 5, BrainStore.setKindOps),
/// STATICCALLed with this store's address (read parents via getNNBrain): `init`
/// returns car's deterministic initial nnW words from `seed` (setBrainKind /
/// resetBrain); `breed` returns child's words from two same-kind parents
/// (budding, frozen clones: mutatePct 0 must be an exact copy).
interface IBrainKindOps {
    function init(address store, uint256 carId, uint8 kind, uint32 seed) external view returns (uint256[] memory words);
    function breed(address store, uint256 parentA, uint256 parentB, uint256 childId, uint8 kind, uint32 seed, uint8 mutatePct)
        external
        view
        returns (uint256[] memory words);
}

/// What the store reads from its binder (the QRaceEngine that created it):
/// the per-car rules binding and the rules registry's authors.
interface IRulesBinding {
    function carRules(uint256 carId) external view returns (uint16);
    function rulesAuthor(uint16 version) external view returns (address);
}

contract BrainStore {
    error NotOwner();
    error NotWriter();
    error KindTaken(uint8 kind);
    error ScriptedCar(uint256 carId);
    error BadScript();
    error LearnerSet(uint16 version);
    error KindOpsSet(uint8 kind);
    error NoKindOps(uint8 kind);
    error NoCode(address impl);
    error NotRulesAuthor(uint16 version);
    error NotKindAuthor(uint8 kind);
    error CodeChanged(address impl);
    error KindOpsFailed(uint8 kind);
    error CoreBrain(uint256 carId);

    /// Gas cap of one kind-codec call (a hostile codec only fails its own
    /// kind's buds) and the bound on what it may return / how many words a
    /// kind may hold.
    uint256 public constant KIND_GAS_CAP = 10_000_000;
    uint256 public constant MAX_KIND_WORDS = 1024;
    uint256 internal constant DIFF_Q = 1;
    uint256 internal constant DIFF_NN = 2;
    uint256 internal constant DIFF_EXT = 3;

    /// The engine that created this store: source of the rules binding
    /// (carRules) and of rules authorship (rulesAuthor).
    IRulesBinding public immutable binder;

    address public owner;
    mapping(address => bool) public writers;

    // ---- brain state (moved from QRaceEngine; types unchanged) -------------
    /// Grouped in ONE struct so the linked learner library (BrainLearner,
    /// DELEGATECALLed by learn) takes it as a single storage reference.
    struct Brains {
        /// Lever 2 packed Q word per (carId, stateHash): bytes 0..3 = int8
        /// Q[4], bit 32 = seen (QRaceBase _packQ/_unpackQ).
        mapping(uint256 => mapping(uint32 => uint256)) qTable;
        /// RPS duel brain: state 0..2 = opponent's last throw, 3 = none.
        mapping(uint256 => mapping(uint8 => int8[3])) rpsQ;
        mapping(uint256 => uint32) rpsWins;
        mapping(uint256 => uint32) rpsLosses;
        mapping(uint256 => uint32) rpsDraws;
        /// D17 Lane Blotto brain: state 0..7 = opponent's last split, 8 = first.
        mapping(uint256 => mapping(uint8 => int8[8])) blotQ;
        mapping(uint256 => uint32[]) qStates;
        /// 0 = tabular, 1 = linear, 2/3/4 = MLP with a 4/9/10-wide head, 5+ =
        /// registered head widths (kindOut).
        mapping(uint256 => uint8) brainKind;
        mapping(uint256 => uint256[]) nnW;
        mapping(uint256 => uint32) nnSeed; // init seed, reused by resetBrain
        /// SCRIPTED kind (brainKind == SCRIPTED_KIND): the immutable per-tick
        /// action script, one action byte per tick.
        mapping(uint256 => bytes) script;
        /// EXTENSION store for future brain kinds (carId => key => word): state
        /// a registered kind cannot keep in nnW. Written only by a registered
        /// learner / kind codec (DELEGATECALL); read by anyone (extWord).
        mapping(uint256 => mapping(uint256 => uint256)) ext;
    }
    Brains internal b;

    function rpsWins(uint256 carId) external view returns (uint32) { return b.rpsWins[carId]; }
    function rpsLosses(uint256 carId) external view returns (uint32) { return b.rpsLosses[carId]; }
    function rpsDraws(uint256 carId) external view returns (uint32) { return b.rpsDraws[carId]; }
    function brainKind(uint256 carId) public view returns (uint8) { return b.brainKind[carId]; }

    /// Head width of a REGISTERED (kind >= 5) MLP kind; 0 = unregistered.
    mapping(uint8 => uint8) public kindOut;
    /// The learner of races run under rules `version` (>= 2); 0 = the linked
    /// BrainLearner (always v1's). Registered by the version's author,
    /// set-once, codehash pinned (learnerHash).
    mapping(uint16 => address) public learnerOf;
    mapping(uint16 => bytes32) public learnerHash;
    /// The brain codec of a REGISTERED kind (>= 5); registered by the kind's
    /// registrant (kindAuthor), set-once, codehash pinned (kindOpsHash).
    mapping(uint8 => address) public kindOps;
    mapping(uint8 => bytes32) public kindOpsHash;
    mapping(uint8 => address) public kindAuthor;

    event WriterSet(address indexed writer, bool ok);
    event KindRegistered(uint8 indexed kind, uint8 out);
    event LearnerRegistered(uint16 indexed version, address learner);
    event KindOpsRegistered(uint8 indexed kind, address ops);

    constructor(address owner_, address writer_) {
        owner = owner_;
        binder = IRulesBinding(writer_);
        writers[writer_] = true;
        emit WriterSet(writer_, true);
    }

    function setWriter(address w, bool ok) external {
        if (msg.sender != owner) revert NotOwner();
        writers[w] = ok;
        emit WriterSet(w, ok);
    }

    /// Head width of an MLP kind (2/3/4 built in, 5+ registered); 0 if none.
    function headOut(uint8 kind) public view returns (uint256) {
        if (kind == 2) return 4;
        if (kind == 3) return 9;
        if (kind == 4) return 10;
        return kindOut[kind];
    }

    /// Append a new MLP head width as data — PERMISSIONLESS: anyone may claim
    /// a free kind id (>= 5, not SCRIPTED_KIND) and becomes its registrant
    /// (the only address that may set its codec). Immutable once registered,
    /// so a brain promoted into it can never be reinterpreted.
    function registerKind(uint8 kind, uint8 out) external {
        if (kind < 5 || kind == SCRIPTED_KIND || kindOut[kind] != 0) revert KindTaken(kind);
        require(out > 10, "out");
        kindOut[kind] = out;
        kindAuthor[kind] = msg.sender;
        emit KindRegistered(kind, out);
    }

    /// Register the learner of rules `version` (>= 2) — PERMISSIONLESS for the
    /// version's author (QRaceEngine.rulesAuthor: whoever registered the rules
    /// module; so nobody can front-run the slot). Set-once and codehash-pinned:
    /// a brain bound to that version is only ever trained by exactly this code.
    function setLearner(uint16 version, address learner) external {
        if (version < 2 || learnerOf[version] != address(0)) revert LearnerSet(version);
        if (binder.rulesAuthor(version) != msg.sender) revert NotRulesAuthor(version);
        if (learner.code.length == 0) revert NoCode(learner);
        learnerOf[version] = learner;
        learnerHash[version] = learner.codehash;
        emit LearnerRegistered(version, learner);
    }

    /// The learner the runner must STATICCALL for a training race of
    /// `version` (0 = the linked BrainLearner). Reverts if its code changed.
    function learnerFor(uint16 version) external view returns (address l) {
        l = learnerOf[version];
        if (l != address(0) && l.codehash != learnerHash[version]) revert CodeChanged(l);
    }

    /// Register the codec of a registered kind (>= 5): its registrant only.
    /// Set-once, codehash-pinned.
    function setKindOps(uint8 kind, address ops) external {
        if (kindOut[kind] == 0 || kindOps[kind] != address(0)) revert KindOpsSet(kind);
        if (kindAuthor[kind] != msg.sender) revert NotKindAuthor(kind);
        if (ops.code.length == 0) revert NoCode(ops);
        kindOps[kind] = ops;
        kindOpsHash[kind] = ops.codehash;
        emit KindOpsRegistered(kind, ops);
    }

    /// Extension word of a car (future brain kinds; 0 if unused).
    function extWord(uint256 carId, uint256 key) external view returns (uint256) {
        return b.ext[carId][key];
    }

    /// Run a registered kind's codec (STATICCALL, gas-capped, bounded
    /// returndata) and store the words it returns as `carId`'s brain. Only a
    /// car bound to a rules version >= 2 can hold a third-party kind.
    function _kindOp(uint8 kind, uint256 carId, bytes memory data) internal {
        address ops = kindOps[kind];
        if (ops == address(0)) revert NoKindOps(kind);
        if (ops.codehash != kindOpsHash[kind]) revert CodeChanged(ops);
        if (binder.carRules(carId) < 2) revert CoreBrain(carId);
        bool ok;
        uint256 n;
        uint256 g = gasleft();
        if (g > KIND_GAS_CAP) g = KIND_GAS_CAP;
        assembly ("memory-safe") {
            ok := staticcall(g, ops, add(data, 0x20), mload(data), 0, 0)
            n := returndatasize()
        }
        if (!ok || n > 0x40 + 0x20 * MAX_KIND_WORDS) revert KindOpsFailed(kind);
        bytes memory ret = new bytes(n);
        assembly ("memory-safe") { returndatacopy(add(ret, 0x20), 0, n) }
        uint256[] memory words = abi.decode(ret, (uint256[]));
        if (words.length == 0 || words.length > MAX_KIND_WORDS) revert KindOpsFailed(kind);
        uint256[] storage w = b.nnW[carId];
        while (w.length > words.length) w.pop();
        while (w.length < words.length) w.push(0);
        for (uint256 i; i < words.length; i++) w[i] = words[i];
    }

    // =================================================== SCRIPTED brain kind
    /// Register a SCRIPTED car (research/rules-modules.md §6 — the first brain
    /// mod): its policy is `script` = MOVES, one action byte per tick (0-3 move,
    /// 4-7 move+fire, 8 jump, 9 dodge — legality is track/rules dependent,
    /// checked by QRaceEngine.validateScript), optionally followed by 0xFF and
    /// a DUEL stream: one choice byte (0-7; used mod 3 in RPS, mod 8 in Lane
    /// Blotto) per duel round the car plays, in order. The car must be fresh; the script is
    /// immutable; brainKind reports SCRIPTED_KIND; it never trains and its duel
    /// record never changes (the engine never commits it). The id domain is the
    /// registering caller's (e.g. InvertedGhost's keccak "IG.ghost" ids).
    function registerScriptedCar(uint256 carId, bytes calldata script) external {
        if (!writers[msg.sender]) revert NotWriter();
        if (!_fresh(carId)) revert ScriptedCar(carId);
        uint256 m; // moves = bytes before the first 0xFF
        while (m < script.length && uint8(script[m]) != SCRIPT_SEP) {
            if (uint8(script[m]) > 9) revert BadScript();
            m++;
        }
        if (m == 0 || m > MAX_SCRIPT_MOVES) revert BadScript();
        if (m < script.length) {
            if (script.length - m - 1 > MAX_SCRIPT_DUELS) revert BadScript();
            for (uint256 i = m + 1; i < script.length; i++) if (uint8(script[i]) > 7) revert BadScript();
        }
        b.brainKind[carId] = SCRIPTED_KIND;
        b.script[carId] = script;
    }

    function scriptOf(uint256 carId) external view returns (bytes memory) {
        return b.script[carId];
    }

    /// brain ops never touch a scripted car (no reset/re-kind/clone/promote/breed)
    function _notScripted(uint256 carId) internal view {
        if (b.brainKind[carId] == SCRIPTED_KIND) revert ScriptedCar(carId);
    }

    // ================================================================ race I/O
    /// A car with NO brain state at all (never trained, never kind-set, never
    /// duelled) — the only kind of car QRaceEngine.bindRules may bind to a
    /// non-default rules version.
    function isFresh(uint256 carId) external view returns (bool) {
        return _fresh(carId);
    }

    function _fresh(uint256 carId) internal view returns (bool) {
        return b.brainKind[carId] == 0 && b.qStates[carId].length == 0 && b.nnW[carId].length == 0
            && b.rpsWins[carId] == 0 && b.rpsLosses[carId] == 0 && b.rpsDraws[carId] == 0;
    }

    /// The packed Q word (value + seen bit) — the rules module's tabular read.
    function qWord(uint256 carId, uint32 hash) external view returns (uint256) {
        return b.qTable[carId][hash];
    }

    /// Both duel brains of a car, packed: rps = 4 states x 3 int8 (state s at
    /// bits s*24, throw k at +k*8); blot[w] = states 3w..3w+2 x 8 int8 (state
    /// 3w+r at bits r*64, split k at +k*8).
    function duelBrain(uint256 carId) external view returns (uint256 rps, uint256[3] memory blot) {
        for (uint8 s; s < 4; s++) {
            int8[3] memory q = b.rpsQ[carId][s];
            for (uint256 k; k < 3; k++) rps |= uint256(uint8(q[k])) << (s * 24 + k * 8);
        }
        for (uint8 s; s < 9; s++) {
            int8[8] memory q = b.blotQ[carId][s];
            for (uint256 k; k < 8; k++) blot[s / 3] |= uint256(uint8(q[k])) << ((s % 3) * 64 + k * 8);
        }
    }



    /// Duel write-back: per touched car, the dirty duel-brain rows (packed as
    /// in duelBrain) and the win/loss/draw deltas. Flat layout, 8 words/entry:
    /// [id, dirty (bits 0-3 rps states, 8-16 blot states), rps, blot0, blot1,
    ///  blot2, wins|losses<<32|draws<<64 (deltas)] — see QRulesV1Duel.
    function commitDuels(uint256[] calldata ov) external {
        if (!writers[msg.sender]) revert NotWriter();
        for (uint256 e; e + 7 <= ov.length; e += 7) {
            uint256 id = ov[e];
            uint256 dirty = ov[e + 1];
            for (uint8 s; s < 4; s++) {
                if ((dirty >> s) & 1 == 0) continue;
                int8[3] memory q;
                for (uint256 k; k < 3; k++) q[k] = int8(uint8(ov[e + 2] >> (s * 24 + k * 8)));
                b.rpsQ[id][s] = q;
            }
            for (uint8 s; s < 9; s++) {
                if ((dirty >> (8 + s)) & 1 == 0) continue;
                int8[8] memory q;
                for (uint256 k; k < 8; k++) q[k] = int8(uint8(ov[e + 3 + s / 3] >> ((s % 3) * 64 + k * 8)));
                b.blotQ[id][s] = q;
            }
            uint256 c = ov[e + 6];
            if (uint32(c) != 0) b.rpsWins[id] += uint32(c);
            if (uint32(c >> 32) != 0) b.rpsLosses[id] += uint32(c >> 32);
            if (uint32(c >> 64) != 0) b.rpsDraws[id] += uint32(c >> 64);
        }
    }

    /// The TD learning pass of a training race under the PROTOCOL's learner,
    /// run IN THIS CONTRACT'S CONTEXT (the old in-place applyQUpdates
    /// semantics: SLOAD/SSTORE on the rows, qStates pushed at first sight).
    /// calldata = selector | rules version | simPtr | len | race memory image
    /// (QRaceBase imgSend). The linked BrainLearner — v1's learner, and the
    /// fallback of any version without a registered one — is DELEGATECALLed
    /// with the same bytes (selector and first word replaced by its entry +
    /// this store's Brains slot). Only cars the engine marked writable
    /// (Sim.writable: bound to the race's rules version) are trained.
    /// Third-party learners never come here: see applyLearned.
    function learn(uint256, uint256) external {
        if (!writers[msg.sender]) revert NotWriter();
        address lib = address(BrainLearner);
        bytes4 sel = BrainLearner.train.selector;
        uint256 slot;
        assembly ("memory-safe") { slot := b.slot }
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            mstore(p, or(and(mload(p), not(shl(224, 0xffffffff))), sel))
            mstore(add(p, 0x04), slot)
            if iszero(delegatecall(gas(), lib, p, calldatasize(), 0, 0)) {
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
        }
    }

    /// Apply a registered learner's DIFF (ILearner) for a training race of
    /// rules `version`. `ids` = the race's writable car ids (the runner's,
    /// from the caller's carIds — never from the image). SAFE BY CONSTRUCTION:
    /// a record is applied only if its car is in `ids`, is bound to `version`
    /// in the binder (checked here, not trusted from the writer) and is not
    /// scripted; anything else — a v1/core brain, another version's brain, a
    /// car outside the race, an unknown tag, an out-of-range NN index — is
    /// skipped.
    function applyLearned(uint16 version, uint256[] calldata ids, uint256[] calldata diff) external {
        if (!writers[msg.sender]) revert NotWriter();
        uint256 n = ids.length;
        bool[] memory ok = new bool[](n);
        for (uint256 i; i < n; i++) {
            uint256 id = ids[i];
            ok[i] = version >= 2 && binder.carRules(id) == version && b.brainKind[id] != SCRIPTED_KIND;
        }
        for (uint256 e; e + 3 <= diff.length; e += 3) {
            uint256 id = diff[e];
            bool w;
            for (uint256 i; i < n; i++) {
                if (ids[i] == id) { w = ok[i]; break; }
            }
            if (!w) continue;
            uint256 tag = diff[e + 1] >> 248;
            uint256 key = diff[e + 1] & ((1 << 248) - 1);
            uint256 val = diff[e + 2];
            if (tag == DIFF_Q) {
                if (key > type(uint32).max) continue;
                uint32 h = uint32(key);
                if (b.qTable[id][h] & Q_SEEN_BIT == 0) b.qStates[id].push(h);
                b.qTable[id][h] = (val & 0xFFFFFFFF) | Q_SEEN_BIT;
            } else if (tag == DIFF_NN) {
                uint256[] storage nw = b.nnW[id];
                if (key < nw.length) nw[key] = val;
            } else if (tag == DIFF_EXT) {
                b.ext[id][key] = val;
            }
        }
    }

    // ============================================= generic head PROMOTE (data)
    /// Grow parent's MLP brain into child as `toKind` (any wider registered or
    /// built-in head): trunk + existing columns byte-exact, new columns 0.
    /// promoteBrain (2->3) and promoteToDodge (3->4) are exactly this.
    function promoteHeads(uint256 parentId, uint256 childId, uint8 toKind, uint32 seed) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(parentId);
        _notScripted(childId);
        _promote(parentId, childId, toKind, seed);
    }

    function _promote(uint256 parentId, uint256 childId, uint8 toKind, uint32 seed) internal {
        uint8 fromKind = b.brainKind[parentId];
        uint256 fromOut = headOut(fromKind);
        uint256 toOut = headOut(toKind);
        require(fromOut != 0 && toOut > fromOut, "parent kind");
        int256[] memory dst = QBrainLib.promoteHeads(_loadAny(parentId, fromKind, fromOut), fromOut, toOut);
        // wipe the child's prior tabular rows, if any
        uint32[] storage cst = b.qStates[childId];
        for (uint256 i; i < cst.length; i++) delete b.qTable[childId][cst[i]];
        delete b.qStates[childId];
        b.brainKind[childId] = toKind;
        b.nnSeed[childId] = seed;
        if (toKind <= 4) {
            QBrainLib.initModel(b.nnW[childId], toKind, seed); // size the storage array
            QBrainLib.flush(b.nnW[childId], dst, toKind);      // overwrite with the promoted weights
        } else {
            _storeAny(b.nnW[childId], dst, toOut);
        }
    }

    /// load for built-in kinds; generic int16-lane unpack for registered ones
    function _loadAny(uint256 id, uint8 kind, uint256 out) internal view returns (int256[] memory m) {
        if (kind <= 4) return QBrainLib.load(b.nnW[id], kind);
        uint256 nParams = QBrainLib.mlpParams(out);
        uint256[] storage w = b.nnW[id];
        require(w.length == (nParams + 15) / 16, "brain uninit");
        m = new int256[](nParams);
        for (uint256 i; i < nParams; i++) m[i] = int256(int16(uint16(w[i / 16] >> ((i % 16) * 16))));
    }

    /// generic int16-lane pack (clamped, as flush) for registered kinds
    function _storeAny(uint256[] storage w, int256[] memory m, uint256 out) internal {
        uint256 nParams = QBrainLib.mlpParams(out);
        uint256 nWords = (nParams + 15) / 16;
        while (w.length > nWords) w.pop();
        while (w.length < nWords) w.push(0);
        for (uint256 i; i < nWords; i++) {
            uint256 word;
            for (uint256 k; k < 16 && i * 16 + k < nParams; k++) {
                int256 v = m[i * 16 + k];
                if (v > 32767) v = 32767;
                if (v < -32768) v = -32768;
                word |= uint256(uint16(int16(v))) << (k * 16);
            }
            w[i] = word;
        }
    }

    // ============================== brain ops + views (moved from QRaceEngine)
    /// Read a car's RPS brain for the UI: 4 states x 3 throws, plus its record.
    function getRpsBrain(uint256 carId)
        external view
        returns (int8[3][4] memory table, uint32 wins, uint32 losses, uint32 draws)
    {
        for (uint8 k; k < 4; k++) table[k] = b.rpsQ[carId][k];
        return (table, b.rpsWins[carId], b.rpsLosses[carId], b.rpsDraws[carId]);
    }

    /// D17: read a car's Lane Blotto brain: 9 states x 8 splits, plus the
    /// shared duel record.
    function getBlotBrain(uint256 carId)
        external view
        returns (int8[8][9] memory table, uint32 wins, uint32 losses, uint32 draws)
    {
        for (uint8 k; k < 9; k++) table[k] = b.blotQ[carId][k];
        return (table, b.rpsWins[carId], b.rpsLosses[carId], b.rpsDraws[carId]);
    }

    /// Port of the Rust `ResetQ { car_id }` handler (contract.rs:282-296):
    /// wipe a car's learned Q-table. Bounded by MAX_POSSIBLE_STATES (625).
    function resetBrain(uint256 carId) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(carId);
        uint8 k = b.brainKind[carId];
        if (k != 0) {
            // NN brain: reset = deterministic re-init from the stored seed
            if (k > 4) _kindOp(k, carId, abi.encodeCall(IBrainKindOps.init, (address(this), carId, k, b.nnSeed[carId])));
            else QBrainLib.initModel(b.nnW[carId], k, b.nnSeed[carId]);
            return;
        }
        uint32[] storage states = b.qStates[carId];
        for (uint256 i; i < states.length; i++) {
            delete b.qTable[carId][states[i]]; // clears value + seen bit (Lever 2)
        }
        delete b.qStates[carId];
    }

    /// v1 NN brains: switch a car's Q-function representation. Any change
    /// wipes learned state — tabular rows are cleared, and entering kind 1/2
    /// initializes fresh small-random weights from `seed` (stored so
    /// resetBrain can re-derive them deterministically).
    function setBrainKind(uint256 carId, uint8 kind, uint32 seed) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(carId);
        require(kind <= 4 || kindOps[kind] != address(0), "kind");
        uint32[] storage states = b.qStates[carId];
        for (uint256 i; i < states.length; i++) {
            delete b.qTable[carId][states[i]];
        }
        delete b.qStates[carId];
        b.brainKind[carId] = kind;
        if (kind == 0) {
            delete b.nnW[carId];
            delete b.nnSeed[carId];
            return;
        }
        b.nnSeed[carId] = seed;
        if (kind > 4) _kindOp(kind, carId, abi.encodeCall(IBrainKindOps.init, (address(this), carId, kind, seed)));
        else QBrainLib.initModel(b.nnW[carId], kind, seed);
    }

    /// NN twin of getBrain: packed weight words for UI policy rendering
    /// (client runs the forward pass per cell to draw a heatmap).
    function getNNBrain(uint256 carId) external view returns (uint8 kind, uint256[] memory words) {
        kind = b.brainKind[carId];
        words = b.nnW[carId];
    }

    /// Import packed weight words into an NN brain (brain tooling + tests).
    /// The car must already be its target kind (call setBrainKind first) and
    /// `words` must be exactly that kind's packed length. Mirrors getNNBrain on
    /// the write side; never touched by the race path.
    function setNNBrainWeights(uint256 carId, uint256[] calldata words) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(carId);
        uint8 kind = b.brainKind[carId];
        require(kind != 0, "not nn");
        uint256 nWords;
        if (kind > 4) nWords = b.nnW[carId].length; // sized by the kind's codec init
        else (, nWords) = QBrainLib.paramsOf(kind);
        require(words.length == nWords, "len");
        uint256[] storage w = b.nnW[carId];
        while (w.length > nWords) w.pop();
        while (w.length < nWords) w.push(0);
        for (uint256 i; i < nWords; i++) w[i] = words[i];
    }

    /// PROMOTE (research/p3-staging.md S2): grow a converged kind-2 movement
    /// brain into a kind-3 (strafe-fire/JUMP) bud. The parent's features (W1) and
    /// all four movement columns are frozen into the child BY CONSTRUCTION — only
    /// the five new action columns ever train, gated by cfg.nnTrainMask (0x0F0
    /// for the W3 strafe-fire columns 4-7, 0x100 for W4 JUMP column 8). Movement
    /// argmax is preserved EXACTLY.
    /// Parent must be kind 2; caller-gated like breedBrains. The child's prior
    /// brain (tabular or NN) is wiped. `seed` is stored for resetBrain re-init.
    function promoteBrain(uint256 parentId, uint256 childId, uint32 seed) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(parentId);
        _notScripted(childId);
        require(b.brainKind[parentId] == 2, "parent kind");
        int256[] memory dst = QBrainLib.promote(QBrainLib.load(b.nnW[parentId], 2));
        // wipe the child's prior tabular rows, if any
        uint32[] storage cst = b.qStates[childId];
        for (uint256 i; i < cst.length; i++) delete b.qTable[childId][cst[i]];
        delete b.qStates[childId];
        b.brainKind[childId] = 3;
        b.nnSeed[childId] = seed;
        QBrainLib.initModel(b.nnW[childId], 3, seed); // size the storage array to 80 words
        QBrainLib.flush(b.nnW[childId], dst, 3);      // overwrite with the promoted weights
    }

    /// PROMOTE3->4 (S-DM2, research/deathmatch.md #45): grow a converged kind-3
    /// shooter into a kind-4 (DODGE-capable) bud. Every kind-3 feature (W1) and
    /// all nine action columns are frozen into the child BY CONSTRUCTION — only
    /// the new DODGE column 9 ever trains, gated by cfg.nnTrainMask (0x200). Every
    /// kind-3 argmax (movement, fire, jump) is preserved EXACTLY. Parent must be
    /// kind 3; caller-gated like promoteBrain. The child's prior brain is wiped.
    function promoteToDodge(uint256 parentId, uint256 childId, uint32 seed) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(parentId);
        _notScripted(childId);
        require(b.brainKind[parentId] == 3, "parent kind");
        int256[] memory dst = QBrainLib.promote3to4(QBrainLib.load(b.nnW[parentId], 3));
        uint32[] storage cst = b.qStates[childId];
        for (uint256 i; i < cst.length; i++) delete b.qTable[childId][cst[i]];
        delete b.qStates[childId];
        b.brainKind[childId] = 4;
        b.nnSeed[childId] = seed;
        QBrainLib.initModel(b.nnW[childId], 4, seed); // size the storage array to 84 words
        QBrainLib.flush(b.nnW[childId], dst, 4);      // overwrite with the promoted weights
    }

    /// On-chain forward pass for one observation — the NN brain-viewer read
    /// path (policy heatmaps) and the research harness's probe.
    function nnQRow(uint256 carId, uint32 hash) external view returns (int8[4] memory) {
        uint8 kind = b.brainKind[carId];
        require(kind == 1 || kind == 2, "use nnQRow9"); // kind 3 has a 9-wide row
        int256[] memory m = QBrainLib.load(b.nnW[carId], kind);
        uint256[] memory active = QBrainLib.activeFromHash(hash);
        int256[4] memory qu;
        if (kind == 1) {
            qu = QBrainLib.forwardLinear(m, active);
        } else {
            int256[16] memory hh;
            QBrainLib.forwardMLP(m, active, qu, hh);
        }
        return QBrainLib.toQRow(qu, kind);
    }

    /// kind-3 twin of nnQRow: the 9-action Q row (movement + strafe-fire + JUMP)
    /// for one observation — brain-viewer read path and the S2 kernel probe.
    /// A pure REPRESENTATION view: quantized over all 9 columns (full legal
    /// mask). In-race selection additionally applies legalMask9, which this
    /// position-free view cannot compute.
    function nnQRow9(uint256 carId, uint32 hash) external view returns (int8[9] memory) {
        require(b.brainKind[carId] == 3, "not kind3");
        int256[] memory m = QBrainLib.load(b.nnW[carId], 3);
        uint256[] memory active = QBrainLib.activeFromHash(hash);
        int256[9] memory qu;
        int256[16] memory hh;
        QBrainLib.forwardMLP9(m, active, qu, hh);
        return QBrainLib.toQRow9(qu, 0x1FF);
    }

    /// kind-4 twin of nnQRow9: the 10-action Q row (movement + strafe-fire + JUMP
    /// + DODGE) for one observation. Representation view, quantized over all 10.
    function nnQRow10(uint256 carId, uint32 hash) external view returns (int8[10] memory) {
        require(b.brainKind[carId] == 4, "not kind4");
        int256[] memory m = QBrainLib.load(b.nnW[carId], 4);
        uint256[] memory active = QBrainLib.activeFromHash(hash);
        int256[10] memory qu;
        int256[16] memory hh;
        QBrainLib.forwardMLP10(m, active, qu, hh);
        return QBrainLib.toQRow10(qu, 0x3FF);
    }

    /// Breed a child brain from two parents — the Ghost-pack "molt" primitive,
    /// later reusable for player pet breeding. Crossover: for every state either
    /// parent knows, the child takes one parent's Q-row (seeded coin flip; rows
    /// known to only one parent are inherited from that parent). Mutation: 15%
    /// of rows get one action nudged by up to ±10 (mutatePct=15 normally;
    /// 0 = exact clone, used when a probation-failed child falls back to a
    /// copy of the champion).
    /// Constants are MEASURED, not guessed (demo/analysis/breed.js + molt.js):
    /// 28/28 children of converged parents stayed converged at 15% mutation,
    /// but 17-25% of children in the evolving-pack setting are broken — so
    /// callers MUST probation-test the child before fielding it.
    /// The child's previous brain is wiped first.
    /// @param inheritPct fraction of eligible rows the child KEEPS, in percent
    ///        (100 = inherit every row = legacy behavior; e.g. 40 = each row is
    ///        kept with p=0.4). The keep-roll is seeded per row exactly like the
    ///        mutation roll, so breeding stays deterministic in (parents, seed).
    ///        A partial inheritance is the "young-brain discount": the child
    ///        starts from a THINNER version of the parents' union and must train
    ///        the gaps in (see Breeding.sol / docs/BREEDING-DESIGN.md).
    function breedBrains(uint256 parentA, uint256 parentB, uint256 childId, uint32 seed, uint8 mutatePct, uint8 inheritPct) external {
        if (!writers[msg.sender]) revert NotWriter();
        _notScripted(parentA);
        _notScripted(parentB);
        _notScripted(childId);
        // DUEL brains are inherited too (owner ruling 2026-09-28), BEFORE the
        // movement brain (whose NN branches return early) — see _inheritDuel.
        _inheritDuel(parentA, parentB, childId, seed, mutatePct, inheritPct);
        {
            // NN brains breed unit-granular (whole hidden neurons / input
            // columns), never by Q-row — weight-space row crossover is
            // meaningless under permutation symmetry. All three cars must
            // share one kind; inheritPct (young-brain row discount) has no
            // weight analogue and is ignored for NN kinds in v1.
            uint8 ka = b.brainKind[parentA];
            if (ka != 0 || b.brainKind[parentB] != 0) {
                require(ka == b.brainKind[parentB] && ka == b.brainKind[childId], "brain kind mismatch");
                if (ka > 4) {
                    _kindOp(ka, childId, abi.encodeCall(IBrainKindOps.breed, (address(this), parentA, parentB, childId, ka, seed, mutatePct)));
                    return;
                }
                int256[] memory child = QBrainLib.breed(
                    QBrainLib.load(b.nnW[parentA], ka), QBrainLib.load(b.nnW[parentB], ka), ka, seed, mutatePct
                );
                QBrainLib.flush(b.nnW[childId], child, ka);
                return;
            }
            require(b.brainKind[childId] == 0, "brain kind mismatch");
        }
        // wipe the child
        uint32[] storage cst = b.qStates[childId];
        for (uint256 i; i < cst.length; i++) {
            delete b.qTable[childId][cst[i]]; // clears value + seen bit (Lever 2)
        }
        delete b.qStates[childId];

        _inheritRows(parentA, parentB, childId, seed, true, mutatePct, inheritPct);   // A's states (coin-flip vs B)
        _inheritRows(parentB, parentA, childId, seed, false, mutatePct, inheritPct);  // B-only states
    }

    /// DUEL-brain inheritance (owner ruling 2026-09-28: "buds and clones copy
    /// duel brains too"). Every one of the 13 duel rows — RPS states 0..3
    /// (row r = s) and Lane Blotto states 0..8 (row r = 4 + s) — is ASSIGNED
    /// to the child (so the child's previous duel brain is overwritten):
    ///   crossover: row r from parentA or parentB by a seeded coin
    ///              (pseudoRandom(mixSeed(seed ^ 0xD0E1, r), 2): 0 = A, 1 = B)
    ///              — the movement brain's per-state rule, applied per duel
    ///              state (both parents always "know" every duel state);
    ///   mutation:  as the movement brain — with p = mutatePct%, one action of
    ///              the row nudged by -10..+10, clamped to int8
    ///              (ms = mixSeed(seed ^ 0xD0E2, r): roll ms % 100, action
    ///              (ms >> 8) % n, delta (ms >> 16) % 21 - 10);
    ///   young-brain row discount (owner ruling 2026-09-29): as the movement
    ///              brain — row r is KEPT with p = inheritPct/100
    ///              (pseudoRandom(mixSeed(seed ^ 0xD0E3, r), 100) < inheritPct,
    ///              a distinct salt); a DROPPED row is reset to BLANK (all
    ///              zero) and never mutated. Applied for every brain kind (duel
    ///              brains are tabular even under an NN movement brain).
    /// So an exact clone (parentA == parentB, mutatePct 0, inheritPct 100)
    /// copies both duel brains byte-exact. The win/loss/draw RECORD is not
    /// inherited (it is the car's own history). Mirrored in demo/engine.js ENGINE.chain.breedBrains.
    function _inheritDuel(uint256 pa, uint256 pb, uint256 child, uint32 seed, uint8 mutatePct, uint8 inheritPct) internal {
        for (uint8 r; r < 13; r++) {
            uint256 src = pseudoRandom(mixSeed(seed ^ 0xD0E1, r), 2) == 0 ? pa : pb;
            uint32 ms = mixSeed(seed ^ 0xD0E2, r);
            // a duel row is ONE storage word (int8[3] / int8[8], element k at
            // byte k): copy it raw
            uint256 ss;
            uint256 cs;
            uint32 n = 3;
            if (r < 4) {
                int8[3] storage x = b.rpsQ[src][r];
                int8[3] storage y = b.rpsQ[child][r];
                assembly ("memory-safe") { ss := x.slot cs := y.slot }
            } else {
                int8[8] storage x = b.blotQ[src][r - 4];
                int8[8] storage y = b.blotQ[child][r - 4];
                assembly ("memory-safe") { ss := x.slot cs := y.slot }
                n = 8;
            }
            uint256 w; // a DROPPED row stays 0 (blank) and is never mutated
            bool keep = inheritPct >= 100 || pseudoRandom(mixSeed(seed ^ 0xD0E3, r), 100) < inheritPct;
            if (keep) {
                assembly ("memory-safe") { w := sload(ss) }
            }
            if (keep && mutatePct > 0 && pseudoRandom(ms, 100) < mutatePct) {
                uint256 sh = uint256(pseudoRandom(ms >> 8, n)) * 8;
                int8 v = _nudge(int8(uint8(w >> sh)), ms);
                w = (w & ~(uint256(0xFF) << sh)) | (uint256(uint8(v)) << sh);
            }
            assembly ("memory-safe") { if iszero(eq(sload(cs), w)) { sstore(cs, w) } }
        }
    }

    function _nudge(int8 v, uint32 ms) internal pure returns (int8) {
        unchecked {
            int256 x = int256(v) + int256(uint256(pseudoRandom(ms >> 16, 21))) - 10;
            if (x > 127) x = 127;
            if (x < -128) x = -128;
            return int8(x);
        }
    }

    /// pass 1 (flipVsOther=true): iterate `from`'s states, coin-flip against
    /// `other` where both know the state. pass 2: only states `other` lacks.
    function _inheritRows(uint256 from, uint256 other, uint256 childId, uint32 seed, bool flipVsOther, uint8 mutatePct, uint8 inheritPct) internal {
        uint32[] storage states = b.qStates[from];
        for (uint256 i; i < states.length; i++) {
            uint32 h = states[i];
            if (!flipVsOther) {
                if (b.qTable[other][h] & Q_SEEN_BIT != 0) continue;  // already handled in pass 1
            }
            // young-brain discount: keep this row with p = inheritPct/100. The
            // roll is deterministic per (seed, h), a distinct salt from the
            // mutation roll below, so a dropped row is dropped reproducibly.
            if (inheritPct < 100 && pseudoRandom(mixSeed(seed ^ 0xA11CE, h), 100) >= inheritPct) continue;
            int8[4] memory q;
            if (flipVsOther && (b.qTable[other][h] & Q_SEEN_BIT != 0)) {
                q = pseudoRandom(mixSeed(seed, h), 2) == 0 ? _unpackQ(b.qTable[from][h]) : _unpackQ(b.qTable[other][h]);
            } else {
                q = _unpackQ(b.qTable[from][h]);
            }
            // mutation: 15% of rows, one action nudged ±10
            uint32 ms = mixSeed(seed ^ 0xBEEF, h);
            if (mutatePct > 0 && pseudoRandom(ms, 100) < mutatePct) {
                uint256 a = pseudoRandom(ms >> 8, 4);
                unchecked {
                    int256 v = int256(q[a]) + int256(uint256(pseudoRandom(ms >> 16, 21))) - 10;
                    if (v > 127) v = 127;
                    if (v < -128) v = -128;
                    q[a] = int8(v);
                }
            }
            b.qStates[childId].push(h);
            b.qTable[childId][h] = _packQ(q);
        }
    }

    /// Full brain dump for UI policy overlays. Q packed little-endian:
    /// byte k of word = two's-complement q[k].
    function getBrain(uint256 carId) external view returns (uint32[] memory hashes, uint32[] memory packedQ) {
        uint32[] storage states = b.qStates[carId];
        hashes = new uint32[](states.length);
        packedQ = new uint32[](states.length);
        for (uint256 i; i < states.length; i++) {
            uint32 h = states[i];
            hashes[i] = h;
            int8[4] memory q = _unpackQ(b.qTable[carId][h]);
            packedQ[i] = uint32(uint8(q[0])) | (uint32(uint8(q[1])) << 8) | (uint32(uint8(q[2])) << 16) | (uint32(uint8(q[3])) << 24);
        }
    }

    /// contract.rs:1530-1591 — states seen, avg confidence, wall-preferring states
    function brainStats(uint256 carId) external view returns (uint32 statesSeen, uint32 avgConfPct, uint32 wallStates) {
        uint32[] storage states = b.qStates[carId];
        statesSeen = uint32(states.length);
        if (statesSeen == 0) return (0, 0, 0);
        uint256 confSum;
        for (uint256 i; i < states.length; i++) {
            uint32 h = states[i];
            int8[4] memory q = _unpackQ(b.qTable[carId][h]);
            uint256 best;
            int8 bv = q[0];
            for (uint256 k = 1; k < 4; k++) if (q[k] > bv) { bv = q[k]; best = k; }
            if (bv > 0) confSum += uint256(uint8(bv)) * 100 / 127;
            if ((h >> (best * 4)) & 0xF == 0) wallStates++;
        }
        avgConfPct = uint32(confSum / statesSeen);
    }
}
