// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry, ModeCfgLib, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "./WorldRegistry.sol";
import {TileTable} from "./TileTable.sol";

/// @title CampaignLib — the evolution-tree mechanics shared by every campaign runner
/// @notice The bud / train / trial mechanics WorldCampaign implements inline
///         (src/WorldCampaign.sol), factored into ONE internal library so the
///         community campaign (src/CommunityCampaign.sol) runs byte-identical
///         RaceCfgs without copy-paste. WorldCampaign is NOT yet migrated onto
///         this library (it is owned by another lane); the follow-up is a pure
///         refactor — its train()/trial() cfg blocks are exactly trainCfg()/
///         trialCfg() below, and its eventTally free function is eventTally()
///         here. Until then the two copies must be kept in lockstep; the
///         community tests pin the constants against WorldCampaign's.
///
/// EVERY CONSTANT IS MEASURED (research/neural-brain-v1.md #12, #19-#21, #32;
/// see the WorldCampaign header for the citations): self-bud mutation 15 with
/// full inheritance, 8-race Trial at production nerves eps 4, GRR cooling arc
/// 90 -> 15 floor, NN alpha 6_250 / tabular 100_000, 16 races per tx, 9 slots.
library CampaignLib {
    uint8 internal constant MUTATE_PCT = 15;
    uint256 internal constant TRIAL_RACES = 8;
    uint8 internal constant TRIAL_EPS = 4;
    uint256 internal constant SLOTS = 9;
    uint32 internal constant NN_ALPHA_PPM = 6_250;
    uint32 internal constant TABULAR_ALPHA_PPM = 100_000;
    uint32 internal constant TRAIN_CAP_PER_TX = 16;

    // Inverted-Ghost GhostSpec kinds (shared by InvertedGhost + CommunityCampaign;
    // research/inverted-ghost.md). The ghost SOURCE is an open owner question, so
    // the trial race is defined PER KIND:
    //   TIME_BAR  — live: the ghost is a target time on the trial track, a
    //               MULTIPLE of its time-optimal finish (optimalTicks), scored
    //               per race; solo eval races, no brain needed.
    //   SCRIPTED  — live: a poster move sequence validated once by simulation;
    //               the ghost is a MULTIPLE of its solo finish time, scored per
    //               race, solo (the script car is not raced).
    //   BRAIN     — live (deploy flag on; kill-switch): a frozen clone of a
    //               poster-controlled brain, raced head-to-head.
    uint8 internal constant GHOST_TIME_BAR = 0;
    uint8 internal constant GHOST_SCRIPTED = 1;
    uint8 internal constant GHOST_BRAIN = 2;

    // ---------------------------------------------------------- RULES PIN
    // research/rules-modules.md §7.1: a world pins a rules-module version in its
    // ModeSpec (0 == 1 == QRulesV1). Every car a world CREATES (bud, frozen
    // clone, BRAIN ghost) is bound to that version BEFORE its brain is written
    // (bindRules needs a fresh car), and every race of the world runs under it.
    // Version 1 keeps the exact pre-pin calls (no bind, plain runRace), so every
    // existing world is byte-exact.

    /// The world's pinned version, normalized (0 -> 1).
    function rulesOf(WorldRegistry.ModeSpec memory m) internal pure returns (uint16) {
        return m.rulesVersion == 0 ? 1 : m.rulesVersion;
    }

    /// Bind `carId` to version `v` unless it is v1 or already bound to `v` (a
    /// rebirth into the same world-keyed id). Must run while the car is fresh.
    function bindTo(QRaceEngine engine, uint256 carId, uint16 v) internal {
        if (v != 1 && engine.carRules(carId) != v) engine.bindRules(carId, v);
    }

    /// runRace under the world's version (v1: the unchanged runRace call).
    function race(
        QRaceEngine engine,
        uint16 v,
        address player,
        uint256[] memory ids,
        uint256 trackId,
        QRaceEngine.RaceCfg memory cfg
    ) internal returns (uint8 rank, bool fin, uint16 steps) {
        if (v == 1) return engine.runRace(player, ids, trackId, cfg);
        return engine.runRaceRules(player, ids, trackId, cfg, v);
    }

    /// Asexual bud: align the child's brain kind with the parent's, then self-
    /// cross with 15% mutation and 100% inheritance. The PARENT IS ONLY READ —
    /// breedBrains writes the child id alone (this is the safety invariant that
    /// lets a pet enter any world, including one whose rules module is
    /// permissionless: the pet enters as a bud, its own brain is never written).
    function bud(QRaceEngine engine, uint256 parentCarId, uint256 childId, uint32 seed) internal {
        uint8 kind = engine.brainKind(parentCarId);
        engine.setBrainKind(childId, kind, seed);
        engine.breedBrains(parentCarId, parentCarId, childId, seed, MUTATE_PCT, 100);
    }

    /// Exact frozen clone (mutatePct 0, inheritPct 100 — the GhostPack /
    /// WorldLoops clone idiom). Source is only read.
    function cloneFrozen(QRaceEngine engine, uint256 srcCarId, uint256 cloneId, uint32 seed) internal {
        uint8 kind = engine.brainKind(srcCarId);
        engine.setBrainKind(cloneId, kind, seed);
        engine.breedBrains(srcCarId, srcCarId, cloneId, seed, 0, 100);
    }

    /// One training race's cfg: the measured GRR cooling arc from the bud's
    /// lifetime race index, per-kind alpha, world-channel senses for NN kinds,
    /// the per-bud walk seed, then the world's ModeSpec (zero spec == no-op).
    /// Identical to WorldCampaign.train's inline cfg.
    function trainCfg(uint32 lifetimeIdx, uint32 walk, uint8 kind, WorldRegistry.ModeSpec memory m)
        internal
        pure
        returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.training = true;
        uint256 drop = uint256(lifetimeIdx) * 8 / 10;
        cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
        cfg.decay = true;
        cfg.raceEps = new uint8[](0);
        cfg.alphaPpm = kind == 0 ? TABULAR_ALPHA_PPM : NN_ALPHA_PPM;
        cfg.nnExtInputs = kind != 0;
        unchecked {
            cfg.seed = walk + lifetimeIdx * 137;
        }
        cfg = ModeCfgLib.applyMode(cfg, m);
    }

    /// One solo Trial race's cfg (eval only: training false, weights untouched).
    /// Identical to WorldCampaign.trial's inline cfg.
    function trialCfg(uint16 maxTicks, uint8 kind, uint32 seed, WorldRegistry.ModeSpec memory m)
        internal
        pure
        returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.raceEps = new uint8[](1);
        cfg.raceEps[0] = TRIAL_EPS;
        cfg.maxTicks = maxTicks;
        cfg.nnExtInputs = kind != 0;
        cfg.seed = seed;
        cfg = ModeCfgLib.applyMode(cfg, m);
    }

    /// NO-CONTACT ghost (research/inverted-ghost.md §10, MEASURED 2026-09-28):
    /// the head-to-head ghost is a true non-colliding "ghost car". With contact,
    /// a SCRIPTED ghost's race was decided by the start-cell duel (a lost duel
    /// derails the script: the optimal script was a ~54% coin for EVERY
    /// finishing arm, and an authored duel stream made it unbeatable, 0/800),
    /// and BRAIN ghost duels were blank-vs-blank coin flips (duel brains were
    /// not inherited then; since 2026-09-28 clones and buds DO inherit them —
    /// BrainStore._inheritDuel — which no-contact also keeps out of the trial:
    /// a BRAIN ghost cannot carry a trained duel brain against a bud). D15 no-contact over the whole track (every tile is
    /// within 255 of the finish on par <= 254 tracks) removes contention, so
    /// each car runs its own race and the ghost is a pure time/skill target.
    uint8 internal constant GHOST_NO_CONTACT_TILES = 255;

    /// One HEAD-TO-HEAD ghost Trial race's cfg: bud (car 0) vs frozen ghost
    /// (car 1), both at production nerves (eps 4 — measured: an eps-0 ghost is
    /// a different, harder ghost than the one its poster calibrated), eval
    /// only, NO CONTACT (GHOST_NO_CONTACT_TILES). noLearnMask 3 still freezes
    /// both duel brains (defense in depth; no duel can occur). The movement Q
    /// is frozen by training == false, so a ghost trial never writes the bud
    /// or the ghost. nnExtInputs is on if EITHER car is NN (every NN brain in
    /// this codebase is raised with the world-channel senses on; the flag has
    /// no effect on tabular cars).
    function ghostTrialCfg(uint16 maxTicks, bool anyNN, uint32 seed, WorldRegistry.ModeSpec memory m)
        internal
        pure
        returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.raceEps = new uint8[](2);
        cfg.raceEps[0] = TRIAL_EPS;
        cfg.raceEps[1] = TRIAL_EPS;
        cfg.maxTicks = maxTicks;
        cfg.nnExtInputs = anyNN;
        cfg.seed = seed;
        cfg.duelGame = 1;    // D17 Lane Blotto (inert: no contact, see below)
        cfg.noLearnMask = 3; // freeze both duel brains
        cfg.noContactTiles = GHOST_NO_CONTACT_TILES; // non-colliding ghost car
        cfg = ModeCfgLib.applyMode(cfg, m);
    }

    /// Per-race Trial score for car 0: EVENT_COUNT worlds tally the declared
    /// event class (score-more-is-better); every other world scores finish steps
    /// (DNF -> the world's sentinel; score-less-is-better).
    function raceScore(
        QRaceEngine engine,
        address runner,
        WorldRegistry.ModeSpec memory m,
        bool fin,
        uint16 steps,
        uint16 dnf
    ) internal view returns (uint32) {
        if (m.winCondition == MS_WIN_EVENT_COUNT) return eventTally(engine, runner, m.winEventClass);
        return fin ? steps : dnf;
    }

    /// The bar comparison: EVENT_COUNT deliveries/harvests >= bar; racing finish-
    /// time mean <= bar. Identical to WorldCampaign.trial.
    function passesBar(WorldRegistry.ModeSpec memory m, uint32 meanX10, uint32 barX10) internal pure returns (bool) {
        return m.winCondition == MS_WIN_EVENT_COUNT ? meanX10 >= barX10 : meanX10 <= barX10;
    }

    /// ON-CHAIN SANITY BAND for a Trial bar (the cheap, computable part of the
    /// difficulty range — the real bands come from the off-chain calibration
    /// sim, test/CalibrateTrialSim.t.sol). Racing worlds (score = finish ticks,
    /// lower is better) must satisfy, with par = the trial's speed-1 BFS
    /// distance and vmax = the fastest tile speed on the track:
    ///   (a) dnf > par            — finishing must never score worse than a DNF;
    ///   (b) barX10 < dnf * 10    — else an all-DNF (blind, stuck) car passes;
    ///   (c) barX10 * vmax >= par * 10 — else no car can physically meet the bar
    ///       (a car covers at most vmax cells per tick, so every finish takes
    ///       >= par / vmax ticks). With no pot deadline, an impossible bar would
    ///       lock the pot forever; this rejects the provably impossible only.
    /// EVENT_COUNT worlds (more is better) only need barX10 > 0 (a zero-event car
    /// scores 0), which WorldRegistry already enforces.
    function barSane(
        WorldRegistry.ModeSpec memory m,
        uint32 barX10,
        uint16 dnf,
        uint16 par,
        bytes memory tiles
    ) internal pure returns (bool) {
        if (m.winCondition == MS_WIN_EVENT_COUNT) return barX10 > 0;
        if (dnf <= par) return false;
        if (barX10 >= uint32(dnf) * 10) return false;
        return uint256(barX10) * maxTileSpeed(tiles) >= uint256(par) * 10;
    }

    // ------------------------------------------------ MULTIPLE OF BEST TIME
    // Owner ruling 2026-09-28 (research/inverted-ghost.md §5b): TIME_BAR and
    // SCRIPTED ghost difficulty is ONE knob — a multiple (bps, 10_000 = 1.00x)
    // of the trial's BEST time: the time-optimal finish (optimalTicks) for
    // TIME_BAR, the script's validated solo finish for SCRIPTED. It is scored
    // PER RACE: the bud certifies iff EVERY one of the 8 races finishes within
    // ceil(best * multiple) ticks (MEASURED vs the mean rule on the #32 arms,
    // §5b: same INTENDED certification, the DNF-prone memorizers' luck tail
    // closed; and it is exactly "beat a no-contact ghost of that time 8/8").
    // Sane multiples: >= 1.00x (below the optimum is impossible — the pot would
    // lock forever) and a bar STRICTLY inside the tick budget (a bar >= the
    // budget is no time requirement at all, only "finish").
    uint16 internal constant MIN_MULTIPLE_BPS = 10_000;

    /// Time bar in ticks for `multipleBps` of `bestTicks` (ceil).
    function barTicksOf(uint16 bestTicks, uint16 multipleBps) internal pure returns (uint16) {
        return uint16((uint256(bestTicks) * multipleBps + 9_999) / 10_000);
    }

    /// The trial's TIME-OPTIMAL finish in ticks from its SLOWEST start (races
    /// shuffle starts, D10, and a per-race bar must be meetable from every
    /// start): BFS over the engine's deterministic movement (QRulesV1.calcNewPos
    /// + applyTileEffects): a move covers speed(current tile) cells, only the
    /// destination is checked (boost teleports), out-of-bounds clamps to the
    /// edge, a movement-blocking destination bounces (no progress), a sticky
    /// landing skips one turn (+1 tick) unless it finishes, a finish tile ends
    /// the race on landing. Intact crates count as enterable road and hurdles
    /// as walls (no fire/jump verbs) — so on crate tracks this is a LOWER bound
    /// and on hurdle tracks (jump shortcuts) an upper one. On plain movement
    /// tracks it is exact (W1 trial 0x21: 33 = the validated BFS script).
    /// O(starts * cells); returns type(uint16).max if a start cannot finish.
    function optimalTicks(uint8 w, uint8 h, bytes memory tiles, bytes memory starts) internal pure returns (uint16 best) {
        for (uint256 s; s + 1 < starts.length; s += 2) {
            uint16 t = _bfsFrom(w, h, tiles, uint256(uint8(starts[s + 1])) * w + uint8(starts[s]));
            if (t > best) best = t;
        }
    }

    /// One start's time-optimal finish. Nodes: cell i (free to move) and
    /// n + i (landed on sticky cell i: this tick is the skipped turn).
    function _bfsFrom(uint8 w, uint8 h, bytes memory tiles, uint256 s0) private pure returns (uint16) {
        uint256 n = uint256(w) * h;
        uint16[] memory dist = new uint16[](2 * n);
        uint256[] memory q = new uint256[](2 * n);
        for (uint256 i; i < 2 * n; i++) dist[i] = type(uint16).max;
        dist[s0] = 0;
        q[0] = s0;
        uint256 qh;
        uint256 qt = 1;
        while (qh < qt) {
            uint256 c = q[qh++];
            uint16 nd = dist[c] + 1;
            if (c >= n) { // the skipped turn, then free at the same cell
                if (dist[c - n] == type(uint16).max) {
                    dist[c - n] = nd;
                    q[qt++] = c - n;
                }
                continue;
            }
            uint8 b = uint8(tiles[c]);
            uint256 sp = TileTable.fireable(b) ? 1 : TileTable.speed(b);
            for (uint256 a; a < 4; a++) {
                uint256 d = _dest(w, h, tiles, c, a, sp);
                uint8 db = uint8(tiles[d]);
                if (TileTable.isFinish(db)) return nd;
                if (TileTable.isSticky(db)) d += n;
                if (dist[d] == type(uint16).max) {
                    dist[d] = nd;
                    q[qt++] = d;
                }
            }
        }
        return type(uint16).max;
    }

    /// calcNewPos: destination cell of action a (U D L R) at speed sp.
    function _dest(uint8 w, uint8 h, bytes memory tiles, uint256 c, uint256 a, uint256 sp)
        private
        pure
        returns (uint256)
    {
        int256 x = int256(c % w);
        int256 y = int256(c / w);
        if (a == 0) y -= int256(sp);
        else if (a == 1) y += int256(sp);
        else if (a == 2) x -= int256(sp);
        else x += int256(sp);
        if (x < 0) x = 0;
        if (y < 0) y = 0;
        if (x >= int256(uint256(w))) x = int256(uint256(w)) - 1;
        if (y >= int256(uint256(h))) y = int256(uint256(h)) - 1;
        uint256 d = uint256(y) * w + uint256(x);
        return TileTable.movementBlocking(uint8(tiles[d])) ? c : d;
    }

    /// Fastest movement speed any tile on the track grants (>= 1).
    function maxTileSpeed(bytes memory tiles) internal pure returns (uint256 v) {
        v = 1;
        for (uint256 i; i < tiles.length; i++) {
            uint8 sp = TileTable.speed(uint8(tiles[i]));
            if (sp > v) v = sp;
        }
    }

    /// Car 0's tally of an EVENT_COUNT class for `runner`'s last race — a copy of
    /// WorldCampaign.sol's free `eventTally` (EV_DELIVER via the CARRY readout,
    /// anything else via the harvest readout; empty -> 0).
    function eventTally(QRaceEngine engine, address runner, uint8 eventClass) internal view returns (uint32) {
        if (eventClass == MS_EV_DELIVER) {
            (, uint16[] memory dv) = engine.getLastRaceCarry(runner);
            return dv.length != 0 ? uint32(dv[0]) : 0;
        }
        uint16[] memory hv = engine.getLastRaceHarvest(runner);
        return hv.length != 0 ? uint32(hv[0]) : 0;
    }
}
