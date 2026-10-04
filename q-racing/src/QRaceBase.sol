// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {TileTable} from "./TileTable.sol";

// QRaceBase — shared constants + pure helpers of the Q-race engine.
// EIP-170 split (2026-09-27, research/DEV-NOTES.md "EIP-170 split"):
//   QRaceEngine's race path no longer fits one 24,576-byte contract; it runs
//   in linked libraries (QRaceRunner, the rules module QRulesV1 + QRulesV1Duel,
//   BrainLearner inside the BrainStore — research/rules-modules.md). These
//   file-level constants and free functions are the pieces every one of
//   them (and the engine's own views) shares; free
//   functions are internal by construction, so each user compiles its
//   own copy — no extra call, byte-identical math. Moved VERBATIM from
//   QRaceEngine.sol (same names, same bodies); the engine's divergence
//   notes (D1..D17, P1, F1) still live in QRaceEngine.sol's header.

// --- constants (contract.rs:60-92) ---
int256 constant GAMMA_PPM = 900_000; // 0.9
uint32 constant DEFAULT_ALPHA_PPM = 100_000; // 0.1
int256 constant MAX_Q = 127;
int256 constant MIN_Q = -128;
uint8 constant DEFAULT_BOOST_SPEED = 3;
uint16 constant MAX_TICKS = 100;            // default & product race length
// Hard ceiling on the tick budget any caller can request. MEASURED basis
// (test/GasCeiling.t.sol): the worst-case cold 4-car race on the largest
// admissible track (TrackManager.MAX_TRACK_CELLS) stays under the 24M
// practical block budget at this tick count; the dominant cost is ~linear
// in ticks, so 200 ticks roughly doubles it and blows the budget. Every
// production venue leaves cfg.maxTicks == 0 and thus runs MAX_TICKS; this
// bound only caps a caller that explicitly over-requests. Equal to
// MAX_TICKS today, so race behavior is unchanged.
uint16 constant MAX_RACE_TICKS_BOUND = 100;

uint8 constant F_WALL = 1;
uint8 constant F_STICKY = 2;
uint8 constant F_FINISH = 4;

// P2 crate (research/p3-staging.md S1): a SMASHABLE obstacle, the SHOOT-
// world prerequisite. Encoded as the single byte 0xF0 — every flag bit
// (WALL=bit0, STICKY=bit1, FINISH=bit2, START=bit3) is CLEAR, so no
// existing flag-driven path fires on it, and the high nibble is 0xF, a
// speed value no authored track uses (max shipped tile is 0x2_). It cannot
// collide with any canonical tile: wall/goo/finish/start all set a low-
// nibble bit 0xF0 lacks; boost is tileSpeed>=3 but isCrate() is checked
// BEFORE tileSpeed everywhere the byte is interpreted; paint is nibble 0
// (0x00). An INTACT crate OBSERVES as a wall (observation-level only — the
// tile grid in storage is NEVER mutated); once smashed it behaves and
// observes as speed-1 road. The intact/smashed state lives in a race-local
// overlay (Sim.crateIntact), reset every race.
uint8 constant CRATE = 0xF0;
// X-AFF (research/l2-rules-as-data.md, 2026-09-05): a SECOND fireable tile
// class — the "NOVA crate", byte 0xF1. Same encoding family as CRATE (all
// flag bits clear, high nibble 0xF), so it too cannot collide with any
// canonical tile and the reachability BFS already treats it as passable.
// It exists to test the affordance claim of the L2 rules-as-data memo: the
// FIRE verb's senses are AFFORDANCE-shaped, not identity-shaped, so a brain
// that only ever saw 0xF0 must engage 0xF1 identically with zero retraining.
uint8 constant NOVA_CRATE = 0xF1;
// The FIRE verb's AFFORDANCE predicate — the single test the whole fire/
// sense/smash/overlay path keys off. A byte is "fireable" iff it is a crate
// class; identity beyond that is never read downstream. isCrate delegates
// here so EVERY existing 0xF0 comparison site becomes affordance-typed at
// once — the property under test in X-AFF. With no 0xF1 tile on a track the
// predicate is byte-exact with the old `b == CRATE` (0xF1 is authored
// nowhere), so every legacy replay is unchanged.
// L2 step 1 (research/l2-rules-as-data.md): the affordance predicates are
// now ROWS of the default tile-class table (TileTable), and these are the
// engine's local adapters onto them — so every existing call site is
// table-routed with no change of its own. isFireable == TileTable.fireable,
// byte-exact with the old `b == CRATE || b == NOVA_CRATE`.
function isFireable(uint8 b) pure returns (bool) { return TileTable.fireable(b); }
function isCrate(uint8 b) pure returns (bool) { return isFireable(b); }
// MOVEMENT-BLOCKING affordance row (TileTable.movementBlocking), DERIVED
// from the affordance bits: a fireable is never a movement wall BY
// CONSTRUCTION. This one row replaces the six hand-placed
// `& F_WALL != 0 && !isFireable` flag-nibble-plus-exclusion checks X-AFF
// had to scatter (research/l2-rules-as-data.md X-AFF MEASURED, the lesson).
function movementBlocking(uint8 b) pure returns (bool) { return TileTable.movementBlocking(b); }

// P3 hurdle (research/p3-staging.md S2, owner 2026-09-05): JUMP's own tile,
// as crates are FIRE's. Byte 0xE0 — all flag bits clear, high nibble 0xE
// unused as a speed by any authored track; full-byte check BEFORE any
// nibble interpretation, exactly like isCrate, so it cannot collide with
// canonical tiles. Hurdles are NON-ENTERABLE for movement (wall-like
// bounce), observe as WALL canonically, are NOT smashable/shootable (crates
// own that; a hurdle blocks the fire scan like a wall), and are the ONLY
// intermediate a JUMP may cross — walls stay absolute, authors can trust
// containment forever. See TrackManager.HURDLE for the BFS jump edges.
uint8 constant HURDLE = 0xE0;
// L2 step 1: the JUMP-affordance (traversable-barrier) row of the default
// tile-class table (TileTable.traversable), byte-exact with `b == HURDLE`.
function isHurdle(uint8 b) pure returns (bool) { return TileTable.traversable(b); }

// L2 step 2b (research/l2-rules-as-data.md, research/coop-farming.md): the
// CONTACT-affordance row of the default tile-class table (TileTable.isPlot),
// byte 0xD0 — the harvest PLOT. The FIRST tile class with a STATE MACHINE +
// TIMER: untended -CONTACT-> tended -TIMER(mode.ripenTicks)-> ripe -CONTACT->
// harvested (emits an EV_HARVEST event). Non-blocking road (movementBlocking
// is false by construction), so a car drives ONTO it and the CONTACT verb is
// the tend/harvest — no new action. Race-local state lives in Sim.plotState /
// Sim.plotTendTick, seeded once per race exactly as the crate overlay is;
// authored nowhere in existing tracks, so every legacy replay is byte-exact.
function isPlot(uint8 b) pure returns (bool) { return TileTable.isPlot(b); }
// CARRY v1 (research/verb-frontier.md, the co-op sweep's #1 verb): the CONTACT
// pickup/drop affordances. An item tile (0x90) with EMPTY hands auto-picks-up;
// a deposit tile (0xA0, the "DEPOSIT-ON-ROUTE belt") while HOLDING auto-drops
// + emits EV_DELIVER. ZERO new actions (drive-onto contact, the harvest/P2
// pattern). Both are non-blocking road (reservedClass), authored nowhere in
// existing tracks, and only read when a race arms carryEnabled — so every
// legacy replay is byte-exact. The "holding" bit is the FIRST internal-state
// sense (all prior senses are world-relative); see raceStateHash CARRY_HOLD_BIT.
function isPickupItem(uint8 b) pure returns (bool) { return TileTable.isPickupItem(b); }
function isDeposit(uint8 b) pure returns (bool) { return TileTable.isDeposit(b); }
// Plot STATE-MACHINE states (Sim.plotState byte per cell). RIPE is DERIVED
// (lazy), never stored: a tended plot reads ripe once mode.ripenTicks ticks
// have elapsed since plotTendTick (plotStateAt) — no per-tick cell scan, the
// crate-overlay discipline (act only on contact/observe).
uint8 constant P_UNTENDED = 0;
uint8 constant P_TENDED = 1;
uint8 constant P_RIPE = 2;
uint8 constant P_HARVESTED = 3;
uint8 constant DEFAULT_RIPEN_TICKS = 3; // used when a plot track leaves cfg.ripenTicks 0

// P3 FIRE (research/p3-staging.md S2, owner 2026-09-05 FINAL): auto-aim
// WITHIN THE VISIBILITY CONE. Fire destroys the nearest intact crate within
// this many cells across the PRE-move heading axis plus both perpendiculars
// — BACKWARD EXCLUDED (facing stays meaningful). Per-axis outward scan:
// walls (and hurdles) block, smashed crates pass; nearest-by-range wins,
// ties heading-first then left then right. v1 has no ammo/cooldown.
uint8 constant SHOOT_RANGE = 3;

// Lever 2 packed Q word (see QRaceEngine storage note on qTable): bytes 0..3
// are the 4 int8 Q-values, bit 32 the "seen" sentinel.
uint256 constant Q_SEEN_BIT = 1 << 32;

function _packQ(int8[4] memory q) pure returns (uint256 w) {
    w = Q_SEEN_BIT
        | uint256(uint8(q[0]))
        | (uint256(uint8(q[1])) << 8)
        | (uint256(uint8(q[2])) << 16)
        | (uint256(uint8(q[3])) << 24);
}
function _unpackQ(uint256 w) pure returns (int8[4] memory q) {
    q[0] = int8(uint8(w));
    q[1] = int8(uint8(w >> 8));
    q[2] = int8(uint8(w >> 16));
    q[3] = int8(uint8(w >> 24));
}

// ------------------------------------------------------------------ RNG
// contract.rs:105-121, exact u32 wrapping semantics
function pseudoRandom(uint32 seed, uint32 modulus) pure returns (uint32) {
    unchecked { return (1103515245 * seed + 12345) % modulus; }
}

function mixSeed(uint32 a, uint32 b) pure returns (uint32 x) {
    unchecked {
        x = a ^ b;
        x ^= x >> 16;
        x *= 0x7feb352d;
        x ^= x >> 15;
        x *= 0x846ca68b;
        x ^= x >> 16;
    }
}

// ------------------------------------------------------------- track mem
function dirDelta(uint256 k) pure returns (int32 dx, int32 dy) {
    // DIRS: U D L R (contract.rs:1298). Explicit per-action dispatch: any
    // unknown action (k >= 4) is a NO-OP move (car stays put), NOT an alias
    // to RIGHT. Only actions 0-3 are ever generated today (chooseAction and
    // its pseudoRandom(...,4) draws, plus the fixed i<4 direction scans), so
    // this is behaviourally inert now; it is the latent-aliasing fix that
    // must land before the P3 action space grows past 4 (research/p3-
    // staging.md decision 3).
    if (k == 0) return (0, -1);
    if (k == 1) return (0, 1);
    if (k == 2) return (-1, 0);
    if (k == 3) return (1, 0);
    return (0, 0);
}

function tileByte(QRaceEngine.Trk memory t, int32 x, int32 y) pure returns (uint8) {
    return uint8(t.tiles[uint256(int256(y)) * t.w + uint256(int256(x))]);
}

function progressAt(QRaceEngine.Trk memory t, int32 x, int32 y) pure returns (uint8) {
    return uint8(t.progress[uint256(int256(y)) * t.w + uint256(int256(x))]);
}

function inBounds(QRaceEngine.Trk memory t, int32 x, int32 y) pure returns (bool) {
    return x >= 0 && y >= 0 && x < int32(uint32(t.w)) && y < int32(uint32(t.h));
}

// L2 step 1: the SPEED row of the default tile-class table
// (TileTable.speed), byte-exact with the old `b >> 4` (0 -> 1).
function tileSpeed(uint8 b) pure returns (uint8 s) {
    return TileTable.speed(b);
}

// contract.rs:1309-1348 — 4 dirs x 4-bit TileFlag, lookahead scaled by
// current speed, OOB counts as Wall.
// TileFlag: Wall=0 Sticky=1 Boost=2 Finish=3 Normal=4 Paint=6 (D12;
// Opponent=5 is overlaid by raceStateHash, not here — this pure view
// stays position-only for UI/tooling).
// D9: the Rust compares speed_modifier > DEFAULT_BOOST_SPEED, so a
// standard boost(3) pad hashed as plain Normal and pets could not learn to
// seek one. Measured both ways: on maps where pads sit OFF the racing line
// visibility is a wash or worse, but on maps where pads sit ON it,
// convergence rose on 3 of 4 maps (60%->90%, 80%->100%) and one map's laps
// got 22% faster (12.0 -> 9.3 steps). Pads are now visible, and the track
// authors place them on the racing line so the signal is worth having.
function stateHash(QRaceEngine.Trk memory t, int32 x, int32 y, uint8 speed) pure returns (uint32 key) {
    // GAS-OPT (2026-10-04, research/gas-optimization.md): the same 4-direction
    // scan (U D L R = dirDelta order, lookahead `speed` cells, OOB = Wall) with
    // unchecked int256 coordinates (|x|, |y| < 256, speed <= 15: no int32 math
    // can overflow) and one bounds-checked byte read per in-bounds cell (the
    // index is checked against tiles.length exactly like `tiles[idx]`).
    bytes memory tiles = t.tiles;
    unchecked {
        int256 sp = int256(uint256(speed));
        int256 w = int256(uint256(t.w));
        int256 h = int256(uint256(t.h));
        for (uint256 i; i < 4; i++) {
            int256 tx = x;
            int256 ty = y;
            if (i == 0) ty -= sp;
            else if (i == 1) ty += sp;
            else if (i == 2) tx -= sp;
            else tx += sp;
            if (tx >= 0 && ty >= 0 && tx < w && ty < h) {
                key |= tileFlag(tileAt(tiles, uint256(ty * w + tx))) << (i * 4);
            } // else flag 0 (Wall)
        }
    }
}

/// tiles[idx] (Panic 0x32 when out of range, as the checked index read)
function tileAt(bytes memory tiles, uint256 idx) pure returns (uint8 b) {
    if (idx >= tiles.length) {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x32)
            revert(0, 0x24)
        }
    }
    assembly ("memory-safe") {
        b := byte(0, mload(add(add(tiles, 0x20), idx)))
    }
}

/// The observation flag of an in-bounds tile byte (stateHash's ladder).
function tileFlag(uint8 b) pure returns (uint32 flag) {
    if (isCrate(b)) return 0; // P2: a crate observes as a WALL in the
                              // canonical/position-only sense. This pure view
                              // has no race overlay, so it always shows the
                              // intact appearance; raceStateHash flips SMASHED
                              // crates to road.
    if (isHurdle(b)) return 0; // P3: a hurdle observes as a WALL (non-
                               // enterable, never smashed — no overlay flip)
    if (TileTable.isWall(b)) return 0;
    if (TileTable.isSticky(b)) return 1;
    if (tileSpeed(b) >= DEFAULT_BOOST_SPEED) return 2;
    if (TileTable.isFinish(b)) return 3;
    if (TileTable.isPaint(b)) return 6; // paint (D12): road physics, distinct look
    return 4;
}

// SCRIPTED brain kind (the first "brain mod", research/rules-modules.md §6): a
// car whose policy is a fixed per-tick action script stored in the BrainStore
// (BrainStore.registerScriptedCar) instead of a learned brain. Never trains.
uint8 constant SCRIPTED_KIND = 255;
// Script bytes = MOVES (1..100 action bytes 0-9, one per tick; == the
// MAX_RACE_TICKS_BOUND tick budget) optionally followed by 0xFF and a DUEL
// stream (0..128 choice bytes 0-7, one per duel ROUND the car plays).
uint256 constant MAX_SCRIPT_MOVES = 100;
uint256 constant MAX_SCRIPT_DUELS = 128;
uint8 constant SCRIPT_SEP = 0xFF;

// L2 MODE SPEC constants (see QRaceEngine.ModeSpec): win conditions, event
// classes, reward payees.
uint8 constant WIN_FINISH_ORDER = 0;
uint8 constant WIN_ELIMINATION = 1;
uint8 constant WIN_EVENT_COUNT = 2; // L2 step 2b: most events at maxTicks wins (harvest)
uint8 constant EV_SMASH = 0;   // event class: fire/contact removed a crate
uint8 constant EV_HIT = 1;     // event class: fire hit a rival car (dm)
uint8 constant EV_HARVEST = 2; // L2 step 2b: CONTACT harvested a ripe plot
uint8 constant EV_DELIVER = 3; // CARRY v1: CONTACT dropped a carried item on a deposit
uint8 constant PAYEE_ACTOR = 0; // reward paid to the acting car only
uint8 constant PAYEE_TEAM = 1;  // reward paid to every car per tick-event

// --------------------------------------------------------- action choice
// Linear scan in assembly (same semantics as the obvious loop). This is
// the hottest growing per-tick cost at the race-budget worst case: the
// cache reaches ~2x maxTicks entries and every car scans it every tick.
// Car memory-struct word offsets (see struct Car): cacheLen = word 13
// (0x1a0), cacheHash = word 14 (0x1c0).
function cacheFind(QRaceEngine.Car memory car, uint32 hash) pure returns (uint256 idx) {
    assembly ("memory-safe") {
        idx := not(0)
        let len := mload(add(car, 0x1a0)) // cacheLen
        let data := add(mload(add(car, 0x1c0)), 0x20) // cacheHash data
        for { let i := 0 } lt(i, len) { i := add(i, 1) } {
            if eq(mload(add(data, shl(5, i))), hash) {
                idx := i
                break
            }
        }
    }
}

// Byte-exact assembly of the obvious loop (3 bounds-checked bytes1
// stores per car per tick, twice per tick incl. the post-move snapshot).
// Car memory-struct word offsets: x=0x20 y=0x40 stuck=0x60
// finished=0x80 hitWall=0xa0 lastAction=0xe0 crateSmash=0x2a0.
// Flags byte: bit0 finished, bit1 stuck, bit2 hitWall, bit3 crateSmash
// (P2 — always 0 for crate-free tracks, so those replays are byte-exact),
// bits4-7 lastAction.
function writeSnapshot(QRaceEngine.Sim memory s) pure {
    bytes memory pbp = s.pbp;
    uint256 p = s.pbpLen;
    QRaceEngine.Car[] memory cars = s.cars;
    assembly ("memory-safe") {
        let dst := add(add(pbp, 0x20), p)
        let n := mload(cars)
        let base := add(cars, 0x20)
        for { let i := 0 } lt(i, n) { i := add(i, 1) } {
            let car := mload(add(base, shl(5, i)))
            mstore8(dst, mload(add(car, 0x20))) // x (in-bounds, low byte)
            mstore8(add(dst, 1), mload(add(car, 0x40))) // y
            let f := mload(add(car, 0x80)) // finished -> bit 0
            if mload(add(car, 0x60)) { f := or(f, 2) } // stuck
            if mload(add(car, 0xa0)) { f := or(f, 4) } // hitWall
            if mload(add(car, 0x2a0)) { f := or(f, 8) } // crateSmash -> bit3
            f := or(f, shl(4, mload(add(car, 0xe0)))) // lastAction << 4
            mstore8(add(dst, 2), f)
            dst := add(dst, 3)
        }
        p := add(p, mul(n, 3))
    }
    s.pbpLen = p;
}

// ------------------------------------------------- memory-image handoff
// The race state (QRaceEngine.Sim) crosses from QRaceRunner into the rules
// module (and into BrainStore.learn) as a RAW MEMORY IMAGE instead of
// ABI-encoded data (see QRulesV1's header for the rationale and the one
// invariant it relies on). The runner builds everything
// above IMG_BASE; imgCall sends [IMG_BASE, fmp) as trailing calldata after a
// 0x64-byte header (selector | word1 | Sim pointer | length);
// imgReceive copies it to the SAME addresses in the callee (so all pointers
// stay valid) and imgReturn hands the mutated bytes back, which imgCall copies
// over the runner's own copy. IMG_BASE sits above any via-IR stack-to-memory
// spill area (checked at runtime: MemImageOverlap) — both frames reserve
// [0x80, IMG_BASE) for the compiler and put nothing of the race state there.
uint256 constant IMG_BASE = 0x1000;
uint256 constant IMG_HDR = 0x64;

error MemImageOverlap();

// Runner side, FIRST statement of the frame: park the free-memory pointer at
// IMG_BASE so every race allocation lands inside the image.
function imgClaim() pure {
    uint256 f;
    assembly ("memory-safe") { f := mload(0x40) }
    if (f + IMG_HDR > IMG_BASE) revert MemImageOverlap();
    assembly ("memory-safe") { mstore(0x40, 0x1000) }
}

// Runner side: send the image [IMG_BASE, fmp) to `target` and copy the
// returned image back in place. `isStatic` selects STATICCALL (the rules
// module: it can read the BrainStore but never write anything) vs
// DELEGATECALL (the engine's own trainer library, which commits brains).
// `word1` is the header's first argument (BrainStore address, or the
// EngineStore slot). `gasCap` bounds the callee (0 = all gas) so a hostile
// third-party module can only fail its own world's races. Reverts bubble.
function imgCall(address target, bytes4 sel, uint256 word1, QRaceEngine.Sim memory s, bool isStatic, uint256 gasCap) {
    assembly ("memory-safe") {
        let len := sub(mload(0x40), 0x1000)
        let hdr := sub(0x1000, 0x64) // claimed by imgClaim, below the image
        mstore(hdr, sel)
        mstore(add(hdr, 0x04), word1)
        mstore(add(hdr, 0x24), s)
        mstore(add(hdr, 0x44), len)
        let g := gas()
        if and(gt(gasCap, 0), lt(gasCap, g)) { g := gasCap }
        let ok := 0
        switch isStatic
        case 0 { ok := delegatecall(g, target, hdr, add(len, 0x64), 0, 0) }
        default { ok := staticcall(g, target, hdr, add(len, 0x64), 0, 0) }
        if iszero(ok) {
            let p := mload(0x40)
            returndatacopy(p, 0, returndatasize())
            revert(p, returndatasize())
        }
        if iszero(eq(returndatasize(), len)) { revert(0, 0) }
        returndatacopy(0x1000, 0, len)
    }
}

// imgCall's STATICCALL-only twin, usable from view functions (validateScript).
function imgStaticCall(address target, bytes4 sel, uint256 word1, QRaceEngine.Sim memory s, uint256 gasCap) view {
    assembly ("memory-safe") {
        let len := sub(mload(0x40), 0x1000)
        let hdr := sub(0x1000, 0x64)
        mstore(hdr, sel)
        mstore(add(hdr, 0x04), word1)
        mstore(add(hdr, 0x24), s)
        mstore(add(hdr, 0x44), len)
        let g := gas()
        if and(gt(gasCap, 0), lt(gasCap, g)) { g := gasCap }
        if iszero(staticcall(g, target, hdr, add(len, 0x64), 0, 0)) {
            let p := mload(0x40)
            returndatacopy(p, 0, returndatasize())
            revert(p, returndatasize())
        }
        if iszero(eq(returndatasize(), len)) { revert(0, 0) }
        returndatacopy(0x1000, 0, len)
    }
}

// Runner side: CALL `target` (the BrainStore) with the image and no copy-back
// (the receiver only reads it). `word1` is the header's first argument (the
// race's rules version: BrainStore.learn picks that version's learner).
// Reverts bubble.
function imgSend(address target, bytes4 sel, uint256 word1, QRaceEngine.Sim memory s) {
    assembly ("memory-safe") {
        let len := sub(mload(0x40), 0x1000)
        let hdr := sub(0x1000, 0x64)
        mstore(hdr, sel)
        mstore(add(hdr, 0x04), word1)
        mstore(add(hdr, 0x24), s)
        mstore(add(hdr, 0x44), len)
        if iszero(call(gas(), target, 0, hdr, add(len, 0x64), 0, 0)) {
            let p := mload(0x40)
            returndatacopy(p, 0, returndatasize())
            revert(p, returndatasize())
        }
    }
}

// Callee side, FIRST statement of the frame: materialize the image at the
// sender's addresses and move the free-memory pointer past it.
function imgReceive(uint256 len) pure {
    uint256 f;
    assembly ("memory-safe") { f := mload(0x40) }
    if (f > IMG_BASE || msg.data.length != IMG_HDR + len) revert MemImageOverlap();
    assembly ("memory-safe") {
        calldatacopy(0x1000, 0x64, len)
        mstore(0x40, add(0x1000, len))
    }
}

// Callee side: the Sim at `p` inside the received image.
function imgSim(uint256 p) pure returns (QRaceEngine.Sim memory s) {
    assembly ("memory-safe") { s := p }
}

// Callee side: end the frame returning the (mutated) image bytes, unencoded.
function imgReturn(uint256 len) pure {
    assembly ("memory-safe") { return(0x1000, len) }
}

// PERMISSIONLESS LEARNERS (research/rules-modules.md §4b): a registered
// learner (BrainStore ILearner) is STATICCALLed with the image under this gas
// cap and may return at most this many bytes (checked BEFORE the copy, so a
// returndata bomb costs the caller nothing). Either failure — or a revert —
// fails only the training races of the learner's own rules version.
uint256 constant LEARNER_GAS_CAP = 30_000_000;
uint256 constant MAX_LEARNER_RET = 256 * 1024;
error LearnerFailed(address learner);
// ILearner.learn(address,uint256,uint256) (asserted in test/BrainStorePlug.t.sol)
uint256 constant LEARNER_LEARN_SEL = 0x34207683;

// Runner side: STATICCALL learner.learn(store, simPtr, len) + image and decode
// the DIFF it returns (flat uint256[]; see BrainStore ILearner). The image is
// not copied back (a STATICCALLed learner cannot write anything).
function imgLearn(address learner, address store, QRaceEngine.Sim memory s) view returns (uint256[] memory diff) {
    bool ok;
    uint256 n;
    assembly ("memory-safe") {
        let len := sub(mload(0x40), 0x1000)
        let hdr := sub(0x1000, 0x64)
        mstore(hdr, shl(224, LEARNER_LEARN_SEL))
        mstore(add(hdr, 0x04), store)
        mstore(add(hdr, 0x24), s)
        mstore(add(hdr, 0x44), len)
        let g := gas()
        if lt(LEARNER_GAS_CAP, g) { g := LEARNER_GAS_CAP }
        ok := staticcall(g, learner, hdr, add(len, 0x64), 0, 0)
        n := returndatasize()
    }
    if (!ok || n > MAX_LEARNER_RET || n < 0x40) revert LearnerFailed(learner);
    bytes memory ret = new bytes(n);
    assembly ("memory-safe") { returndatacopy(add(ret, 0x20), 0, n) }
    diff = abi.decode(ret, (uint256[]));
}

// ------------------------------------------------ BrainStore read surface
// What the race path reads from the permanent BrainStore (all views).
interface IBrainView {
    function qWord(uint256 carId, uint32 hash) external view returns (uint256);
    function brainKind(uint256 carId) external view returns (uint8);
    function getNNBrain(uint256 carId) external view returns (uint8 kind, uint256[] memory words);
    function scriptOf(uint256 carId) external view returns (bytes memory);
    function duelBrain(uint256 carId) external view returns (uint256 rps, uint256[3] memory blot);
}
