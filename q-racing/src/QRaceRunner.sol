// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {TrackManager} from "./TrackManager.sol";
import {QBrainLib} from "./QBrainLib.sol";
import {TileTable} from "./TileTable.sol";
import {QRulesV1} from "./QRulesV1.sol";
import {BrainStore} from "./BrainStore.sol";
import {QRaceCkpt} from "./QRaceCkpt.sol";
import "./QRaceBase.sol";

/// @title QRaceRunner — race orchestration of QRaceEngine
/// @notice QRaceEngine.runRace's body (after the callers[] auth check, which
///         stays in the engine), DELEGATECALLed once per race — so the LastRace
///         record, the RaceReplay event (emitted from the engine's address) and
///         every revert are exactly the engine's. Orchestration only
///         (research/rules-modules.md): build the race (track, overlays, cars +
///         brains READ from the BrainStore), STATICCALL the race's pinned rules
///         module with the memory image (QRaceBase imgCall; the module can read
///         brains but write nothing), rank, hand training races to
///         BrainStore.learn (the TD pass, in the store's own storage), commit
///         the module's in-race duel learning, write LastRace.
///         Brain writes are gated per car by the rules-version binding
///         (Sim.writable): a module version only ever changes brains bound to it.
library QRaceRunner {
    /// Identical to QRaceEngine.RaceReplay (same signature => same topic); a
    /// library emits under the delegatecalling engine's address.
    event RaceReplay(
        address indexed player, uint16 ticks, uint8 numCars, bytes pbp, bytes rps, uint8 modeFlags, uint8 ripenTicks
    );

    /// Derive the per-race ModeSpec from RaceCfg (L2 step 2a). Every value maps
    /// 1:1 from the existing fields, so the mode reads below are byte-exact with
    /// the `cfg.dmHp > 0` / `cfg.crateReward` checks they replace. Pure, built
    /// ONCE per race (not per-cell/per-tick — the step-1 flat-gas concern was
    /// per-cell memory structs; one per-race struct is negligible).
    function buildMode(QRaceEngine.RaceCfg memory cfg) internal pure returns (QRaceEngine.ModeSpec memory m) {
        bool dm = cfg.dmHp > 0;
        // WIN-CONDITION selector: EVENT_COUNT is explicit (cfg.winCond); otherwise
        // the legacy derivation (dm -> ELIMINATION, else FINISH_ORDER) is byte-
        // exact with the pre-2b `cfg.dmHp > 0` check.
        if (cfg.winCond == WIN_EVENT_COUNT) {
            m.winCondition = WIN_EVENT_COUNT;
            m.winEventClass = cfg.winEventClass;
            m.winTeamSum = cfg.winEventTeam;
        } else {
            m.winCondition = dm ? WIN_ELIMINATION : WIN_FINISH_ORDER;
        }
        m.carHp = cfg.dmHp;
        m.entityFireRow = dm;
        m.smashReward = cfg.crateReward;
        m.smashPayee = cfg.crateRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
        m.hitReward = cfg.hitReward;
        m.hitPayee = PAYEE_ACTOR;
        m.hitPenalty = cfg.hitPenalty;
        // L2 step 2b HARVEST: the plot TIMER + EVENT_REWARD row, 1:1 from cfg.
        // ripenTicks defaults only matter on a plot track (else inert); 0 -> a
        // sane default so a creator that forgets it still gets a playable timer.
        m.ripenTicks = cfg.ripenTicks == 0 ? DEFAULT_RIPEN_TICKS : cfg.ripenTicks;
        m.harvestReward = cfg.harvestReward;
        m.harvestPayee = cfg.harvestRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
        // RAM / SHOVE: pass the toggle straight through (1:1, no derivation).
        m.ramEnabled = cfg.ramEnabled;
        // CARRY v1: mechanic gate + EV_DELIVER reward row, 1:1 from cfg.
        m.carryEnabled = cfg.carryEnabled;
        m.deliverReward = cfg.deliverReward;
        m.deliverPayee = cfg.deliverRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
        // DRAFT v1: pass the toggle straight through (1:1, no derivation).
        m.draftEnabled = cfg.draftEnabled;
    }

    /// RaceReplay.modeFlags packing (bit0 carry, bit1 ram, bit2 draft; rest 0).
    function replayModeFlags(QRaceEngine.ModeSpec memory m) internal pure returns (uint8 f) {
        if (m.carryEnabled) f |= 1;
        if (m.ramEnabled) f |= 2;
        if (m.draftEnabled) f |= 4;
    }

    // --------------------------------------------------------------- ranking
    /// contract.rs:1592-1640: finished by steps asc, then unfinished by progress desc.
    /// INVARIANT (measured, test/RankTick.t.sol): steps == ticks-alive for a
    /// finished car — applyTileEffects runs steps++ every tick it is unfinished,
    /// including wall bounces, sticky skip-turns, and RPS collision losses that
    /// leave it in place. So steps-ranking already prices every delay; ranking
    /// by finish tick would be identical. Do not "fix" this again.
    /// D8 (fairness fix): the Rust's stable sort silently awards a dead heat to
    /// the lower car index, and the player is always index 0 — on tracks where
    /// every car converges to near-optimal that is ~99% of wins. Ties are broken
    /// with the same seeded PRNG the engine uses for RPS duels.
    function rankCars(QRaceEngine.Sim memory s) internal pure returns (uint8[] memory order) {
        uint256 n = s.cars.length;
        order = new uint8[](n);
        uint32[] memory tie = new uint32[](n);
        for (uint256 i; i < n; i++) {
            tie[i] = pseudoRandom(mixSeed(s.cfg.seed, uint32(s.cars[i].id)), 1024);
        }
        // L2 step 2b: EVENT_COUNT ranks by the tallied event (harvests) DESC, tie
        // by the same seeded PRNG. No existing test uses EVENT_COUNT, so the
        // FINISH_ORDER / ELIMINATION ordering below is byte-exact. (Team-sum is a
        // scoring interpretation over these per-car counts; a first-class teams[]
        // split is the reserved CAR/ENTITY PARAMS table, out of 2b scope.)
        if (s.mode.winCondition == WIN_EVENT_COUNT) {
            // The tallied event depends on winEventClass: harvests for EV_HARVEST
            // (byte-exact — the only shipped EVENT_COUNT class), delivers for the
            // CARRY v1 EV_DELIVER delivery/CTF mode.
            uint16[] memory tally = new uint16[](n);
            bool deliverWin = s.mode.winEventClass == EV_DELIVER;
            for (uint256 i; i < n; i++) tally[i] = deliverWin ? s.cars[i].delivers : s.cars[i].harvests;
            // DELIVERY TIE-BREAK (2026-09-30, research/dailies-difficulty.md §5):
            // with per-car items two couriers can both deliver everything, so an
            // equal delivery count ranks the car that was DONE first (CARRY WORK
            // DONE, fewer steps) ahead; then the seeded PRNG. Harvest ranking is
            // unchanged (k2 all equal).
            uint32[] memory k2 = new uint32[](n);
            for (uint256 i; i < n; i++) {
                k2[i] = deliverWin && s.cars[i].finished ? uint32(s.cars[i].steps) : type(uint32).max;
            }
            uint256 f;
            for (uint256 i; i < n; i++) {
                uint256 p = f;
                while (p > 0) {
                    uint256 q = order[p - 1];
                    bool goesAfter = tally[q] < tally[i]
                        || (tally[q] == tally[i] && (k2[q] > k2[i] || (k2[q] == k2[i] && tie[q] > tie[i])));
                    if (!goesAfter) break;
                    order[p] = order[p - 1];
                    p--;
                }
                order[p] = uint8(i);
                f++;
            }
            return order;
        }
        uint256 filled;
        // finished: steps asc, then tie asc
        for (uint256 i; i < n; i++) {
            if (!s.cars[i].finished) continue;
            uint256 p = filled;
            while (p > 0) {
                uint256 q = order[p - 1];
                bool goesAfter = s.cars[q].steps > s.cars[i].steps
                    || (s.cars[q].steps == s.cars[i].steps && tie[q] > tie[i]);
                if (!goesAfter) break;
                order[p] = order[p - 1];
                p--;
            }
            order[p] = uint8(i);
            filled++;
        }
        uint256 finCount = filled;
        // unfinished: progress desc, then tie asc
        for (uint256 i; i < n; i++) {
            if (s.cars[i].finished) continue;
            uint8 pi = progressAt(s.trk, s.cars[i].x, s.cars[i].y);
            uint256 p = filled;
            while (p > finCount) {
                uint256 q = order[p - 1];
                uint8 pq = progressAt(s.trk, s.cars[q].x, s.cars[q].y);
                bool goesAfter = pq < pi || (pq == pi && tie[q] > tie[i]);
                if (!goesAfter) break;
                order[p] = order[p - 1];
                p--;
            }
            order[p] = uint8(i);
            filled++;
        }
    }

    // ------------------------------------------------------------- full race
    /// carIds[0] is the subject whose LastRace is stored under `player`.
    /// `version` is the rules version to run (validated by the engine); `bs`
    /// the BrainStore.
    function run(
        QRaceEngine.EngineStore storage st,
        TrackManager trackManager,
        address bs,
        uint16 version,
        address player,
        uint256[] calldata carIds,
        uint256 trackId,
        QRaceEngine.RaceCfg calldata cfgIn
    ) external returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps) {
        // Must precede EVERY memory allocation: the whole race state is built
        // above IMG_BASE so it can be handed to the rules module as a raw image.
        imgClaim();
        QRaceEngine.Sim memory s = _build(trackManager, bs, carIds, trackId, cfgIn, "");
        uint256 n = carIds.length;
        s.duelOv = new uint256[](7 * n);
        s.writable = new bool[](n);
        for (uint256 i; i < n; i++) s.writable[i] = _writable(st, s, carIds[i], i, version);
        writeSnapshot(s);

        // The tick loop (the old inline `while (s.tick < maxTicks)` with its
        // allDone / ELIMINATION / EVENT_COUNT termination) runs in the pinned
        // rules module, STATICCALLed once with the memory-image handoff; `s` is
        // updated in place when it returns. Third-party versions run under a
        // gas cap so a hostile module can only fail its own world's races.
        imgCall(
            st.rules[version - 1], QRulesV1.loop.selector, uint256(uint160(bs)), s, true,
            version == 1 ? 0 : RULES_GAS_CAP
        );

        // Never trust identity from the returned image: the car set and ids
        // must be exactly the caller's (the write gate is recomputed in _post).
        _checkIds(s, carIds);
        return _post(st, bs, s, carIds, player, version);
    }

    /// The post-race half of runRace (and finishRace): write gate, ranking, the
    /// TD pass (training races, inside the BrainStore), the duel-learning
    /// commit, LastRace + RaceReplay + the per-mode readouts.
    function _post(
        QRaceEngine.EngineStore storage st,
        address bs,
        QRaceEngine.Sim memory s,
        uint256[] memory carIds,
        address player,
        uint16 version
    ) internal returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps) {
        uint256 n = carIds.length;
        for (uint256 i; i < n; i++) s.writable[i] = _writable(st, s, carIds[i], i, version);
        uint8[] memory order = rankCars(s);
        if (s.cfg.training) {
            s.order = order;
            // v1 (and any version without a registered learner): the linked
            // BrainLearner's TD pass runs inside the BrainStore, in place. A
            // version whose author registered a learner (BrainStore.setLearner,
            // permissionless): the learner is STATICCALLed with the image
            // (gas-capped) and its DIFF is applied by the store, which writes
            // only this race's cars bound to `version`.
            address l = version == 1 ? address(0) : BrainStore(bs).learnerFor(version);
            if (l == address(0)) imgSend(bs, BrainStore.learn.selector, version, s);
            else _learnStatic(bs, l, s, carIds, version);
        }
        _commitDuels(bs, s, carIds);

        // shrink dynamic byte buffers to their filled length
        bytes memory pbp = s.pbp; uint256 pl = s.pbpLen;
        bytes memory rps = s.rps; uint256 rl = s.rpsLen;
        assembly ("memory-safe") { mstore(pbp, pl) mstore(rps, rl) }

        for (uint256 r; r < n; r++) if (order[r] == 0) { subjectRank = uint8(r); break; }
        subjectFinished = s.cars[0].finished;
        subjectSteps = s.cars[0].steps;

        QRaceEngine.LastRace storage lr = st.lastRace[player];
        lr.tierTag = s.cfg.tierTag;
        lr.training = s.cfg.training;
        lr.ticks = s.tick;
        lr.numCars = uint8(n);
        lr.subjectRank = subjectRank;
        // Lever 1: commit to the replay on-chain, emit the bytes off-chain.
        lr.replayHash = keccak256(abi.encode(pbp, rps));
        emit RaceReplay(player, s.tick, uint8(n), pbp, rps, replayModeFlags(s.mode), s.mode.ripenTicks);
        bytes memory rank = new bytes(n);
        bytes memory fin = new bytes(n);
        uint16[] memory stepsArr = new uint16[](n);
        for (uint256 i; i < n; i++) {
            rank[i] = bytes1(order[i]);
            fin[i] = bytes1(s.cars[i].finished ? 1 : 0);
            stepsArr[i] = s.cars[i].steps;
        }
        lr.rankIdx = rank;
        lr.finishedFlags = fin;
        lr.steps = stepsArr;
        // DEATHMATCH readout: per-car hits, alive flags, elimination ticks.
        // Written only for ELIMINATION races; off the replay/pbp path, so it
        // never affects replayHash and every FINISH_ORDER race skips it entirely.
        if (s.mode.winCondition == WIN_ELIMINATION) {
            uint16[] memory hitsArr = new uint16[](n);
            bytes memory aliveArr = new bytes(n);
            uint16[] memory outArr = new uint16[](n);
            for (uint256 i; i < n; i++) {
                hitsArr[i] = s.cars[i].hits;
                aliveArr[i] = bytes1(s.cars[i].dmOut ? uint8(0) : uint8(1));
                outArr[i] = s.cars[i].outTick;
            }
            lr.dmHits = hitsArr;
            lr.dmAlive = aliveArr;
            lr.dmOutTick = outArr;
        }
        // L2 step 2b HARVEST readout: per-car harvest tally, only for EVENT_COUNT
        // races. Off the replay/pbp path, so replayHash is unaffected and every
        // other win condition skips it.
        if (s.mode.winCondition == WIN_EVENT_COUNT) {
            uint16[] memory harvArr = new uint16[](n);
            for (uint256 i; i < n; i++) harvArr[i] = s.cars[i].harvests;
            lr.harvests = harvArr;
        }
        // RAM v1 readout: per-car shove tally, only when the resolution rule ran.
        // Off the replay/pbp path, so replayHash is unaffected and every non-ram
        // race skips it entirely (empty).
        if (s.mode.ramEnabled) {
            uint16[] memory ramArr = new uint16[](n);
            for (uint256 i; i < n; i++) ramArr[i] = s.cars[i].rams;
            lr.rams = ramArr;
        }
        // CARRY v1 readout: per-car pickups + delivers, only when the mechanic ran.
        // Off the replay/pbp path, so replayHash is unaffected and every non-carry
        // race skips it entirely (empty). Populated for eval races too (no reward
        // needed) so the loop can be measured on a frozen policy.
        if (s.mode.carryEnabled) {
            uint16[] memory pk = new uint16[](n);
            uint16[] memory dv = new uint16[](n);
            for (uint256 i; i < n; i++) { pk[i] = s.cars[i].pickups; dv[i] = s.cars[i].delivers; }
            lr.pickups = pk;
            lr.delivers = dv;
        }
        // DRAFT v1 readout: per-car slipstream tally, only when the modifier ran.
        // Off the replay/pbp path, so replayHash is unaffected and every non-draft
        // race skips it entirely (empty). Populated for eval races too (no reward
        // needed) so a frozen policy's draft usage is measurable.
        if (s.mode.draftEnabled) {
            uint16[] memory drArr = new uint16[](n);
            for (uint256 i; i < n; i++) drArr[i] = s.cars[i].drafts;
            lr.drafts = drArr;
        }
    }

    /// the module must hand back exactly the caller's car set and ids
    function _checkIds(QRaceEngine.Sim memory s, uint256[] memory carIds) internal pure {
        if (s.cars.length != carIds.length) revert RulesTampered();
        for (uint256 i; i < carIds.length; i++) if (s.cars[i].id != carIds[i]) revert RulesTampered();
    }

    /// Race setup (the old runRace prologue, verbatim): cfg defaults, mode,
    /// track + class overlays, seeded start slots, per-car state + brains read
    /// from the BrainStore, buffers. `probe` non-empty = validateScript: the
    /// single car is SCRIPTED with that script instead of a stored brain.
    function _build(
        TrackManager trackManager,
        address bs,
        uint256[] memory carIds,
        uint256 trackId,
        QRaceEngine.RaceCfg memory cfgIn,
        bytes memory probe
    ) internal view returns (QRaceEngine.Sim memory s) {
        s.cfg = cfgIn;
        // Propagate the race-path duel brain-freeze (retired pets). Movement Q is
        // gated by cfg.training below; this is the ONLY other write path.
        s.duelNoLearnMask = cfgIn.noLearnMask;
        if (s.cfg.maxTicks == 0) s.cfg.maxTicks = MAX_TICKS;
        else if (s.cfg.maxTicks > MAX_RACE_TICKS_BOUND) s.cfg.maxTicks = MAX_RACE_TICKS_BOUND;
        if (s.cfg.alphaPpm == 0) s.cfg.alphaPpm = DEFAULT_ALPHA_PPM;
        // L2 step 2a: derive the per-race mode from cfg (buildMode reads only
        // dmHp/crateReward/hitReward/hitPenalty, none defaulted above, so this
        // placement is safe). The dm branches read s.mode from here on.
        s.mode = buildMode(s.cfg);
        (s.trk.w, s.trk.h, s.trk.fastest, s.trk.tiles, s.trk.progress, s.trk.starts) = trackManager.getTrack(trackId);
        s.trk.ext = trackManager.trackExt(trackId); // empty for canonical tracks

        // P2 crates: seed the race-local intact-crate overlay from ONE tile scan
        // (bounded by MAX_TRACK_CELLS). Only allocate when the track actually
        // has a crate, so crate-free races pay one O(cells) scan and nothing
        // else — every crate path keys off crateIntact.length and no-ops. The
        // overlay is Sim-memory, so crates reset every race.
        // L2 step 2b: ONE O(cells) scan detects BOTH class overlays (crate + plot)
        // so a plot-free / crate-free race still pays only a SINGLE full-grid pass
        // — merging the plot detection into the crate scan keeps the per-race scan
        // cost flat vs step 2a (a separate plot pass would double it). crateIntact
        // is allocated+seeded (1=intact) only when a crate exists; plotState (all
        // P_UNTENDED) + plotTendTick only when a plot exists. Every crate/plot path
        // keys off crateIntact.length / plotState.length, so the empty case no-ops.
        {
            bytes memory tiles = s.trk.tiles;
            uint256 tn = tiles.length;
            bool hasCrate;
            bool hasPlot;
            bool hasItem;
            bool carry = s.mode.carryEnabled; // item detection is inert unless armed
            for (uint256 i; i < tn; i++) {
                uint8 b = uint8(tiles[i]);
                if (isCrate(b)) hasCrate = true;
                else if (isPlot(b)) hasPlot = true;
                else if (carry && isPickupItem(b)) hasItem = true;
            }
            if (hasCrate) {
                bytes memory ov = new bytes(tn);
                for (uint256 i; i < tn; i++) { if (isCrate(uint8(tiles[i]))) ov[i] = 0x01; }
                s.crateIntact = ov;
            }
            if (hasPlot) {
                s.plotState = new bytes(tn);            // all P_UNTENDED
                s.plotTendTick = new uint16[](tn);
            }
            // CARRY v1: seed the item overlay (1 = un-picked item) only when carry
            // is armed AND the track places items; deposit tiles need no overlay
            // (infinite drop points). Merged into this single scan so a carry race
            // still pays only one full-grid pass.
            // PER-CAR ITEMS (2026-09-30, research/dailies-difficulty.md §1.6):
            // under ACTOR deliver credit every car races its OWN copy of the
            // items — one tn-byte layer per car (car i's layer at i*tn); a pickup
            // clears only the picker's layer and the route sense reads only the
            // observer's layer. Deposits need no overlay (shared, never consumed).
            // Shared items made a head-to-head a race to the items (the pickup
            // majority decided 100% of decided races); per-car layers make it a
            // delivery-skill comparison. TEAM credit keeps ONE shared layer (the
            // co-op loop splits one item pool). One car = one layer = the old
            // overlay, byte-exact; QRulesV1 derives per-car-ness from the length.
            if (hasItem) {
                uint256 layers = s.cfg.deliverRewardTeam ? 1 : carIds.length;
                bytes memory iv = new bytes(tn * layers);
                for (uint256 i; i < tn; i++) {
                    if (isPickupItem(uint8(tiles[i]))) {
                        for (uint256 l; l < layers; l++) iv[l * tn + i] = 0x01;
                    }
                }
                s.itemPresent = iv;
            }
        }

        uint256 n = carIds.length;
        require(n >= 1 && n <= 8, "cars");
        s.cars = new QRaceEngine.Car[](n);
        uint256 numStarts = s.trk.starts.length / 2;
        // cache/history bounded by one entry per tick
        // D10: SEEDED START-SLOT SHUFFLE. With fixed assignment, start geometry
        // decides multi-car races outright — measured with 4 equal brains:
        // one slot won 90-100% on 2 of 3 tier tracks, and even with all starts
        // EXACTLY equidistant one slot still took 100% (merge order + corner
        // RPS dominate, not BFS distance). Entrant order previously mapped
        // straight onto slots, and the player is always entrant 0. A seed-
        // derived Fisher-Yates permutation makes the slot draw fair per race
        // while staying deterministic for replays. Solo races are unaffected.
        uint8[] memory perm = new uint8[](n);
        for (uint256 i; i < n; i++) perm[i] = uint8(i);
        for (uint256 i = n - 1; i > 0; i--) {
            uint256 j = pseudoRandom(mixSeed(s.cfg.seed, uint32(0x51075) + uint32(i)), uint32(i + 1));
            (perm[i], perm[j]) = (perm[j], perm[i]);
        }
        // D13: training episodes rotate the start assignment so every start
        // cell's corridor gets trained — but ONLY on tracks whose starts are
        // all exactly par (designed multi-start tracks). Legacy tracks with
        // unequal clustered starts keep fastest-line training: their searched
        // budgets assume it, and rotating them measurably breeds duds at
        // budget (test/D13Probe.t.sol). seed % numStarts (not a hash): the
        // production trainer walks seeds arithmetically (seedBase + n*137),
        // so this cycles round-robin with perfect balance.
        uint256 startOff;
        if (s.cfg.training && numStarts > 1 && trackManager.equidistantStarts(trackId)) {
            startOff = uint256(s.cfg.seed) % numStarts;
        }
        for (uint256 i; i < n; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            car.id = carIds[i];
            uint256 si = (perm[i] + startOff) % numStarts;
            car.x = int32(uint32(uint8(s.trk.starts[si * 2])));
            car.y = int32(uint32(uint8(s.trk.starts[si * 2 + 1])));
            car.speed = tileSpeed(tileByte(s.trk, car.x, car.y));
            // TRAINING-ONLY buffers (EIP-170 split): the per-step history is
            // only ever written (simulateTick) and read (applyQUpdates) when
            // cfg.training, and the in-race Q-row cache is read back here only
            // by applyQUpdates' bootstrap. A non-training race therefore
            // allocates no history at all, and the rules module allocates its
            // cache in the tick frame — keeping them out of the memory image
            // (gas only; every value read is identical).
            if (s.cfg.training) {
                car.histHash = new uint32[](s.cfg.maxTicks);
                car.histAct = new uint8[](s.cfg.maxTicks);
                car.histTile = new uint16[](s.cfg.maxTicks);
                // INDIVIDUAL crate credit history (see Car.histCrate): only when the
                // EV_SMASH reward is armed, so the legacy path allocates nothing.
                if (s.mode.smashReward != 0) car.histCrate = new uint8[](s.cfg.maxTicks);
                // L2 step 2b INDIVIDUAL harvest credit history: only when the
                // EV_HARVEST reward is armed (plot track), else nothing allocated.
                if (s.mode.harvestReward != 0) car.histHarvest = new uint8[](s.cfg.maxTicks);
                // CARRY v1 INDIVIDUAL deliver credit history: only when the EV_DELIVER
                // reward is armed (a carry-reward race), else nothing allocated.
                if (s.mode.deliverReward != 0) car.histDeliver = new uint8[](s.cfg.maxTicks);
                car.cacheHash = new uint32[](s.cfg.maxTicks * 2);
                car.cacheQ = new uint256[](s.cfg.maxTicks * 2);
            }
            car.rpsLastOpp = s.cfg.duelGame == 1 ? 8 : 3;   // no duel history yet (D17: Blotto start state is 8)
            car.heading = 1; // P3: face DOWN at the line (ladders descend); only
                             // movement actions change it. Inert for kind 0/1/2.
            // DEATHMATCH: seed HP (CAR/ENTITY PARAMS) and (when the EV_HIT reward
            // is armed for training) the per-step hit-credit history. Both gated on
            // carHp>0 so legacy (FINISH_ORDER) races allocate nothing and stay
            // byte-exact.
            if (s.mode.carHp > 0) {
                car.hp = s.mode.carHp;
                if (s.cfg.training) { // (training-only history, see above)
                    if (s.mode.hitReward != 0) car.histHit = new uint8[](s.cfg.maxTicks);
                    // S-DM2 defensive-credit history (dodge learnability); only when armed.
                    if (s.mode.hitPenalty != 0) car.histDef = new uint8[](s.cfg.maxTicks);
                }
            }
            car.kind = probe.length != 0 ? SCRIPTED_KIND : IBrainView(bs).brainKind(car.id);
            if (car.kind == SCRIPTED_KIND) {
                // SCRIPTED: the fixed action script instead of a model
                car.script = probe.length != 0 ? probe : IBrainView(bs).scriptOf(car.id);
                uint256 m;
                while (m < car.script.length && uint8(car.script[m]) != SCRIPT_SEP) m++;
                car.scriptMoves = uint16(m);
            } else if (car.kind != 0) {
                (, uint256[] memory words) = IBrainView(bs).getNNBrain(car.id);
                car.model = QBrainLib.loadWords(words, car.kind);
                if (car.kind >= 2) car.modelW = QBrainLib.kernelWords(words, car.model, car.kind); // kinds 2-4 (loadWords checked the length)
            }
            if (car.kind != 0) {
                if (s.cfg.training) { // (training-only history + cache, see above)
                    car.histExt = new uint32[](s.cfg.maxTicks);
                    car.cacheExt = new uint32[](s.cfg.maxTicks * 2);
                }
            }
        }

        s.pbp = new bytes((uint256(s.cfg.maxTicks) + 1) * n * 3);
        // rps event buffer: 3 bytes per logged contention. The old sizing
        // (maxTicks * 3 * 2) assumed at most 2 duels/tick and overflowed with
        // panic 0x32 when >2 cars pile onto one tile — the collision loop marks
        // resolved[j] but NOT resolved[i], so the lowest-index car in a pile can
        // duel every OTHER car in the same tick. The true worst case is thus
        // n-1 contentions/tick (each consumes a distinct never-again inner car).
        // Size for that so a 4-clone livelock cannot revert the race.
        s.rps = new bytes(uint256(s.cfg.maxTicks) * 3 * (n < 2 ? 1 : n - 1));
        // TEAM crate credit per-tick counter (see Sim.smashPerTick): only when
        // the EV_SMASH reward is armed AND its payee is TEAM. maxTicks+1 covers
        // the final tick index; the legacy/individual paths allocate nothing.
        if (s.mode.smashReward != 0 && s.mode.smashPayee == PAYEE_TEAM) {
            s.smashPerTick = new uint16[](uint256(s.cfg.maxTicks) + 1);
        }
        // L2 step 2b TEAM harvest counter (see Sim.harvestPerTick): only when the
        // EV_HARVEST reward is armed AND its payee is TEAM (the finding-#41 mode).
        if (s.mode.harvestReward != 0 && s.mode.harvestPayee == PAYEE_TEAM) {
            s.harvestPerTick = new uint16[](uint256(s.cfg.maxTicks) + 1);
        }
        // CARRY v1 TEAM deliver counter (see Sim.deliverPerTick): only when the
        // EV_DELIVER reward is armed AND its payee is TEAM. maxTicks+1 covers the
        // final tick index; the legacy/individual paths allocate nothing.
        if (s.mode.deliverReward != 0 && s.mode.deliverPayee == PAYEE_TEAM) {
            s.deliverPerTick = new uint16[](uint256(s.cfg.maxTicks) + 1);
        }
        // Duel overlay (QRulesV1Duel entry layout, 7 words per distinct car id,
        // at most n ids) and the per-car WRITE GATE: only cars whose brain is
        // bound to this race's rules version may be written by it (unbound = 1).
    }

    /// Posting-time validation of a scripted car (QRaceEngine.validateScript):
    /// the script alone on the track, rules module STATICCALLed as in a race.
    function validate(
        TrackManager trackManager,
        address bs,
        address module,
        uint256 trackId,
        bytes calldata script,
        QRaceEngine.RaceCfg calldata cfgIn
    ) external view returns (bool legal, bool finishes, uint16 finishTicks, uint16 illegalAt) {
        imgClaim();
        uint256[] memory ids = new uint256[](1);
        QRaceEngine.RaceCfg memory cfg = cfgIn;
        cfg.training = false;
        QRaceEngine.Sim memory s = _build(trackManager, bs, ids, trackId, cfg, script);
        s.duelOv = new uint256[](7);
        s.writable = new bool[](1);
        writeSnapshot(s);
        imgStaticCall(module, QRulesV1.loop.selector, uint256(uint160(bs)), s, RULES_GAS_CAP);
        illegalAt = s.scriptBad;
        legal = illegalAt == 0 && s.cars[0].scriptMoves != 0 && s.cars[0].scriptMoves <= s.cfg.maxTicks;
        finishes = s.cars[0].finished;
        if (finishes) finishTicks = s.cars[0].steps;
    }

    /// May this race write car `i`'s brain? Bound to the race's rules version,
    /// and not a SCRIPTED car (scripts never learn; their duel record is frozen).
    function _writable(QRaceEngine.EngineStore storage st, QRaceEngine.Sim memory s, uint256 carId, uint256 i, uint16 version)
        internal view returns (bool)
    {
        return _boundTo(st, carId) == version && s.cars[i].kind != SCRIPTED_KIND;
    }

    // =========================================================== resumable
    // beginRace / stepRace / finishRace (QRaceEngine): the one-shot race split
    // into tick chunks across transactions. Between chunks only the race's
    // MUTABLE state is kept (a checkpoint, SSTORE2 blobs); everything else is
    // rebuilt from the recorded inputs with the same _build as runRace. Chunks
    // run the same rules module on the same image, with cfg.maxTicks lowered
    // to the chunk's end for the call (non-training: maxTicks only bounds the
    // loop), so the tick sequence — and every byte it produces — is runRace's.

    error ResumableTraining();
    error NotRaceCaller();
    error RaceNotDone();
    error RaceDone();


    function begin(
        QRaceEngine.EngineStore storage st,
        TrackManager trackManager,
        address bs,
        uint16 version,
        address player,
        uint256[] calldata carIds,
        uint256 trackId,
        QRaceEngine.RaceCfg calldata cfgIn
    ) external returns (uint256 raceId) {
        if (cfgIn.training) revert ResumableTraining();
        imgClaim();
        bytes memory inputs = abi.encode(carIds, trackId, cfgIn);
        QRaceEngine.Sim memory s = _buildResumable(trackManager, bs, carIds, trackId, cfgIn);
        writeSnapshot(s);
        raceId = ++st.raceCount;
        QRaceEngine.Resume storage r = st.resumes[raceId];
        r.caller = msg.sender;
        r.player = player;
        r.version = version;
        r.inputs = QRaceCkpt.blob(inputs);
        _save(r, s);
    }

    function step(QRaceEngine.EngineStore storage st, TrackManager trackManager, address bs, uint256 raceId, uint16 maxTicks)
        external returns (bool done)
    {
        QRaceEngine.Resume storage r = st.resumes[raceId];
        if (r.caller != msg.sender) revert NotRaceCaller();
        if (r.done) revert RaceDone();
        imgClaim();
        (QRaceEngine.Sim memory s, uint256[] memory carIds) = _resume(trackManager, bs, r);
        uint16 full = s.cfg.maxTicks;
        uint256 lim = uint256(s.tick) + maxTicks;
        s.cfg.maxTicks = lim < full ? uint16(lim) : full;
        // the race's pinned rules version (1 = QRulesV1); a third-party
        // version's code is re-checked every chunk and runs under the gas cap
        uint16 v = r.version;
        address module = st.rules[v - 1];
        if (module.codehash != st.rulesCodehash[v - 1]) revert QRaceEngine.RulesCodeChanged(v);
        imgCall(module, QRulesV1.loop.selector, uint256(uint160(bs)), s, true, v == 1 ? 0 : RULES_GAS_CAP);
        _checkIds(s, carIds);
        s.cfg.maxTicks = full;
        done = s.tick >= full || _allDone(s);
        r.done = done;
        _save(r, s);
    }

    function finish(QRaceEngine.EngineStore storage st, TrackManager trackManager, address bs, uint256 raceId)
        external returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps)
    {
        QRaceEngine.Resume storage r = st.resumes[raceId];
        if (r.caller != msg.sender) revert NotRaceCaller();
        if (!r.done) revert RaceNotDone();
        imgClaim();
        (QRaceEngine.Sim memory s, uint256[] memory carIds) = _resume(trackManager, bs, r);
        address player = r.player;
        uint16 v = r.version;
        delete st.resumes[raceId];
        return _post(st, bs, s, carIds, player, v);
    }

    /// the loop's own stop rule (QRulesV1.loop): every car done
    /// (EVENT_COUNT included, 2026-09-30: CARRY WORK DONE can end it early)
    function _allDone(QRaceEngine.Sim memory s) internal pure returns (bool) {
        // EVENT_COUNT: only WORK DONE finishes a car there — CARRY, or HARVEST (the
        // field emptied, 2026-10-03); the finish tile is disarmed — so "every car
        // done" is the same stop rule as QRulesV1.loop.
        bool elim = s.mode.winCondition == WIN_ELIMINATION;
        for (uint256 i; i < s.cars.length; i++) if (!s.cars[i].finished && !(elim && s.cars[i].dmOut)) return false;
        return true;
    }

    /// runRace's setup + buffers, with the Q-row caches in the image
    function _buildResumable(
        TrackManager trackManager, address bs, uint256[] memory carIds, uint256 trackId, QRaceEngine.RaceCfg memory cfg
    ) internal view returns (QRaceEngine.Sim memory s) {
        s = _build(trackManager, bs, carIds, trackId, cfg, "");
        uint256 n = carIds.length;
        s.duelOv = new uint256[](7 * n);
        s.writable = new bool[](n);
        s.keepCache = true;
        for (uint256 i; i < n; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            car.cacheHash = new uint32[](s.cfg.maxTicks * 2);
            car.cacheQ = new uint256[](s.cfg.maxTicks * 2);
            if (car.kind != 0) car.cacheExt = new uint32[](s.cfg.maxTicks * 2);
        }
    }

    /// rebuild from the recorded inputs, then apply the checkpoint
    function _resume(TrackManager trackManager, address bs, QRaceEngine.Resume storage r)
        internal returns (QRaceEngine.Sim memory s, uint256[] memory carIds)
    {
        uint256 trackId;
        QRaceEngine.RaceCfg memory cfg;
        (carIds, trackId, cfg) = abi.decode(QRaceCkpt.readBlob(r.inputs), (uint256[], uint256, QRaceEngine.RaceCfg));
        s = _buildResumable(trackManager, bs, carIds, trackId, cfg);
        uint256 slot;
        assembly ("memory-safe") { slot := r.slot }
        imgCall(address(QRaceCkpt), QRaceCkpt.load.selector, slot, s, false, 0);
    }

    /// checkpoint the race's mutable state (QRaceCkpt, image handoff)
    function _save(QRaceEngine.Resume storage r, QRaceEngine.Sim memory s) internal {
        uint256 slot;
        assembly ("memory-safe") { slot := r.slot }
        imgCall(address(QRaceCkpt), QRaceCkpt.save.selector, slot, s, false, 0);
    }


    /// Gas cap for a STATICCALLed third-party rules module (version >= 2):
    /// above the measured worst-case legitimate race (test/TrackCeiling.t.sol
    /// keeps a 64x64 4-car cold training race under 24M), so only a module
    /// that misbehaves fails — and only its own world's races.
    uint256 internal constant RULES_GAS_CAP = 30_000_000;

    /// the module changed the race's car set or a car id
    error RulesTampered();

    /// rules version a car's brain is bound to (0 = never bound = version 1)
    function _boundTo(QRaceEngine.EngineStore storage st, uint256 carId) internal view returns (uint16 v) {
        v = st.carRules[carId];
        if (v == 0) v = 1;
    }

    /// A registered (third-party) learner: STATICCALL it with the image, then
    /// hand its diff + the race's WRITABLE ids (from the caller's carIds, never
    /// the image) to BrainStore.applyLearned, which re-checks every car's
    /// binding itself. A reverting / gas-bombing / oversized learner reverts
    /// the race (LearnerFailed) — only its own version's training races.
    function _learnStatic(address bs, address l, QRaceEngine.Sim memory s, uint256[] memory carIds, uint16 version)
        internal
    {
        uint256 n = carIds.length;
        uint256 k;
        for (uint256 i; i < n; i++) if (s.writable[i]) k++;
        if (k == 0) return;
        // the image is [IMG_BASE, fmp): call before allocating anything else
        uint256[] memory diff = imgLearn(l, bs, s);
        uint256[] memory ids = new uint256[](k);
        k = 0;
        for (uint256 i; i < n; i++) if (s.writable[i]) ids[k++] = carIds[i];
        BrainStore(bs).applyLearned(version, ids, diff);
    }

    /// Commit the race's duel overlay (in-race RPS / Blotto learning + record
    /// deltas) for the WRITABLE ids only. Ids come from the calldata carIds —
    /// never from the image — so a module cannot redirect a write.
    function _commitDuels(address bs, QRaceEngine.Sim memory s, uint256[] memory carIds) internal {
        uint256 m = s.duelOvLen;
        if (m == 0) return;
        uint256[] memory ov = s.duelOv;
        uint256[] memory out = new uint256[](7 * m);
        uint256 k;
        for (uint256 e; e < m && e < carIds.length; e++) {
            uint256 id = ov[e * 7];
            bool ok;
            for (uint256 i; i < carIds.length; i++) {
                if (carIds[i] == id && s.writable[i]) { ok = true; break; }
            }
            if (!ok) continue;
            for (uint256 w; w < 7; w++) out[k * 7 + w] = ov[e * 7 + w];
            k++;
        }
        if (k == 0) return;
        assembly ("memory-safe") { mstore(out, mul(k, 7)) }
        BrainStore(bs).commitDuels(out);
    }
}
