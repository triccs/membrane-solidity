// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {QBrainLib} from "./QBrainLib.sol";
import {TileTable} from "./TileTable.sol";
import {QRulesV1Duel} from "./QRulesV1Duel.sol";
import "./QRaceBase.sol";

/// @title QRulesV1 — rules VERSION 1: the per-tick race simulation
/// @notice Rules-modules design (research/rules-modules.md, owner direction
///         2026-09-27). Game rules are versioned MODULES registered append-only
///         in QRaceEngine's rules registry; version 1 is this library — today's
///         exact tick rules (observation, action choice incl. the NN forward
///         pass, fire/jump/dodge, the L2 plot/carry/ram/draft passes,
///         contention + duels via QRulesV1Duel, tile effects, history), moved
///         VERBATIM from the pre-split QRaceEngine.
///
///         TRUST MODEL: the engine invokes a module with STATICCALL, once per
///         race, passing the whole race state as a raw memory image (see
///         QRaceBase imgCall / imgReceive) plus the BrainStore address. A module
///         can therefore READ brains (qWord / getNNBrain / duelBrain views) but
///         can never write any storage; everything it "learns" in-race (the
///         duel brains, Q-row cache, histories) comes back inside the image and
///         the engine decides what to commit (only brains bound to this
///         version — QRaceEngine.bindRules). v1 is a linked library so every
///         deploy (and every test's `new QRaceEngine`) gets it registered as
///         version 1 automatically.
///
///         MEMORY-IMAGE INVARIANT: the tick path only mutates objects inside the
///         received image in place — it never stores a pointer to a module-
///         frame allocation into a Sim-reachable field (the Q-row cache holds
///         packed VALUES; the non-training local caches are reset before
///         returning).
library QRulesV1 {
    /// CARRY v1 holding-bit sense (research/verb-frontier.md). The FIRST
    /// internal-state sense channel (all others are world-relative). stateHash /
    /// raceStateHash use only the 16 low bits (4 route nibbles); bit 16 is the first
    /// free high bit, so setting it distinguishes the "holding" tabular state from
    /// the empty-handed one WITHOUT touching any route nibble. Read/set only when
    /// carryEnabled, so every non-carry state hash is byte-exact. The tabular
    /// Q-key is the raw uint32, so bit 16 cleanly forks the policy; NN brains read
    /// the same bit from the hash (QBrainLib.activeFromHash lights HOLD column 57,
    /// 2026-09-30 — the NN carry sense, previously deferred) together with the
    /// route flag 7's own WORK column.
    uint32 internal constant CARRY_HOLD_BIT = uint32(1) << 16;

    /// L2 step 2b: the DERIVED plot state at a cell (lazy RIPE, no per-tick scan).
    /// A P_TENDED plot reads P_RIPE once mode.ripenTicks ticks have elapsed since
    /// it was tended; every other stored state reads straight through. Only valid
    /// where plotState is allocated (a plot track) — callers gate on
    /// plotState.length. This is the plot STATE MACHINE's TIMER transition, read
    /// on demand exactly where the crate overlay reads intact/smashed on demand.
    function plotStateAt(QRaceEngine.Sim memory s, uint256 cell) internal pure returns (uint8) {
        uint8 raw = uint8(s.plotState[cell]);
        if (raw == P_TENDED && uint256(s.tick) >= uint256(s.plotTendTick[cell]) + uint256(s.mode.ripenTicks)) {
            return P_RIPE;
        }
        return raw;
    }

    /// PER-CAR ITEMS (2026-09-30): the offset of car `carIdx`'s item layer in
    /// s.itemPresent. The runner allocates one tile-sized layer per car under
    /// ACTOR deliver credit and a single shared layer otherwise (TEAM credit, or
    /// one car), so a longer-than-the-grid overlay IS the per-car signal.
    function itemLayer(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint256) {
        uint256 tn = s.trk.tiles.length;
        return s.itemPresent.length > tn ? carIdx * tn : 0;
    }

    /// HARVEST WORK DONE (2026-10-03, research/campaign-trials.md s23): true once
    /// every plot of the (shared) field is harvested. O(cells); read only on a
    /// harvest in an EVENT_COUNT race.
    function fieldDone(QRaceEngine.Sim memory s) internal pure returns (bool) {
        uint256 tn = s.trk.tiles.length;
        for (uint256 c; c < tn; c++) {
            if (isPlot(uint8(s.trk.tiles[c])) && uint8(s.plotState[c]) != P_HARVESTED) return false;
        }
        return true;
    }

    /// Un-picked items left in car `carIdx`'s layer (the shared layer when
    /// items are shared). O(cells); read only on a delivery.
    function itemsLeft(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint256 k) {
        uint256 tn = s.trk.tiles.length;
        uint256 off = itemLayer(s, carIdx);
        for (uint256 c; c < tn; c++) if (uint8(s.itemPresent[off + c]) != 0) k++;
    }

    /// AFFORDANCE predicate for the plot sense: a plot is "actionable" (a valid
    /// CONTACT target this tick) iff it is untended or ripe — the two states a
    /// drive-on transitions. This merges the two into ONE affordance-shaped sense
    /// (like the fire cone senses "fireable in cone", not "crate in cone"), so a
    /// brain reads "there is farm work ahead", not the plot's identity/state code.
    function plotActionable(uint8 st) internal pure returns (bool) {
        return st == P_UNTENDED || st == P_RIPE;
    }

    /// D12: the in-race observation — stateHash plus, when cfg.opponentSense,
    /// live unfinished cars overriding their cell's flag with 5. Wall/OOB dirs
    /// (flag 0) can't be occupied and are skipped.
    function raceStateHash(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint32 key) {
        QRaceEngine.Car memory car = s.cars[carIdx];
        key = stateHash(s.trk, car.x, car.y, car.speed);
        // P2: stateHash showed every crate as a wall (flag 0). A crate the race
        // has already SMASHED is now road, so flip its flag to 4 (Normal). Runs
        // for every observer, independent of opponentSense. No-op (and skipped
        // entirely) on crate-free tracks — crateIntact is empty there.
        if (s.crateIntact.length != 0) {
            for (uint256 i; i < 4; i++) {
                (int32 dx, int32 dy) = dirDelta(i);
                int32 tx = car.x + dx * int32(uint32(car.speed));
                int32 ty = car.y + dy * int32(uint32(car.speed));
                if (!inBounds(s.trk, tx, ty)) continue;
                uint256 cell = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                if (isCrate(uint8(s.trk.tiles[cell])) && uint8(s.crateIntact[cell]) == 0) {
                    key = (key & ~(uint32(0xF) << uint32(i * 4))) | (uint32(4) << uint32(i * 4));
                }
            }
        }
        // L2 step 2b PLOT SENSE (research/coop-farming.md, l2-rules-as-data.md).
        // An actionable plot (untended or ripe) ahead lights flag 7 in the SAME
        // 4-directional route channel crates/walls use — no NN ext column spent
        // (verb-frontier budget: one flag-alphabet value, 7, in the existing
        // channel). A plot observes as road otherwise (speed row -> flag 4), so
        // this is the ONLY plot signal a tabular brain gets, and it is affordance-
        // shaped: "farm work ahead", not the plot's identity. Runs for every
        // observer; no-op (skipped) on plot-free tracks. Placed after the crate
        // flip and BEFORE the opponent overlay so a rival ON a plot still wins the
        // cell (flag 5), matching the crate-then-opponent priority.
        if (s.plotState.length != 0) {
            for (uint256 i; i < 4; i++) {
                (int32 dx, int32 dy) = dirDelta(i);
                int32 tx = car.x + dx * int32(uint32(car.speed));
                int32 ty = car.y + dy * int32(uint32(car.speed));
                if (!inBounds(s.trk, tx, ty)) continue;
                uint256 cell = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                if (isPlot(uint8(s.trk.tiles[cell])) && plotActionable(plotStateAt(s, cell))) {
                    key = (key & ~(uint32(0xF) << uint32(i * 4))) | (uint32(7) << uint32(i * 4));
                }
            }
        }
        // CARRY v1 ROUTE SENSE + HOLDING BIT (research/verb-frontier.md). REUSE the
        // plot "work ahead" flag value 7 (NOT a new nibble value — "reuse before
        // spend", and a carry world authors no plots so 7 is unambiguous), lit on a
        // cell ahead that is the AFFORDANCE-shaped target for THIS car's holding
        // state: an un-picked item when empty-handed, a deposit while holding. The
        // action is identical either way ("drive onto the lit tile"); the CARRY_HOLD
        // bit below is what makes the two loop halves distinguishable — the pet must
        // route toward items when empty and toward a deposit when full even when no
        // target is directly ahead, which is exactly why the holding sense is
        // load-bearing (the first INTERNAL-STATE skill). Placed after the plot flip
        // and before the opponent overlay so a rival ON the target still wins the
        // cell (flag 5). Gated on carryEnabled -> byte-exact off; no-op on carry-
        // free tracks. TABULAR sense only (see CARRY_HOLD_BIT; NN carry deferred).
        if (s.mode.carryEnabled) {
            bool holding = car.carrying;
            uint256 layer = itemLayer(s, carIdx); // PER-CAR ITEMS: the observer's own copy
            for (uint256 i; i < 4; i++) {
                (int32 dx, int32 dy) = dirDelta(i);
                int32 tx = car.x + dx * int32(uint32(car.speed));
                int32 ty = car.y + dy * int32(uint32(car.speed));
                if (!inBounds(s.trk, tx, ty)) continue;
                uint256 cell = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                uint8 cb = uint8(s.trk.tiles[cell]);
                bool target = holding
                    ? isDeposit(cb)
                    : (isPickupItem(cb) && s.itemPresent.length != 0 && uint8(s.itemPresent[layer + cell]) != 0);
                if (target) {
                    key = (key & ~(uint32(0xF) << uint32(i * 4))) | (uint32(7) << uint32(i * 4));
                }
            }
            if (holding) key |= CARRY_HOLD_BIT; // the internal-state sense
        }
        if (!s.cfg.opponentSense) return key;
        for (uint256 i; i < 4; i++) {
            if ((key >> (i * 4)) & 0xF == 0) continue;
            (int32 dx, int32 dy) = dirDelta(i);
            int32 tx = car.x + dx * int32(uint32(car.speed));
            int32 ty = car.y + dy * int32(uint32(car.speed));
            for (uint256 j; j < s.cars.length; j++) {
                if (j == carIdx || s.cars[j].finished) continue;
                if (s.cars[j].x == tx && s.cars[j].y == ty) {
                    key = (key & ~(uint32(0xF) << uint32(i * 4))) | (uint32(5) << uint32(i * 4));
                    break;
                }
            }
        }
    }

    /// NN extended observation word (research/sensor-abi-v1.md). Zero when no
    /// extended sense applies — QBrainLib.activeFrom(hash, 0) is then the
    /// v1 flags-only observation, bit-exact.
    /// No raceStateHash overlay and no nnObserve world / Tier-C sense can apply
    /// this race (the fused-scan precondition, see simulateTick).
    function _plainSenses(QRaceEngine.Sim memory s) internal pure returns (bool) {
        return s.crateIntact.length == 0 && s.plotState.length == 0 && !s.mode.carryEnabled && !s.cfg.opponentSense
            && s.trk.ext.length == 0;
    }

    /// (raceStateHash, nnObserve) of a kind-0/1/2 car under _plainSenses: the
    /// stateHash flags and, when Tier A is on (NN kinds with nnExtInputs), the
    /// Tier-A tile-speed buckets of the same 4 cells + own speed + the Tier-A
    /// bit. Kind 0 gets ext 0 (simulateTick leaves extA 0 for it), as do NN
    /// cars without nnExtInputs (nnObserve's early return).
    function _plainSense(QRaceEngine.Sim memory s, QRaceEngine.Car memory car)
        internal
        pure
        returns (uint32 key, uint32 ext)
    {
        bool tierA = car.kind != 0 && s.cfg.nnExtInputs;
        bytes memory tiles = s.trk.tiles;
        unchecked {
            int256 spd = int256(uint256(car.speed));
            int256 tw = int256(uint256(s.trk.w));
            int256 th = int256(uint256(s.trk.h));
            for (uint256 i; i < 4; i++) {
                int256 tx = car.x;
                int256 ty = car.y;
                if (i == 0) ty -= spd;
                else if (i == 1) ty += spd;
                else if (i == 2) tx -= spd;
                else tx += spd;
                if (tx < 0 || ty < 0 || tx >= tw || ty >= th) continue; // OOB: Wall, no bucket
                uint8 b = tileAt(tiles, uint256(ty * tw + tx));
                key |= tileFlag(b) << (i * 4);
                if (tierA && !isCrate(b) && !isHurdle(b) && !isPlot(b) && !TileTable.isWall(b)) {
                    uint32 sp = tileSpeed(b); // 1..15
                    ext |= (sp >= 4 ? 3 : sp - 1) << uint32(i * 2);
                }
            }
            if (tierA) {
                uint32 mysp = car.speed;
                ext |= (mysp >= 4 ? 3 : mysp - 1) << 8;
                ext |= uint32(1) << 26; // EXT_TIERA
            }
        }
    }

    function nnObserve(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint32 ext) {
        QRaceEngine.Car memory car = s.cars[carIdx];
        bool tierA = s.cfg.nnExtInputs;
        bool tierC = s.cfg.nnExtInputs && s.cfg.opponentSense;
        bool world = s.trk.ext.length != 0;
        if (!tierA && !tierC && !world) return 0;
        unchecked {
            // GAS-OPT (2026-10-04): unchecked int256 coordinates + one checked
            // byte read (QRaceBase.tileAt) — the same cells, the same values.
            int256 spd = int256(uint256(car.speed));
            int256 tw = int256(uint256(s.trk.w));
            int256 th = int256(uint256(s.trk.h));
            for (uint256 i; i < 4; i++) {
                int256 sx = car.x;
                int256 sy = car.y;
                if (i == 0) sy -= spd;
                else if (i == 1) sy += spd;
                else if (i == 2) sx -= spd;
                else sx += spd;
                if (sx < 0 || sy < 0 || sx >= tw || sy >= th) continue;
                uint256 cell = uint256(sy * tw + sx);
                if (tierA) {
                    uint8 b = tileAt(s.trk.tiles, cell);
                    // P2: a crate emits column 0 either way (intact = wall = skip;
                    // smashed = speed-1 road = sp-1 = 0), so skip it. Crate-
                    // specific NN sense columns are S2 scope, not added here.
                    // P3: a hurdle is wall-like — skip it too (its 0xE speed
                    // nibble must never leak into a tile-speed bucket).
                    // L2 step 2b: a plot is road-speed (speed row -> 1) so it would
                    // emit bucket 0 anyway; skip it explicitly so its 0xD nibble
                    // can never leak and its signal stays the dedicated plot sense.
                    if (!isCrate(b) && !isHurdle(b) && !isPlot(b) && !TileTable.isWall(b)) {
                        uint32 sp = tileSpeed(b); // 1..15
                        ext |= (sp >= 4 ? 3 : sp - 1) << uint32(i * 2);
                    }
                }
                if (world) {
                    if (s.trk.ext[cell * 2] != 0) ext |= uint32(1) << uint32(10 + i * 2);
                    if (s.trk.ext[cell * 2 + 1] != 0) ext |= uint32(1) << uint32(11 + i * 2);
                }
                if (tierC) {
                    for (uint256 j; j < s.cars.length; j++) {
                        if (j == carIdx || s.cars[j].finished) continue;
                        if (s.cars[j].x == sx && s.cars[j].y == sy) {
                            uint32 osp = s.cars[j].speed;
                            ext |= (osp >= 4 ? 3 : osp - 1) << uint32(18 + i * 2);
                            break;
                        }
                    }
                }
            }
            if (tierA) {
                uint32 mysp = car.speed;
                ext |= (mysp >= 4 ? 3 : mysp - 1) << 8;
                ext |= uint32(1) << 26; // EXT_TIERA
            }
            if (tierC) ext |= uint32(1) << 27; // EXT_TIERC
            // S2.2 CONE-CRATE SENSES (2026-09-05): W3's fire learning was
            // per-texture statistics — the cone target was NOT in the pet's
            // input (stateHash sees adjacent/lookahead only), so fire value was
            // draw-class-dependent. For kind-3 cars on CANONICAL tracks (realms
            // keep owning cols 28-35 via the ext plane above), when nnExtInputs
            // is set, the engine feeds the cone-fire target range into the
            // reserved world-channel columns: col 28 = nearest intact cone
            // crate at range 1 (ext bit 10), col 29 = range 2 (bit 11), col 30
            // = range 3 (bit 12). Exactly the coneTarget scan that fire
            // legality/resolution uses, so the sense and the verb can never
            // disagree. No cache-aliasing concern: kind-3 recomputes its
            // forward pass every decision (no int8 row cache), and the history
            // stores this ext word per step, so training sees what the pet saw.
            if (tierA && !world && (car.kind == 3 || car.kind == 4)) {
                // S-DM2: a kind-4 car also emits the DODGE-THREAT sense (col 56,
                // ext bit 28) when an enemy has it in cone this tick — the input
                // the dodge column keys off. Same threatened() predicate as dodge
                // legality, so sense and legality can never disagree. Kind-4 dm
                // only; opponent-speed (tierC) is off in dodge mode so col 56 is
                // otherwise-inactive.
                if (car.kind == 4 && s.mode.entityFireRow && threatened(s, carIdx)) {
                    ext |= QBrainLib.EXT_DMTHREAT;
                }
                // DEATHMATCH: the cone sense reflects the DM target set (a rival
                // car first, then a crate) so the shooter's crate-trained fire
                // policy transfers to cars — the sense bit that lit for a crate
                // now lights for a car at the same range, and sense and verb can
                // never disagree (both read coneTargetDm/coneTarget).
                if (s.mode.entityFireRow) {
                    (bool carF,, uint32 carRng) = coneTargetDm(s, carIdx);
                    if (carF) ext |= uint32(1) << (9 + carRng);
                    else if (s.crateIntact.length != 0) {
                        (bool cF,, uint32 cRng) = coneTarget(s, car.x, car.y, car.heading);
                        if (cF) ext |= uint32(1) << (9 + cRng);
                    }
                } else if (s.crateIntact.length != 0) {
                    (bool cFound,, uint32 cRng) = coneTarget(s, car.x, car.y, car.heading);
                    if (cFound) ext |= uint32(1) << (9 + cRng); // rng 1/2/3 -> bit 10/11/12
                }
                // S2.3 HURDLE-AHEAD SENSE (2026-09-05): jump had fire's old
                // blindness — hurdles observe as generic WALL and wall-ahead
                // textures are everywhere on ladders, so the jump column could
                // not identify the jumpable state (jump_arising flat at ~950-
                // 1000 while R0, where the hurdle is unavoidable, trained to
                // 42). Col 31 (ext bit 13) = the cell at range 1 along the
                // PRE-move heading is a HURDLE — exactly the jump-legality
                // intermediate condition, so sense and legality cannot
                // disagree. Col 32 (bit 14) = hurdle at range 2, the approach
                // warning. Canonical tracks only (realms own cols 28-35).
                (int32 hdx, int32 hdy) = dirDelta(car.heading);
                int32 h1x = car.x + hdx;
                int32 h1y = car.y + hdy;
                if (inBounds(s.trk, h1x, h1y)
                    && isHurdle(uint8(s.trk.tiles[uint256(int256(h1y)) * s.trk.w + uint256(int256(h1x))]))) {
                    ext |= uint32(1) << 13; // col 31: hurdle ahead (jumpable now)
                }
                int32 h2x = car.x + hdx * 2;
                int32 h2y = car.y + hdy * 2;
                if (inBounds(s.trk, h2x, h2y)
                    && isHurdle(uint8(s.trk.tiles[uint256(int256(h2y)) * s.trk.w + uint256(int256(h2x))]))) {
                    ext |= uint32(1) << 14; // col 32: hurdle at range 2 (approach)
                }
            }
        }
    }

    /// NN cars key the cache on (hash, ext) so states sharing flags but
    /// differing in extended senses never alias.
    function cacheFindNN(QRaceEngine.Car memory car, uint32 hash, uint32 ext) internal pure returns (uint256 idx) {
        // GAS-OPT (2026-10-04): the same first-match linear scan in assembly
        // (cacheLen never exceeds either array's length: both are allocated at
        // 2 x maxTicks and the cache gains at most one entry per tick).
        uint32[] memory ch = car.cacheHash;
        uint32[] memory ce = car.cacheExt;
        uint256 len = car.cacheLen;
        assembly ("memory-safe") {
            idx := not(0)
            let hd := add(ch, 0x20)
            let ed := add(ce, 0x20)
            for { let i := 0 } lt(i, len) { i := add(i, 1) } {
                let o := shl(5, i)
                if and(eq(mload(add(hd, o)), hash), eq(mload(add(ed, o)), ext)) {
                    idx := i
                    break
                }
            }
        }
    }

    /// contract.rs:1127-1286
    function chooseAction(QRaceEngine.Sim memory s, uint256 carIdx, uint32 hash, uint32 obsExt)
        internal view returns (uint8)
    {
        QRaceEngine.Car memory car = s.cars[carIdx];
        if (car.kind == SCRIPTED_KIND) {
            // SCRIPTED: action t is script[t] (no epsilon, no brain, no seed).
            // The first action outside this tick's legal set is recorded for
            // validateScript; it still executes deterministically.
            uint8 a = uint8(car.script[s.tick]);
            if (s.scriptBad == 0 && (a > 9 || (legalMask10(s, carIdx) >> a) & 1 == 0)) s.scriptBad = s.tick + 1;
            return a;
        }
        uint32 carIdU32;
        unchecked { carIdU32 = uint32(car.id % 0xFFFFFFFF); } // Rust: car_id % u32::MAX
        uint32 baseSeed;
        unchecked { baseSeed = s.cfg.seed * (carIdU32 + uint32(s.tick)); }
        // GAS-OPT (2026-10-04): `hash` / `obsExt` are simulateTick's obsA[i] / extA[i],
        // computed for this car immediately before this call with no state change
        // in between — the raceStateHash / nnObserve values this body used to
        // recompute (extA is nnObserve for NN kinds, 0 for kind 0).
        uint32 seed = mixSeed(baseSeed, hash);

        if (car.kind == 3 || car.kind == 4) {
            // Composite-verb MLPs: kind 3 (9 actions: movement + strafe-fire +
            // JUMP) and kind 4 (kind 3 + DODGE at column 9). Reference path
            // recomputes the forward pass each tick (the int8[4] in-race cache
            // does not fit a 9/10-wide row). No unseen branch (the net has an
            // opinion everywhere). Selection mirrors the kind-1/2 path with
            // wide tie-break/explore, RESTRICTED to the per-decision legal set:
            // legalMask9 for kind 3, legalMask10 for kind 4 (dodge legal ONLY
            // when an enemy has this car in its cone). Quantization span, greedy
            // scan and explore draw all ignore illegal verbs.
            // GAS-OPT (2026-10-04, code size): ONE 10-wide body for both kinds.
            // A kind-3 car's legal set never holds bit 9, so the 10-wide
            // toQRow / epsPick / bestTie read column 9 nowhere (pinned -128,
            // never counted, never scanned) — identical to the 9-wide twins.
            uint16 legal = car.kind == 3 ? legalMask9(s, carIdx) : legalMask10(s, carIdx);
            uint256[] memory activeV = QBrainLib.activeFrom(hash, obsExt);
            int256[10] memory quV;
            int256[16] memory hhV;
            QBrainLib.forwardPV(car.modelW, car.model, activeV, quV, hhV, car.kind);
            int8[10] memory qV = QBrainLib.toQRow10(quV, legal);
            if (s.cfg.training) {
                // masked-explore focus: practice the columns being raised where
                // they are legal (see epsPick10; 0 when mask is 0 or none legal)
                uint16 focus = s.cfg.nnTrainMask & legal;
                if (s.cfg.epsPct == 0) return bestTie10(qV, seed, legal);
                if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) {
                    uint32 cur = uint32(s.cfg.epsPct)
                        - (uint32(s.cfg.epsPct - 1) * uint32(s.tick)) / uint32(s.cfg.maxTicks);
                    return epsPick10(qV, seed, cur, 3, legal, focus);
                }
                return epsPick10(qV, seed, s.cfg.epsPct, 2, legal, focus);
            }
            uint8 epsV = carIdx < s.cfg.raceEps.length ? s.cfg.raceEps[carIdx] : 0;
            if (epsV > 0) return epsPick10(qV, seed, epsV, 2, legal, 0);
            return bestTie10(qV, seed, legal);
        }

        int8[4] memory q;
        uint32 ext = obsExt;
        uint256 ci = car.kind != 0 ? cacheFindNN(car, hash, ext) : cacheFind(car, hash);
        if (ci != type(uint256).max) {
            q = _unpackQ(car.cacheQ[ci]); // packed row (see Car.cacheQ)
        } else {
            if (car.kind != 0) {
                // NN brain: forward pass on the race-loaded model. No unseen
                // branch — the net has an opinion everywhere (that's the point).
                uint256[] memory active = QBrainLib.activeFrom(hash, ext);
                int256[4] memory qu;
                if (car.kind == 1) {
                    qu = QBrainLib.forwardLinear(car.model, active);
                } else {
                    int256[16] memory hh;
                    QBrainLib.forwardP4(car.modelW, car.model, active, qu, hh);
                }
                q = QBrainLib.toQRow(qu, car.kind);
                car.cacheExt[car.cacheLen] = ext;
            } else {
                // Lever 2: one read carries value + seen bit — BrainStore.qWord,
                // as a raw STATICCALL (ABI-identical; no codec in the hot path)
                uint256 w;
                {
                    address bs = s.brainStore;
                    uint256 id = car.id;
                    bytes4 sel = IBrainView.qWord.selector;
                    assembly ("memory-safe") {
                        let p := mload(0x40)
                        mstore(p, sel)
                        mstore(add(p, 0x04), id)
                        mstore(add(p, 0x24), hash)
                        if iszero(staticcall(gas(), bs, p, 0x44, 0, 0x20)) {
                            returndatacopy(p, 0, returndatasize())
                            revert(p, returndatasize())
                        }
                        if iszero(eq(returndatasize(), 0x20)) { revert(0, 0) }
                        w := mload(0)
                    }
                }
                if (w & Q_SEEN_BIT != 0) q = _unpackQ(w);
                else {
                    // unseen state: small random init instead of zeros (contract.rs:1152-1162)
                    unchecked {
                        q[0] = int8(uint8(pseudoRandom(seed, 5)));
                        q[1] = int8(uint8(pseudoRandom(seed + 1, 5)));
                        q[2] = int8(uint8(pseudoRandom(seed + 2, 5)));
                        q[3] = int8(uint8(pseudoRandom(seed + 3, 5)));
                    }
                }
            }
            car.cacheHash[car.cacheLen] = hash;
            // the row is stored PACKED (a value, not a pointer to `q`: `q` is
            // never written after this point, so reads are value-identical)
            car.cacheQ[car.cacheLen] = _packQ(q);
            car.cacheLen++;
            s.cars[carIdx].cacheLen = car.cacheLen;
        }

        // resolve strategy (contract.rs:141-173 + D5)
        if (s.cfg.training) {
            if (s.cfg.epsPct == 0) return bestTie(q, seed);
            if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) {
                // eps = init - (init - 1%) * tick/total (contract.rs:1228-1233; final 1%)
                uint32 cur = uint32(s.cfg.epsPct) - (uint32(s.cfg.epsPct - 1) * uint32(s.tick)) / uint32(s.cfg.maxTicks);
                return epsPick(q, seed, cur, 3);
            }
            return epsPick(q, seed, s.cfg.epsPct, 2);
        }
        uint8 eps = carIdx < s.cfg.raceEps.length ? s.cfg.raceEps[carIdx] : 0;
        if (eps > 0) return epsPick(q, seed, eps, 2);
        return bestTie(q, seed);
    }

    /// epsilon-greedy branch shared by EpsilonGreedy and EpsilonDecay,
    /// preserving each strategy's distinct tie-break seed offset
    function epsPick(int8[4] memory q, uint32 seed, uint32 threshold, uint32 tieOff) internal pure returns (uint8) {
        unchecked {
            if (pseudoRandom(seed, 100) < threshold) return uint8(pseudoRandom(seed + 1, 4));
            return bestTie(q, seed + tieOff);
        }
    }

    /// best action with seeded random tie-break (contract.rs:1177-1195)
    function bestTie(int8[4] memory q, uint32 seed) internal pure returns (uint8) {
        uint8[4] memory ties;
        uint256 count = 1;
        int8 best = q[0];
        for (uint256 i = 1; i < 4; i++) {
            if (q[i] > best) { best = q[i]; ties[0] = uint8(i); count = 1; }
            else if (q[i] == best) ties[count++] = uint8(i);
        }
        if (count == 1) return ties[0];
        return ties[pseudoRandom(seed, uint32(count))];
    }

    /// The car-frame perpendiculars of a heading (dirDelta order U D L R).
    /// With screen y growing DOWN: facing U -> left is L; facing D -> left is R;
    /// facing L -> left is D; facing R -> left is U. rightOf mirrors it.
    function leftOf(uint8 heading) internal pure returns (uint8) {
        if (heading == 0) return 2; // facing U -> left is L
        if (heading == 1) return 3; // facing D -> left is R
        if (heading == 2) return 1; // facing L -> left is D
        return 0;                   // facing R -> left is U
    }

    function rightOf(uint8 heading) internal pure returns (uint8) {
        if (heading == 0) return 3; // facing U -> right is R
        if (heading == 1) return 2; // facing D -> right is L
        if (heading == 2) return 0; // facing L -> right is U
        return 1;                   // facing R -> right is D
    }

    /// P3 FIRE auto-aim (owner 2026-09-05 FINAL): the cone target — the nearest
    /// intact crate within SHOOT_RANGE across the PRE-move heading axis and both
    /// perpendiculars (BACKWARD EXCLUDED). Per-axis outward scan: walls and
    /// hurdles block, smashed crates pass. Nearest-by-range wins; ties break
    /// heading-first then left then right (the axis loop order). Shared verbatim
    /// by fire LEGALITY (found == fire legal) and fire RESOLUTION (cell = the
    /// crate destroyed), so a legal fire always lands. No-op scan (found=false)
    /// on crate-free tracks — crateIntact is empty and every cell fails the
    /// intact check.
    function coneTarget(QRaceEngine.Sim memory s, int32 x, int32 y, uint8 heading)
        internal pure returns (bool found, uint256 cell, uint32 range)
    {
        if (s.crateIntact.length == 0) return (false, 0, 0);
        uint8[3] memory axes = [heading, leftOf(heading), rightOf(heading)];
        uint32 bestRng = type(uint32).max;
        for (uint256 a; a < 3; a++) {
            (int32 dx, int32 dy) = dirDelta(axes[a]);
            for (uint32 rng = 1; rng <= SHOOT_RANGE && rng < bestRng; rng++) {
                int32 tx = x + dx * int32(rng);
                int32 ty = y + dy * int32(rng);
                if (!inBounds(s.trk, tx, ty)) break;
                uint256 c = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                uint8 b = uint8(s.trk.tiles[c]);
                if (isCrate(b)) {
                    if (uint8(s.crateIntact[c]) != 0) {
                        // strictly-nearer wins; an equal range keeps the earlier
                        // (higher-priority) axis via the rng < bestRng loop bound
                        found = true; cell = c; bestRng = rng;
                        break;
                    }
                    // smashed crate = road; the shot passes through
                } else if (movementBlocking(b)) {
                    break; // walls and hurdles block the shot
                }
            }
        }
        if (found) range = bestRng;
    }

    /// DEATHMATCH cone scan (research/deathmatch.md, S-DM v1): the nearest LIVE
    /// rival CAR in the shooter's visibility cone — the PRE-move heading axis and
    /// both perpendiculars, backward excluded, per-axis outward to SHOOT_RANGE.
    /// Walls, hurdles, AND intact crates block the shot (all three are cover).
    /// Same axis/priority order as coneTarget (heading first, then left, then
    /// right; strictly-nearer wins via the rng < bestRng bound), so the car and
    /// crate scans agree on geometry. Returns the target CAR index; the caller
    /// falls back to coneTarget (crates) only when this misses. Callers gate on
    /// cfg.dmHp > 0, so this is never reached on the legacy path.
    function coneTargetDm(QRaceEngine.Sim memory s, uint256 shooter)
        internal pure returns (bool found, uint256 targetIdx, uint32 range)
    {
        QRaceEngine.Car memory sc = s.cars[shooter];
        uint8[3] memory axes = [sc.heading, leftOf(sc.heading), rightOf(sc.heading)];
        uint32 bestRng = type(uint32).max;
        for (uint256 a; a < 3; a++) {
            (int32 dx, int32 dy) = dirDelta(axes[a]);
            for (uint32 rng = 1; rng <= SHOOT_RANGE && rng < bestRng; rng++) {
                int32 tx = sc.x + dx * int32(rng);
                int32 ty = sc.y + dy * int32(rng);
                if (!inBounds(s.trk, tx, ty)) break;
                // a live rival car on this cell is the target (nearest on axis)
                bool carHere;
                uint256 ti;
                for (uint256 j; j < s.cars.length; j++) {
                    if (j == shooter) continue;
                    QRaceEngine.Car memory oc = s.cars[j];
                    if (oc.finished || oc.dmOut) continue;
                    if (oc.x == tx && oc.y == ty) { carHere = true; ti = j; break; }
                }
                if (carHere) { found = true; targetIdx = ti; bestRng = rng; break; }
                // otherwise the tile decides whether the shot travels further
                uint256 c = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                uint8 b = uint8(s.trk.tiles[c]);
                if (isCrate(b)) {
                    if (s.crateIntact.length != 0 && uint8(s.crateIntact[c]) != 0) break; // cover
                    // a smashed crate is road; the shot passes through
                } else if (movementBlocking(b)) {
                    break; // walls and hurdles block (cover)
                }
            }
        }
        if (found) range = bestRng;
    }

    /// LEGAL-ACTION MASK for a kind-3 decision (ShootingSim fix, 2026-09-05).
    /// Measured failure without it: after masked fire-column training (0x0F0),
    /// promoted children degraded 343-657 -> 896-911 on plain unseen ladders —
    /// strafe-fire columns carry their own move direction, so once trained in
    /// crate contexts they COMPETE in the 9-wide argmax on crate-free tracks and
    /// misroute the pet (freezing columns 0-3 protects weights, not behavior).
    /// And fire never learned its task (eval ~1000): exploration was diluted
    /// across always-legal-but-usually-pointless fires.
    /// Legality, computed per decision (<= 3 axis scans + 1 landing check, the
    /// same scans the tick-loop resolution runs):
    ///   bits 0-3  movement: ALWAYS legal.
    ///   bits 4-7  fire verbs: legal iff the VISIBILITY CONE holds an intact
    ///             crate in range (coneTarget found) — auto-aim, so the fire
    ///             decision is binary and a legal fire always lands.
    ///   bit 8     JUMP: legal iff the intermediate cell along heading is a
    ///             HURDLE and the 2-cell landing is in-bounds and not
    ///             wall/intact-crate/hurdle. Jump is the HURDLE verb (owner
    ///             2026-09-05): each verb owns a tile — FIRE<->crates,
    ///             JUMP<->hurdles — and the mask reads off the tile.
    /// Consequence: on plain lines (no crate in cone, no hurdle ahead) the legal
    /// set is exactly movement, so a promoted pet's behavior IS its movement
    /// policy; on gauntlet tracks, fire/jump exploration concentrates where the
    /// verbs actually apply.
    function legalMask9(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint16 mask) {
        QRaceEngine.Car memory car = s.cars[carIdx];
        mask = 0x000F; // movement always legal
        bool fireable;
        if (s.mode.entityFireRow) {
            // (FIRE,CAR) row on: fire is legal when a rival car OR a crate is in cone
            (bool carFound,,) = coneTargetDm(s, carIdx);
            if (carFound) fireable = true;
            else { (fireable,,) = coneTarget(s, car.x, car.y, car.heading); }
        } else {
            (fireable,,) = coneTarget(s, car.x, car.y, car.heading);
        }
        if (fireable) mask |= 0x00F0;
        // JUMP 8: hurdle intermediate + valid landing
        (int32 dx, int32 dy) = dirDelta(car.heading);
        int32 jx = car.x + dx * 2;
        int32 jy = car.y + dy * 2;
        if (inBounds(s.trk, jx, jy)) {
            // landing in-bounds on a straight line => the intermediate is too
            uint256 icell = uint256(int256(car.y + dy)) * s.trk.w + uint256(int256(car.x + dx));
            if (isHurdle(uint8(s.trk.tiles[icell]))) {
                uint256 jcell = uint256(int256(jy)) * s.trk.w + uint256(int256(jx));
                uint8 jb = uint8(s.trk.tiles[jcell]);
                bool intactCrate =
                    isCrate(jb) && s.crateIntact.length != 0 && uint8(s.crateIntact[jcell]) != 0;
                // L2 step 1: landing is legal iff the tile is not movement-
                // blocking (the affordance row admits a SMASHED fireable as road
                // by construction) and there is no INTACT crate on it. Byte-exact
                // with the old `(jb & F_WALL == 0 || isFireable(jb)) && !isHurdle`.
                if (!movementBlocking(jb) && !intactCrate) mask |= 0x0100;
            }
        }
    }

    // (epsPick9 / bestTie9 — the 9-wide twins — were folded into epsPick10 /
    // bestTie10 on 2026-10-04: a kind-3 legal set never holds bit 9.)

    /// S-DM2 DODGE THREAT (research/deathmatch.md #45): is car `i` currently in
    /// some LIVE rival's auto-aim cone — i.e. would a rival's fire hit it THIS
    /// tick? Computed from live positions/headings (not intent): a rival j
    /// threatens i iff coneTargetDm(j)'s nearest target IS i (same cover-blocking
    /// scan the fire path uses, so sense and the hit can never disagree). Drives
    /// both the dodge-threat SENSE (nnObserve, col 56) and dodge LEGALITY
    /// (legalMask10) — bounding dodge to threatened states so it can't spam.
    function threatened(QRaceEngine.Sim memory s, uint256 i) internal pure returns (bool) {
        QRaceEngine.Car memory ci = s.cars[i];
        if (ci.finished || ci.dmOut) return false;
        for (uint256 j; j < s.cars.length; j++) {
            if (j == i) continue;
            QRaceEngine.Car memory oc = s.cars[j];
            if (oc.finished || oc.dmOut) continue;
            (bool found, uint256 tgt,) = coneTargetDm(s, j);
            if (found && tgt == i) return true;
        }
        return false;
    }

    /// kind-4 legal mask: kind-3's legality (movement 0-3 always; fire 4-7 iff a
    /// car/crate is in cone; JUMP 8 iff a hurdle is jumpable) PLUS DODGE (bit 9)
    /// legal ONLY when this car is threatened (an enemy has it in cone this tick).
    function legalMask10(QRaceEngine.Sim memory s, uint256 carIdx) internal pure returns (uint16 mask) {
        mask = legalMask9(s, carIdx);
        if (s.mode.entityFireRow && threatened(s, carIdx)) mask |= 0x0200; // bit 9 = DODGE
    }

    /// kind-3 / kind-4 (9 / 10-action) twins of epsPick/bestTie, restricted to the LEGAL set:
    /// greedy scans only legal columns, and the explore draw is UNIFORM OVER THE
    /// LEGAL SET (not over 9), so exploration mass never leaks into un-takeable
    /// verbs. Movement is always legal, so the set is never empty.
    ///
    /// `focus` (MASKED-EXPLORE FOCUS, JumpSim fix 2026-09-05): the trainable
    /// subset (cfg.nnTrainMask & legal) during masked training, 0 otherwise.
    /// When nonzero, the explore draw comes from the focus set instead of the
    /// whole legal set. Rationale (measured): under mask 0x100 the jump verb is
    /// legal at only 1-2 states per track and a successful jump ends the race
    /// shortly after, so uniform-legal explore yields ~1-3 samples/race at high
    /// eps and ~0 at calm eps (probe: 0 jumps in 100 ticks at eps 15) — the
    /// column starves. And under a mask, a non-masked explore trains NOTHING
    /// (its step is skipped by trainStepMLP9), so it is pure trajectory noise —
    /// every explore might as well be a sample of the verb being raised.
    /// focus == 0 (mask 0, non-training, no legal masked verb) is bit-identical
    /// to the plain draw.
    function epsPick10(int8[10] memory q, uint32 seed, uint32 threshold, uint32 tieOff, uint16 legal, uint16 focus)
        internal pure returns (uint8)
    {
        unchecked {
            if (pseudoRandom(seed, 100) < threshold) {
                uint16 pool10 = legal;
                uint32 drawSeed = seed + 1;
                if (focus != 0) {
                    pool10 = focus;
                    drawSeed = seed + 5;
                }
                uint256 nn;
                for (uint256 i; i < 10; i++) if (pool10 & (uint16(1) << i) != 0) nn++;
                uint256 r = pseudoRandom(drawSeed, uint32(nn));
                for (uint256 i; i < 10; i++) {
                    if (pool10 & (uint16(1) << i) == 0) continue;
                    if (r == 0) return uint8(i);
                    r--;
                }
            }
            return bestTie10(q, seed + tieOff, legal);
        }
    }

    function bestTie10(int8[10] memory q, uint32 seed, uint16 legal) internal pure returns (uint8) {
        uint8[10] memory ties;
        uint256 count;
        int8 best;
        for (uint256 i; i < 10; i++) {
            if (legal & (uint16(1) << i) == 0) continue;
            if (count == 0 || q[i] > best) { best = q[i]; ties[0] = uint8(i); count = 1; }
            else if (q[i] == best) ties[count++] = uint8(i);
        }
        if (count == 1) return ties[0];
        return ties[pseudoRandom(seed, uint32(count))];
    }

    // ------------------------------------------------------------- movement
    /// contract.rs:1353-1410 — OOB clamps to the edge, wall tiles bounce back
    function calcNewPos(QRaceEngine.Trk memory t, int32 x, int32 y, uint8 action, uint8 moved)
        internal pure returns (int32 nx, int32 ny, bool hitWall)
    {
        (int32 dx, int32 dy) = dirDelta(action);
        nx = x + dx * int32(uint32(moved));
        ny = y + dy * int32(uint32(moved));
        if (!inBounds(t, nx, ny)) {
            hitWall = true;
            // Explicit per-action clamp (latent-aliasing fix, mirrors dirDelta):
            // action 3 clamps RIGHT; an unknown action (>= 4) does NOT clamp.
            // Unreachable today — dirDelta(>=4) returns (0,0), so nx/ny stay in
            // bounds and this branch is never taken for action >= 4.
            if (action == 0) ny = 0;
            else if (action == 1) ny = int32(uint32(t.h)) - 1;
            else if (action == 2) nx = 0;
            else if (action == 3) nx = int32(uint32(t.w)) - 1;
            if (nx < 0) nx = 0; if (ny < 0) ny = 0;
            if (nx >= int32(uint32(t.w))) nx = int32(uint32(t.w)) - 1;
            if (ny >= int32(uint32(t.h))) ny = int32(uint32(t.h)) - 1;
            uint8 cb = tileByte(t, nx, ny);
            // L2 step 1: a fireable tile is NEVER a movement wall — the
            // movementBlocking affordance row derives that from the bits, so
            // there is no per-site `!isFireable` exclusion any more.
            if (movementBlocking(cb)) { nx = x; ny = y; }
        } else {
            uint8 db = tileByte(t, nx, ny);
            // P3: a hurdle is NON-ENTERABLE for movement — wall-like bounce
            // (only JUMP crosses it, and only as the intermediate cell).
            // L2 step 1: a fireable tile must PASS calcNewPos so the contact-
            // smash block (simulateTick) can block+smash it — the
            // movementBlocking affordance row excludes fireables by
            // construction, so no per-site exclusion is needed. Byte-exact.
            if (movementBlocking(db)) {
                hitWall = true; nx = x; ny = y;
            }
        }
    }

    /// contract.rs:1413-1475 (damage tiles inert, matching the Rust TODO).
    /// `noFinish` (L2 step 2b): under the EVENT_COUNT win condition (harvest mode)
    /// a "finish" tile is only a BFS/progress anchor, NOT a racing goal — reaching
    /// it must not freeze the car (it would stop farming). Passed as
    /// winCondition == WIN_EVENT_COUNT from the one call site; false on every
    /// FINISH_ORDER / ELIMINATION path, so that behavior is byte-exact.
    function applyTileEffects(QRaceEngine.Car memory car, QRaceEngine.Trk memory t, int32 nx, int32 ny, bool noFinish) internal pure {
        uint8 b = tileByte(t, nx, ny);
        car.x = nx; car.y = ny;
        car.steps++;
        // P2: a car only ever lands on a crate cell AFTER it is smashed (intact
        // crates block entry, see simulateTick). A smashed crate is speed-1 road
        // with no finish/sticky bits.
        car.speed = isCrate(b) ? 1 : tileSpeed(b);
        if (!noFinish && TileTable.isFinish(b)) car.finished = true;
        if (TileTable.isSticky(b)) car.stuck = true;
    }

    /// RAM v1 (research/verb-frontier.md): is the cell behind a shove target FREE
    /// to receive the shoved car? Free = in bounds, not movement-blocking (walls +
    /// hurdles), not an intact crate (shove-into-hazard is blocked in v1), and
    /// unoccupied by any live car's CURRENT position AND any live car's PROPOSED
    /// destination this tick. The proposed-destination check guarantees the shoved
    /// car lands on a cell no one else contends, so a shove can never manufacture a
    /// collision-duel. Only ever called on the ramEnabled path.
    function _cellFreeForShove(QRaceEngine.Sim memory s, int32 bx, int32 by, int32[] memory nxA, int32[] memory nyA)
        internal pure returns (bool)
    {
        if (!inBounds(s.trk, bx, by)) return false;
        uint256 cell = uint256(int256(by)) * s.trk.w + uint256(int256(bx));
        uint8 b = uint8(s.trk.tiles[cell]);
        if (movementBlocking(b)) return false;
        if (isCrate(b) && s.crateIntact.length != 0 && uint8(s.crateIntact[cell]) != 0) return false;
        for (uint256 c; c < s.cars.length; c++) {
            QRaceEngine.Car memory cc = s.cars[c];
            if (cc.finished || cc.dmOut) continue;
            if (cc.x == bx && cc.y == by) return false;      // currently occupied
            if (nxA[c] == bx && nyA[c] == by) return false;  // someone else moving there
        }
        return true;
    }

    // ------------------------------------------------------------------ tick
    /// contract.rs:954-1122 with the D1 index fix
    function simulateTick(QRaceEngine.Sim memory s) internal view {
        uint256 n = s.cars.length;
        bool[] memory wasStuck = new bool[](n);
        uint8[] memory actions = new uint8[](n);
        int32[] memory nxA = new int32[](n);
        int32[] memory nyA = new int32[](n);
        bool[] memory hwA = new bool[](n);
        // D12: observations are snapshotted BEFORE anyone moves, so the
        // training history stores the exact state each action was chosen from
        // (the third loop below runs after earlier-indexed cars have moved).
        uint32[] memory obsA = new uint32[](n);
        uint32[] memory extA = new uint32[](n); // NN cars' ext observation
        // P2: crate cells to smash AFTER this loop. Deferring the overlay clear
        // keeps loop1 order-independent (every car observes the tick-start crate
        // state) and makes the smash take effect "next tick", as spec'd. Empty
        // path on crate-free tracks. Sized 2*n: a P3 strafe-fire car can record
        // up to TWO smashes in one tick (the fired crate along heading AND a
        // distinct contact-smash at its move destination).
        uint256[] memory smashCells = new uint256[](2 * n);
        uint256 smashLen;
        // S-DM2: deferred deathmatch fire INTENT. In dmMode a car's fire hit is
        // NOT applied inline (that made entrant 0 always win — the killing hit
        // resolves in car-index order, so a mutual kill is impossible and the
        // lower index wins every mirror duel, finding #45). Instead loop1 RECORDS
        // (shooter -> target); a separate pass below resolves the hits in a
        // per-tick SEED-DERIVED order (the fairness fix) and honours DODGE.
        bool[] memory firedDm = new bool[](n);
        uint256[] memory fireTarget = new uint256[](n);
        bool[] memory stunnedTick = new bool[](n); // S-DM2: car i was stunned this tick

        for (uint256 i; i < n; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            car.hitWall = false; // reset_car_state_for_tick
            car.crateSmash = false;
            car.harvested = false; // L2 step 2b per-tick harvest flag
            car.delivered = false; // CARRY v1 per-tick deposit flag
            car.hitDealt = false; // deathmatch per-tick fire-hit flag
            car.dmDodge = false;  // S-DM2 per-tick dodge flag
            car.defTick = 0;      // S-DM2 per-tick defensive-credit code
            wasStuck[i] = car.stuck;
            // A finished OR eliminated (dmOut) car freezes in place and takes no
            // turn. dmOut is only ever set in dmMode, so this is byte-exact legacy.
            if (car.finished || car.dmOut) { nxA[i] = car.x; nyA[i] = car.y; continue; }
            if (car.kind != 0 && car.kind <= 2 && _plainSenses(s)) {
                // GAS-OPT (2026-10-04): no overlay can apply (no crates, plots,
                // carry, opponent sense, world plane) and NN kinds 1-2 add no verb
                // senses, so raceStateHash == stateHash and nnObserve is the
                // Tier-A speed buckets of the SAME four cells — one fused scan.
                (obsA[i], extA[i]) = _plainSense(s, car);
            } else {
                obsA[i] = raceStateHash(s, i);
                if (car.kind != 0) extA[i] = nnObserve(s, i);
            }
            if (car.stuck) { nxA[i] = car.x; nyA[i] = car.y; continue; }
            // S-DM2 STUN: the tick after a DODGE, the car cannot move or fire (the
            // mandatory tradeoff). It still records history (as a dodge step, so
            // any hit it takes while stunned back-presses the dodge column) and is
            // fully vulnerable. One tick only. ELIMINATION + kind-4 only.
            if (s.mode.entityFireRow && car.dmStun) {
                nxA[i] = car.x; nyA[i] = car.y;
                car.dmStun = false;
                stunnedTick[i] = true;
                continue;
            }
            // SCRIPTED car past the end of its script: it HOLDS its cell (no
            // action, no move — like a stuck turn; it still blocks/contends).
            if (car.kind == SCRIPTED_KIND && s.tick >= car.scriptMoves) {
                nxA[i] = car.x; nyA[i] = car.y;
                continue;
            }
            uint8 act = chooseAction(s, i, obsA[i], extA[i]);
            actions[i] = act;
            car.lastAction = act;
            if (act == 8) {
                // P3 JUMP (kind-3 only, the HURDLE verb): hop EXACTLY 2 cells
                // along heading (speed does not scale it; heading unchanged —
                // jump is exclusive). The INTERMEDIATE cell must be a HURDLE to
                // cross — walls stay absolute, a wall intermediate bounces
                // (hitWall). The DESTINATION must be in-bounds and not wall/
                // intact-crate/hurdle, else the jump bounces. Selection can only
                // pick a legal jump (legalMask9 checks the same conditions), so
                // the bounce path is defense-in-depth.
                nxA[i] = car.x; nyA[i] = car.y;
                (int32 hdx, int32 hdy) = dirDelta(car.heading);
                int32 jx = car.x + hdx * 2;
                int32 jy = car.y + hdy * 2;
                bool ok = inBounds(s.trk, jx, jy);
                if (ok) {
                    uint256 icell =
                        uint256(int256(car.y + hdy)) * s.trk.w + uint256(int256(car.x + hdx));
                    if (!isHurdle(uint8(s.trk.tiles[icell]))) ok = false; // hurdle-or-bounce
                }
                if (ok) {
                    uint256 cell = uint256(int256(jy)) * s.trk.w + uint256(int256(jx));
                    uint8 b = uint8(s.trk.tiles[cell]);
                    bool intactCrate =
                        isCrate(b) && s.crateIntact.length != 0 && uint8(s.crateIntact[cell]) != 0;
                    // L2 step 1: a smashed fireable is valid road by the
                    // movementBlocking affordance row; an INTACT crate still
                    // blocks the landing. Byte-exact with the old inline check.
                    if (movementBlocking(b) || intactCrate) ok = false;
                }
                if (ok) { nxA[i] = jx; nyA[i] = jy; }
                else { hwA[i] = true; } // bounce
            } else if (act == 9) {
                // S-DM2 DODGE (kind-4 only): spend the turn defending. The car
                // does NOT move and does NOT fire; every incoming hit this tick is
                // negated (the fire-resolution pass reads dmDodge), and the car is
                // STUNNED next tick. Heading unchanged. Legality (legalMask10)
                // only offers dodge when threatened, so this branch is never a
                // wasted no-op — a hit was incoming.
                nxA[i] = car.x; nyA[i] = car.y;
                car.dmDodge = true; // negate incoming hits this tick
                car.dmStun = true;  // stun NEXT tick (the tradeoff)
            } else {
                // Movement (0-3) OR move-and-fire (4-7): a COMPOSITE verb. For
                // 4-7, the FIRE resolves FIRST via cone auto-aim on the PRE-move
                // heading (coneTarget: nearest intact crate across heading +
                // perpendiculars, backward excluded; walls/hurdles block; ties
                // heading-first then left then right). The shooter gets the
                // crateSmash bit and the smash lands next tick via the deferred
                // smashCells path. Firing is never a lost tick — the move still
                // happens (selection only offers fire when a target exists, so a
                // fire always lands; the found-check is defense-in-depth).
                if (act >= 4) {
                    // DEATHMATCH: a rival car in the cone is the target BEFORE any
                    // crate. The hit is RECORDED here (against the tick-start
                    // positions, order-independent) and APPLIED in the seed-ordered
                    // resolution pass below — never a duel. Only when no car is in
                    // cone does the shot fall back to the (inline, deferred) crate
                    // smash. (FIRE,CAR) row off skips straight to the crate path
                    // => byte-exact.
                    bool deferredDm;
                    if (s.mode.entityFireRow) {
                        (bool carHit, uint256 tIdx,) = coneTargetDm(s, i);
                        if (carHit) { firedDm[i] = true; fireTarget[i] = tIdx; deferredDm = true; }
                    }
                    if (!deferredDm) {
                        (bool fireHit, uint256 fcell,) = coneTarget(s, car.x, car.y, car.heading);
                        if (fireHit) {
                            car.crateSmash = true;
                            smashCells[smashLen++] = fcell;
                        }
                    }
                }
                // THEN move d (d == act for movement; act-4 for strafe-fire). The
                // heading updates to d AFTER firing (so a strafe fires along the
                // OLD heading and turns to face the new one).
                uint8 d = act < 4 ? act : act - 4;
                car.heading = d;
                (nxA[i], nyA[i], hwA[i]) = calcNewPos(s.trk, car.x, car.y, d, car.speed);
                // P2 contact-smash: moving INTO an intact crate cell smashes it
                // (recorded, cleared after this loop) and blocks the move this
                // tick — the car stays put, flagged distinctly (crateSmash,
                // replay bit3; NO hitWall, so no -8 training penalty). calcNewPos
                // only checks the destination, so a speed>=2 hop never smashes an
                // INTERMEDIATE crate — that latent behaviour is preserved.
                if (s.crateIntact.length != 0 && (nxA[i] != car.x || nyA[i] != car.y)) {
                    uint256 dcell = uint256(int256(nyA[i])) * s.trk.w + uint256(int256(nxA[i]));
                    if (isCrate(uint8(s.trk.tiles[dcell])) && uint8(s.crateIntact[dcell]) != 0) {
                        nxA[i] = car.x; nyA[i] = car.y; // move blocked
                        hwA[i] = false;                 // a crate smash, not a wall bounce
                        car.crateSmash = true;
                        smashCells[smashLen++] = dcell;
                    }
                }
            }
        }
        // Apply the deferred smashes now that every car has observed and chosen
        // against the tick-start crate state.
        for (uint256 k; k < smashLen; k++) s.crateIntact[smashCells[k]] = 0;
        // TEAM crate credit: record the tick's total smash count so every car's
        // step-i reward can be paid for all smashes at tick i. smashPerTick is
        // only allocated when team credit is active, so this no-ops otherwise.
        if (s.smashPerTick.length != 0) s.smashPerTick[s.tick] = uint16(smashLen);

        // S-DM2 DEATHMATCH FIRE RESOLUTION (fairness fix + dodge). Apply the
        // recorded car-hits in a per-tick SEED-DERIVED order (a rotation keyed off
        // mixSeed(seed, tick)), decoupled from car-index order so the killing hit
        // is not owned by entrant 0 every mirror duel (finding #45). A shooter
        // killed earlier THIS tick (by the order) cannot land its shot; a DODGING
        // target negates the incoming hit (no damage, no credit) — the dodger is
        // paid, the shooter wasted its turn. Runs only when the (FIRE,CAR) row is
        // on, so every FINISH_ORDER path is untouched. NB: the seed-rotation math
        // itself is a DELIVERY-GEOMETRY primitive and stays engine truth (memo);
        // the mode only decides WHETHER it runs.
        if (s.mode.entityFireRow && n > 0) _dmResolve(s, firedDm, fireTarget, nxA, nyA);

        // ---- RAM / SHOVE resolution (research/verb-frontier.md, RAM v1) -------
        // Mode-gated: ramEnabled off => the whole pass is skipped => byte-exact
        // (no nxA/nyA mutated beyond the legacy path, no rps entry emitted or
        // reordered). When ON, a car that MOVED (action 0-7; position actually
        // changed) into the cell held by a STATIONARY live rival SHOVES that rival
        // ONE cell along the mover's heading iff the cell behind it is FREE (in
        // bounds, not movement-blocking, no intact crate, unoccupied by any live
        // car's current OR proposed cell); otherwise the move just STOPS (the v1
        // legacy behavior — no shove, no damage). This resolves ENTIRELY in
        // movement and NEVER enters the collision-duel machinery (mirrors the dm
        // fire pass, finding #45): a successful shove leaves the mover and the
        // shoved car in DISTINCT cells, and the shove cell is proven unique, so the
        // pairwise duel loop below never fires on them. Shove-into-hazard DAMAGE is
        // a deathmatch-only follow-up (deferred); shoved cars take no damage here.
        // Enemy-ahead SENSE is the EXISTING D12 opponentSense flag-5 route nibble —
        // ZERO new sense channels spent (verb-frontier budget). Deterministic
        // tie-break for simultaneous rams of one target: ascending car INDEX (the
        // lowest-index rammer lands the shove; the vacated cell is then contested
        // by the normal collision rule). Justification: matches the collision
        // loop's i<j "first entrant resolves first" convention and the D8 ranking
        // tie-break; a two-sided ram of one stationary target is a rare geometric
        // coincidence, not the every-tick killing-blow event #45's seat-bias fix
        // addressed, so it cannot produce a systematic seat win.
        if (s.mode.ramEnabled) {
            bool[] memory rammedTgt = new bool[](n);
            for (uint256 a; a < n; a++) {
                QRaceEngine.Car memory mover = s.cars[a];
                if (mover.finished || mover.dmOut) continue;
                if (actions[a] > 7) continue;                          // jump/dodge cannot ram
                if (nxA[a] == mover.x && nyA[a] == mover.y) continue;  // didn't move -> no ram
                for (uint256 b; b < n; b++) {
                    if (b == a || rammedTgt[b]) continue;
                    QRaceEngine.Car memory tgt = s.cars[b];
                    if (tgt.finished || tgt.dmOut) continue;
                    if (tgt.x != nxA[a] || tgt.y != nyA[a]) continue; // not in A's target cell
                    if (nxA[b] != tgt.x || nyA[b] != tgt.y) break;    // target vacating -> no ram
                    (int32 hdx, int32 hdy) = dirDelta(mover.heading); // move heading (act 0-7 -> 0-3)
                    int32 bx = tgt.x + hdx;
                    int32 by = tgt.y + hdy;
                    if (_cellFreeForShove(s, bx, by, nxA, nyA)) {
                        nxA[b] = bx; nyA[b] = by;     // shove B one cell along A's heading
                        rammedTgt[b] = true;          // B already moved this tick — no double-shove
                        s.cars[a].rams++;             // credit the shove to the rammer
                        // A proceeds into B's old cell: nxA[a]/nyA[a] unchanged.
                    } else {
                        nxA[a] = mover.x; nyA[a] = mover.y; // behind blocked -> A stops (v1)
                    }
                    break; // at most one ram target per mover
                }
            }
        }

        // ---- DRAFT / SLIPSTREAM resolution (research/verb-frontier.md, DRAFT v1) --
        // Mode-gated: draftEnabled off => the whole pass is skipped => byte-exact
        // (no nxA/nyA mutated beyond the legacy/RAM path, no rps entry emitted or
        // reordered). When ON, a car that MOVED (action 0-7; position actually
        // changed) while TUCKED behind a live rival gets the SLIPSTREAM bonus: it
        // advances ONE extra cell along its heading beyond its landing cell iff that
        // cell is FREE (the RAM free-cell test _cellFreeForShove: in bounds, not
        // movement-blocking, no intact crate, unoccupied by any live car's CURRENT
        // OR proposed cell); otherwise the move is unchanged (the v1 no-op — no
        // bonus, no tally). "Tucked" = a live rival occupies the cell exactly
        // `speed` cells ahead on the mover's heading — THE SAME cell the D12
        // opponentSense flag-5 overlay lights (raceStateHash), read against the SAME
        // tick-start rival positions the observation snapshot (obsA) used — so the
        // pocket the pet SENSED is exactly the pocket that pays. ZERO new sense
        // channels, ZERO new action column, ZERO reward event: the tempo IS the
        // reward (the extra cell lands the drafter closer to the finish, reinforced
        // by the existing finish-order/progress signal). Unlike RAM's forward-shove
        // (which pushes the rival further ahead and cannot overtake), the slipstream
        // CAN overtake — the drafter ends one cell PAST the rival's pocket. The
        // advance resolves ENTIRELY in movement BEFORE the collision loop, so a
        // drafter that overtakes into a contested cell still duels by the normal
        // rule (a slipstream is a tempo edge, never a collision bypass). Placed
        // AFTER the RAM pass so ram+draft compose deterministically (draft reads the
        // post-RAM nxA base); v1 measures them independently (draft on, ram off).
        // No tie-break needed — DRAFT never contends a cell between two movers (the
        // free-cell test rejects any cell another car's current/proposed occupies),
        // so distinct drafters always extend into distinct cells.
        if (s.mode.draftEnabled) {
            for (uint256 a; a < n; a++) {
                QRaceEngine.Car memory mover = s.cars[a];
                if (mover.finished || mover.dmOut) continue;
                if (actions[a] > 7) continue;                          // jump/dodge cannot draft
                if (nxA[a] == mover.x && nyA[a] == mover.y) continue;  // didn't move -> no draft
                if (!_tucked(s, a)) continue;
                (int32 hdx, int32 hdy) = dirDelta(mover.heading);
                int32 ex = nxA[a] + hdx;   // one cell past the landing cell, along heading
                int32 ey = nyA[a] + hdy;
                if (_cellFreeForShove(s, ex, ey, nxA, nyA)) {
                    nxA[a] = ex; nyA[a] = ey; // slipstream: +1 cell along heading
                    s.cars[a].drafts++;       // credit the draft to the tucked mover
                }
            }
        }

        // collisions among unfinished cars (D2); RPS loser stays in place
        bool[] memory resolved = new bool[](n);
        for (uint256 i; i < n; i++) {
            // dmOut cars no longer collide/block (deathmatch); dmOut is only set
            // in dmMode, so the collision-duel machinery is byte-exact legacy off.
            if (s.cars[i].finished || s.cars[i].dmOut || resolved[i]) continue;
            for (uint256 j = i + 1; j < n; j++) {
                if (s.cars[j].finished || s.cars[j].dmOut || resolved[j]) continue;
                if (nxA[i] == nxA[j] && nyA[i] == nyA[j]) {
                    // D15: contested tile inside the finish no-contact zone —
                    // both cars proceed (overlap allowed), no duel, no event.
                    if (s.cfg.noContactTiles != 0
                        && uint256(s.trk.fastest) - uint256(progressAt(s.trk, nxA[i], nyA[i]))
                            < s.cfg.noContactTiles) continue;
                    uint8 pi = progressAt(s.trk, s.cars[i].x, s.cars[i].y);
                    uint8 pj = progressAt(s.trk, s.cars[j].x, s.cars[j].y);
                    bool firstWins;
                    if (s.cfg.contentionMode == 1 && pi != pj) {
                        firstWins = pi > pj; // D14: the earned lead converts
                    } else {
                        uint32 duelSeed;
                        unchecked { duelSeed = mixSeed(s.cfg.seed, uint32(uint256(s.tick) * 131 + i * 17 + j)); }
                        firstWins = _duel(s, i, j, duelSeed);
                    }
                    uint256 loser = firstWins ? j : i;
                    nxA[loser] = s.cars[loser].x; nyA[loser] = s.cars[loser].y;
                    resolved[i] = true; resolved[j] = true;
                    uint8 wByte = uint8(firstWins ? i : j);
                    uint8 lByte = uint8(loser);
                    if (s.cfg.meritTrace && pi != pj) {
                        wByte |= 0x80;
                        if (firstWins == (pi > pj)) lByte |= 0x80;
                    }
                    s.rps[s.rpsLen++] = bytes1(uint8(s.tick));
                    s.rps[s.rpsLen++] = bytes1(wByte);
                    s.rps[s.rpsLen++] = bytes1(lByte);
                }
            }
        }

        for (uint256 i; i < n; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            // A finished or (dm) eliminated car takes no step: no history, no
            // tile effect, no steps++. dmOut only set in dmMode -> legacy exact.
            if (car.finished || car.dmOut) continue;
            bool hitWall = !wasStuck[i] && hwA[i];
            // L2 step 2b PLOT CONTACT (research/coop-farming.md): the plot STATE
            // MACHINE's CONTACT transitions, applied when a car ENTERS a plot cell
            // (position changed — a camped car does not re-trigger, so the ripen
            // TIMER forces routing away and back). Non-blocking, so unlike the
            // crate contact-smash the move is NOT reverted; the car lands on the
            // plot. Read against tick-start plot state (plotStateAt): tended is set
            // this tick with tendTick, ripe is derived from a PRIOR tend, and at
            // most one car lands per cell (collisions resolved), so this is order-
            // independent across cars. No-op on plot-free tracks (plotState empty).
            if (s.plotState.length != 0 && (nxA[i] != car.x || nyA[i] != car.y)) {
                uint256 pcell = uint256(int256(nyA[i])) * s.trk.w + uint256(int256(nxA[i]));
                if (isPlot(uint8(s.trk.tiles[pcell]))) {
                    uint8 pst = plotStateAt(s, pcell);
                    if (pst == P_UNTENDED) {
                        s.plotState[pcell] = bytes1(P_TENDED);      // CONTACT: untended -> tended
                        s.plotTendTick[pcell] = s.tick;             // start the ripen TIMER
                    } else if (pst == P_RIPE) {
                        s.plotState[pcell] = bytes1(P_HARVESTED);   // CONTACT: ripe -> harvested
                        car.harvested = true;                       // -> histHarvest (individual credit)
                        car.harvests++;                             // cumulative (EVENT_COUNT readout)
                        // Reuse the crate replay bit3 for the HARVEST event on a
                        // plot-only track (writeSnapshot needs no new offset; a
                        // harvest track has no crate smashes, so bit3 == harvest).
                        if (s.crateIntact.length == 0) car.crateSmash = true;
                        // TEAM harvest credit: count this tick's harvests (no-op
                        // unless the TEAM payee armed harvestPerTick).
                        if (s.harvestPerTick.length != 0) s.harvestPerTick[s.tick]++;
                        // HARVEST WORK DONE (2026-10-03, research/campaign-trials.md
                        // s23): the CARRY rule's twin — an EVENT_COUNT car that
                        // empties the field can never score again, so it is DONE
                        // (stops like a finisher; WORK DONE earns the finish bonus).
                        if (s.mode.winCondition == WIN_EVENT_COUNT && fieldDone(s)) car.finished = true;
                    }
                }
            }
            // CARRY v1 CONTACT (research/verb-frontier.md): the pickup/drop
            // resolution, applied when a car ENTERS a new cell (same position-
            // changed gate as PLOT — a camped car does not re-trigger). ZERO new
            // action: drive onto an item tile with EMPTY hands -> auto-pickup; drive
            // onto a deposit tile while HOLDING -> auto-drop + EV_DELIVER. Non-
            // blocking (nxA/nyA NOT reverted; both tiles are road). Gated on
            // carryEnabled (itemPresent allocated only then), so every legacy / plot
            // / dm path is byte-exact. Item and deposit tiles are disjoint bytes,
            // mutually exclusive with plots, so order vs the plot block is moot.
            if (s.mode.carryEnabled && (nxA[i] != car.x || nyA[i] != car.y)) {
                uint256 ccell = uint256(int256(nyA[i])) * s.trk.w + uint256(int256(nxA[i]));
                uint8 cb = uint8(s.trk.tiles[ccell]);
                uint256 li = itemLayer(s, i) + ccell; // PER-CAR ITEMS: the picker's own layer
                if (!car.carrying && isPickupItem(cb)
                        && s.itemPresent.length != 0 && uint8(s.itemPresent[li]) != 0) {
                    car.carrying = true;             // PICKUP: empty hands -> holding
                    s.itemPresent[li] = 0;           // item consumed (v1 = no respawn), this car's copy only
                    car.pickups++;
                } else if (car.carrying && isDeposit(cb)) {
                    car.carrying = false;            // DROP: holding -> empty hands
                    car.delivered = true;            // -> histDeliver (individual credit)
                    car.delivers++;                  // cumulative (EVENT_COUNT readout)
                    // Reuse the crate replay bit3 for the DELIVER event on a carry-
                    // only track (no crate smashes / plot harvests, so bit3 ==
                    // deliver — writeSnapshot needs no new offset).
                    if (s.crateIntact.length == 0 && s.plotState.length == 0) car.crateSmash = true;
                    // TEAM deliver credit: count this tick's deliveries (no-op unless
                    // the TEAM payee armed deliverPerTick).
                    if (s.deliverPerTick.length != 0) s.deliverPerTick[s.tick]++;
                    // WORK DONE (2026-09-30, research/dailies-difficulty.md §5): with
                    // empty hands and no item left in its layer this car can never
                    // score again (v1 items do not respawn) -> it is DONE: it stops
                    // like a finisher (no moves, no history). Without it an EVENT_
                    // COUNT race runs every car to maxTicks, and the dead-end tail
                    // (tens of wall-bump steps after the last delivery) is the bulk
                    // of every NN training race — the shared weights learned "bump
                    // the corridor wall" and unlearned delivering (measured: R0-only
                    // NN training fell from 28 to 5 deliveries / 40 races; with the
                    // rule 40/40). Tallies are unchanged (nothing was left to score).
                    if (itemsLeft(s, i) == 0) car.finished = true;
                }
            }
            // S-DM2 knife-edge knob: when dmStunNoHist, a stun tick records NO
            // history (the dodge column is not back-pressed by the hit taken while
            // stunned). Default (false) records it as a dodge step. Only ever true
            // in the measurement harness.
            if (s.cfg.training && !(s.cfg.dmStunNoHist && stunnedTick[i])) {
                car.histHash[car.histLen] = obsA[i];
                if (car.kind != 0) car.histExt[car.histLen] = extA[i];
                // Kind-3 folds the TRUE per-step hitWall into histAct bit 7
                // (actions use only the low nibble): the aligned kind-3 reward
                // needs it, and the history stores nothing else per-step. The
                // P1 final-flag quirk stays for kinds 0/1/2 (parity-locked).
                // Stripped with & 0x0F / read with & 0x80 in applyQUpdates.
                car.histAct[car.histLen] =
                    car.kind >= 3 ? car.lastAction | (hitWall ? 0x80 : 0) : car.lastAction;
                car.histTile[car.histLen] = uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)));
                // INDIVIDUAL crate credit: record whether THIS car smashed this
                // tick. histCrate is only allocated when cfg.crateReward != 0,
                // so this no-ops on the legacy/byte-exact path.
                if (car.histCrate.length != 0) car.histCrate[car.histLen] = car.crateSmash ? 1 : 0;
                // DEATHMATCH individual hit credit: record whether THIS car
                // landed a fire hit this tick. histHit is only allocated when
                // dmHp>0 && hitReward!=0, so this no-ops on every other path.
                if (car.histHit.length != 0) car.histHit[car.histLen] = car.hitDealt ? 1 : 0;
                // S-DM2 defensive credit: 1 = took a hit, 2 = dodged one. Only
                // allocated when dmHp>0 && hitPenalty!=0, so no-op elsewhere.
                if (car.histDef.length != 0) car.histDef[car.histLen] = car.defTick;
                // L2 step 2b INDIVIDUAL harvest credit: record whether THIS car
                // harvested this tick. histHarvest is only allocated when
                // harvestReward != 0, so this no-ops on every other path.
                if (car.histHarvest.length != 0) car.histHarvest[car.histLen] = car.harvested ? 1 : 0;
                // CARRY v1 INDIVIDUAL deliver credit: record whether THIS car
                // delivered this tick. histDeliver is only allocated when
                // deliverReward != 0, so this no-ops on every other path.
                if (car.histDeliver.length != 0) car.histDeliver[car.histLen] = car.delivered ? 1 : 0;
                car.histLen++;
            }
            car.hitWall = hitWall;
            applyTileEffects(car, s.trk, nxA[i], nyA[i], s.mode.winCondition == WIN_EVENT_COUNT);
            if (wasStuck[i]) car.stuck = false; // skip exactly one turn
        }
    }

    /// The race tick loop (formerly inline in QRaceEngine.runRace) — the rules
    /// MODULE ENTRY POINT. STATICCALLed by QRaceRunner via the memory-image
    /// handoff: calldata = selector | BrainStore | simPtr | len | image[len].
    /// Returns the raw image bytes (no ABI encoding). Every module version
    /// implements this exact signature.
    function loop(uint256 bs, uint256 simPtr, uint256 len) external view {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        s.brainStore = address(uint160(bs)); // read-only brain source for the whole tick path
        // WIN-CONDITION termination: the race ends when every car is done. Under
        // FINISH_ORDER "done" == finished; under ELIMINATION a car is also done
        // once eliminated (dmOut). Byte-exact with the old `!finished && !dmOut`
        // because dmOut can only ever be set under ELIMINATION (the fire pass is
        // entityFireRow-gated), so the `elim &&` term never changes the result.
        bool elim = s.mode.winCondition == WIN_ELIMINATION;
        // L2 step 2b: EVENT_COUNT runs the FULL maxTicks unless every car is DONE:
        // its finish tile is disarmed (noFinish), so the only way a car finishes
        // there is WORK DONE — CARRY (empty hands, empty item layer) or HARVEST
        // (the field emptied, 2026-10-03) — a car that can never score again.
        uint256 n = s.cars.length;
        // A NON-training race's Q-row cache is tick-frame memory: the runner
        // never reads it back (it only feeds applyQUpdates' bootstrap), so it
        // is allocated here, outside the image, exactly as the runner allocates
        // it for training races (zeroed, 2 x maxTicks rows).
        bool localCache = !s.cfg.training && !s.keepCache; // resumable races bring their own
        if (localCache) {
            for (uint256 i; i < n; i++) {
                QRaceEngine.Car memory car = s.cars[i];
                car.cacheHash = new uint32[](s.cfg.maxTicks * 2);
                car.cacheQ = new uint256[](s.cfg.maxTicks * 2);
                if (car.kind != 0) car.cacheExt = new uint32[](s.cfg.maxTicks * 2);
            }
        }
        while (s.tick < s.cfg.maxTicks) {
            bool allDone = true;
            for (uint256 i; i < n; i++) if (!s.cars[i].finished && !(elim && s.cars[i].dmOut)) { allDone = false; break; }
            if (allDone) break;
            // GAS-OPT (2026-10-04): a tick's scratch allocations (simulateTick's
            // per-car arrays, activeFrom lists, q / h rows) are dead once it
            // returns — nothing it allocates is stored into the race state, the
            // caches hold packed values — so the next tick reuses that memory
            // instead of expanding it (every `new` zero-fills its block).
            uint256 tickFmp;
            assembly ("memory-safe") { tickFmp := mload(0x40) }
            simulateTick(s);
            assembly ("memory-safe") { mstore(0x40, tickFmp) }
            s.tick++;
            writeSnapshot(s);
        }
        if (localCache) {
            // MEMORY-IMAGE INVARIANT: point the tick-frame caches back at the
            // canonical empty array (0x60) before handing the image back, so no
            // field of the returned image refers outside it.
            uint32[] memory none32;
            uint256[] memory none256;
            for (uint256 i; i < n; i++) {
                QRaceEngine.Car memory car = s.cars[i];
                car.cacheHash = none32;
                car.cacheQ = none256;
                car.cacheExt = none32;
            }
        }
        imgReturn(len);
    }

    /// S-DM2 deathmatch fire resolution (moved out of simulateTick verbatim —
    /// its own frame keeps the tick loop's stack shallow; see simulateTick).
    function _dmResolve(
        QRaceEngine.Sim memory s, bool[] memory firedDm, uint256[] memory fireTarget,
        int32[] memory nxA, int32[] memory nyA
    ) internal pure {
        uint256 n = s.cars.length;
        uint256 off;
        unchecked { off = uint256(mixSeed(s.cfg.seed, uint32(s.tick))) % n; }
        for (uint256 kk; kk < n; kk++) {
            uint256 si = (kk + off) % n;
            if (!firedDm[si]) continue;
            QRaceEngine.Car memory sh = s.cars[si];
            if (sh.dmOut || sh.finished) continue; // shooter killed earlier this tick
            uint256 ti = fireTarget[si];
            QRaceEngine.Car memory tg = s.cars[ti];
            if (tg.dmOut || tg.finished) continue; // target already dead -> miss
            if (tg.dmDodge) {
                tg.defTick = 2; // dodged an incoming hit -> +hitPenalty credit
                continue;       // hit negated; shooter gets no credit
            }
            sh.crateSmash = true; // replay bit3 (a dm hit)
            sh.hitDealt = true;   // -> histHit (offense credit)
            sh.hits++;            // cumulative accessor tally
            tg.defTick = 1;       // took a hit -> -hitPenalty credit
            if (tg.hp > 0) {
                tg.hp--;
                if (tg.hp == 0) {
                    tg.dmOut = true;
                    tg.outTick = s.tick + 1; // 1-based ticks-to-kill
                    nxA[ti] = tg.x; nyA[ti] = tg.y; // freeze now
                }
            }
        }
    }

    /// DRAFT v1 "tucked" test (moved out of simulateTick's draft pass
    /// verbatim — its own frame keeps the tick loop's stack shallow): a live
    /// rival occupies the slipstream pocket, the flag-5 cell `speed` ahead on
    /// the mover's heading, at the tick-start positions.
    function _tucked(QRaceEngine.Sim memory s, uint256 a) internal pure returns (bool) {
        QRaceEngine.Car memory mover = s.cars[a];
        (int32 hdx, int32 hdy) = dirDelta(mover.heading);
        // the slipstream pocket: the flag-5 cell, `speed` ahead on heading
        int32 px = mover.x + hdx * int32(uint32(mover.speed));
        int32 py = mover.y + hdy * int32(uint32(mover.speed));
        for (uint256 b; b < s.cars.length; b++) {
            if (b == a) continue;
            QRaceEngine.Car memory rv = s.cars[b];
            if (rv.finished || rv.dmOut) continue;
            if (rv.x == px && rv.y == py) return true; // rival in the pocket
        }
        return false;
    }

    /// Collision duel (D3/D16/D17) against the race's DUEL OVERLAY (Sim.duelOv,
    /// inside the image): each car id's duel brains are loaded from the
    /// BrainStore on its first duel of the race and every later read/learn
    /// hits the overlay, so in-race learning is seen by later duels exactly as
    /// the old in-place storage writes were; the engine commits the overlay
    /// after the race. On the race path the D17 random/freeze/force harness
    /// knobs are always zero, so only the per-side noLearn bits
    /// (cfg.noLearnMask) are packed into `opts` (see QRulesV1Duel).
    function _duel(QRaceEngine.Sim memory s, uint256 i, uint256 j, uint32 seed)
        internal view returns (bool aWins)
    {
        uint256 opts = uint256(s.cfg.duelGame) | (s.cfg.bo3Duels ? uint256(1) << 8 : 0)
            | (uint256((s.duelNoLearnMask >> i) & 1) << 36) | (uint256((s.duelNoLearnMask >> j) & 1) << 37);
        // a SCRIPTED side plays its authored per-round duel choices (and never
        // learns; its record is never committed) — see _scriptDuel
        if (s.cars[i].kind == SCRIPTED_KIND) opts |= (uint256(1) << 38) | (_scriptDuel(s, i) << 96);
        if (s.cars[j].kind == SCRIPTED_KIND) opts |= (uint256(1) << 39) | (_scriptDuel(s, j) << 160);
        uint256 ka = _ovSlot(s, s.cars[i].id);
        uint256 kb = _ovSlot(s, s.cars[j].id);
        opts |= (uint256(seed) << 40) | (uint256(s.cars[i].rpsLastOpp) << 72)
            | (uint256(s.cars[j].rpsLastOpp) << 80) | (ka == kb ? uint256(1) << 88 : 0);
        // Raw STATICCALL of the pure duel library on the two overlay entries in
        // place — ABI-identical to QRulesV1Duel.duel(uint256[7],uint256[7],
        // uint256), without the codec's stack cost inside the tick loop.
        uint256[] memory ov = s.duelOv;
        address lib = address(QRulesV1Duel);
        bytes4 sel = QRulesV1Duel.duel.selector;
        uint256 res;
        assembly ("memory-safe") {
            let p := mload(0x40)
            let ea := add(add(ov, 0x20), mul(ka, 0xe0))
            let eb := add(add(ov, 0x20), mul(kb, 0xe0))
            mstore(p, sel)
            mcopy(add(p, 0x04), ea, 0xe0)
            mcopy(add(p, 0xe4), eb, 0xe0)
            mstore(add(p, 0x1c4), opts)
            if iszero(staticcall(gas(), lib, p, 0x1e4, 0, 0)) {
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
            if iszero(eq(returndatasize(), 0x1e0)) { revert(0, 0) }
            returndatacopy(p, 0, 0x1e0)
            res := mload(p)
            mcopy(ea, add(p, 0x20), 0xe0)
            if iszero(eq(ka, kb)) { mcopy(eb, add(p, 0x100), 0xe0) }
        }
        unchecked { // <= 15 rounds x (n-1) duels x 100 ticks: no uint16 overflow
            s.cars[i].duelRounds += uint16(res >> 24); // (only read for scripted cars)
            s.cars[j].duelRounds += uint16(res >> 24);
        }
        s.cars[i].rpsLastOpp = uint8(res >> 8);
        s.cars[j].rpsLastOpp = uint8(res >> 16);
        aWins = res & 1 == 1;
    }

    /// A SCRIPTED car's next 15 duel-round choices (choice+1 nibbles): round k
    /// of the race (k = rounds already played + r) plays stream[k] of its
    /// script's duel stream (the bytes after 0xFF) mod the game's action count
    /// (3 RPS, 8 Lane Blotto); past the end of the stream (or with none) the
    /// documented default ROTATES: choice = k mod the action count.
    function _scriptDuel(QRaceEngine.Sim memory s, uint256 idx) internal pure returns (uint256 w) {
        QRaceEngine.Car memory c = s.cars[idx];
        uint256 a = s.cfg.duelGame == 1 ? 8 : 3;
        uint256 base = uint256(c.scriptMoves) + 1;
        uint256 n = c.script.length > base ? c.script.length - base : 0;
        unchecked {
            for (uint256 r; r < 15; r++) {
                uint256 k = uint256(c.duelRounds) + r;
                uint256 ch = (k < n ? uint256(uint8(c.script[base + k])) : k) % a;
                w |= (ch + 1) << (4 * r);
            }
        }
    }

    /// overlay entry index for `id`, loading it from the BrainStore on first use
    function _ovSlot(QRaceEngine.Sim memory s, uint256 id) internal view returns (uint256 k) {
        uint256[] memory ov = s.duelOv;
        uint256 n = s.duelOvLen;
        unchecked { for (; k < n; k++) if (ov[k * 7] == id) return k; } // k < 8
        // raw STATICCALL of BrainStore.duelBrain(id) straight into the entry
        // (words 2..5 = rps, blot0..2; ABI-identical, no codec in the tick loop)
        address bs = s.brainStore;
        bytes4 sel = IBrainView.duelBrain.selector;
        assembly ("memory-safe") {
            let e := add(add(ov, 0x20), mul(k, 0xe0))
            mstore(e, id)
            let p := mload(0x40)
            mstore(p, sel)
            mstore(add(p, 4), id)
            if iszero(staticcall(gas(), bs, p, 0x24, 0, 0)) {
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
            if iszero(eq(returndatasize(), 0x80)) { revert(0, 0) }
            returndatacopy(add(e, 0x40), 0, 0x80)
        }
        s.duelOvLen = n + 1;
    }


}
