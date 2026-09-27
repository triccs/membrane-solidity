// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {QBrainLib} from "./QBrainLib.sol";
import {TileTable} from "./TileTable.sol";

/// @title QRaceEngine — Solidity port of membrane-core/contracts/race-engine
/// @notice On-chain Q-learning race simulation. Cars sense only their 4
///         speed-offset neighbors (a 16-bit state hash), pick actions via
///         Best / epsilon-greedy / epsilon-decay over a per-car Q-table
///         (int8[4] per state), and — when training — apply a reverse-pass
///         TD(0) update after the race. All math mirrors the Rust:
///           ALPHA=0.1 (upgradable via alphaPpm), GAMMA=0.9, Q in [-128,127].
///
/// Documented divergences from the Rust source (race-engine/src/contract.rs):
///   D1: the Rust simulate_tick misaligns its new_positions array when a
///       stuck/finished car precedes an active one; this port keys every
///       per-tick array by car index.
///   D2: finished cars are excluded from collision detection.
///   D3: RPS collision resolution is inlined instead of a cross-contract
///       query to rps-engine. NOTE: the inline is a SINGLE throw (a drawn
///       throw settles the duel by seeded coin), not the best-of-3 the docs
///       long claimed — a true first-to-2 exists behind cfg.bo3Duels (D16).
///   D4: alpha is a parameter (game upgrade); the Rust hardcodes 0.1.
///   D5: non-training races may carry a small per-car epsilon ("race nerves")
///       through the same EpsilonGreedy path; the Rust only exposes epsilon
///       under training_mode.
///   P1 (parity quirk kept): calculate_action_reward reads the car's FINAL
///       hit_wall flag for every history step, because the Rust history tuple
///       stores no per-step wall flag (contract.rs:2136). Kept as-is.
///   F1: fixed-point 1e6 arithmetic replaces the Rust f32 in the Q-update,
///       with half-away-from-zero rounding matching f32::round.
///   D7: backward moves are charged the progress of the tile LEFT, not the tile
///       arrived at. The Rust charges arrival, so a forward+back oscillation
///       nets +1 — a positive-reward cycle brains lock onto, which made MORE
///       training produce WORSE racing. Measured; see README.
///   D8: dead heats are broken by seeded PRNG. The Rust's stable sort awards
///       them to the lower car index, i.e. always the player.
///   D12: the observation alphabet is extended past the Rust's 5 TileFlags,
///       backward-compatibly (nibble values 5/6 never occur under legacy
///       inputs, so every trained brain keeps its rows and merely encounters
///       new states):
///       - Paint (flag 6): tile byte with a ZERO speed nibble (0x00-0x0F,
///         canonically 0x00) — physics identical to road (tileSpeed treats
///         speed 0 as 1), visible-only. Lets track authors texture-distinguish
///         lanes/corridors without goo penalties or boost physics; no current
///         track uses a zero speed nibble.
///       - Opponent (flag 5): a live unfinished car on the looked-at cell,
///         gated by cfg.opponentSense (default false = exact legacy hashes).
///         Only learnable if training includes multi-car episodes.
///       Max states 7^4 = 2401 (from 625); storage still grows only with
///       states actually visited.
///   D13: TRAINING START ROTATION, gated on equidistant starts. Solo
///       training previously always started at starts[0] (the D10 shuffle is
///       the identity for n=1), while races shuffle starts — so brains raced
///       from corridors they never trained (measured: the untrained corridor
///       turns multi-start races into a ~54% lottery; rotation restores 70%
///       skill-tracking — research/line-spread-tracks.md). Training episodes
///       on tracks where EVERY start is exactly par (TrackManager
///       .equidistantStarts) now round-robin the start via seed % numStarts.
///       Legacy tracks with unequal clustered starts (e.g. ROOKIE, 10/11/12/
///       11) are exempt: their searched budgets assume fastest-line training,
///       and rotating them at budget measurably breeds duds
///       (test/D13Probe.t.sol). Non-training races are byte-identical.
///   D14: MERIT-PRIORITY CONTENTION, gated on cfg.contentionMode=1 (default 0
///       = legacy). A contested tile goes to the car whose CURRENT cell has
///       strictly higher BFS progress (closer to the finish); the seeded RPS
///       duel resolves only exact dead heats. Rationale: on quad-start tracks
///       ~97% of 4-car races ended in a finish-adjacent RPS duel, so a lead
///       earned over the whole race was voided by dice at the last tile
///       (research/terminal-contention.md). Merit-resolved contentions skip
///       the RPS bandit entirely — no throws, no learning, no win/loss
///       counters. The loser still stays in place and eats the step, exactly
///       as under RPS, so the RankTick step-pricing invariant is unchanged.
///   D15: FINISH-ZONE NO-CONTACT, gated on cfg.noContactTiles=N (default 0).
///       A conflict whose CONTESTED tile lies within N tiles of the finish
///       (fastest - progress < N; exact for par <= 255 tracks) is not
///       resolved at all: both cars move, may overlap, no duel, no rps event.
///       Contention elsewhere on the track is unchanged. Note overlap can
///       produce same-step finishes, which rankCars breaks by seeded PRNG
///       (D8) — the lottery may reappear there; measured in the research doc.
///   D16: BEST-OF-3 DUELS, gated on cfg.bo3Duels (default false = legacy).
///       The D3 inline was in fact SINGLE-throw, with a drawn throw settling
///       the whole duel by seeded coin — ~1/3 of duels were literal coin
///       flips. Bo3 plays first-to-2 DECISIVE rounds; drawn rounds re-throw
///       (both brains still learn from them); 7-round cap then seeded coin
///       (practically unreached). Amplifies any learned RPS edge (p ->
///       p^2(3-2p)) and removes the draw-coin path; per-round learning and
///       win/loss/draw counters tick per throw, so records grow faster.
///       NOTE (2026-08-30): bo3Duels is NO LONGER wired at any venue — Lane
///       Blotto (D17) is the shipped duel game. bo3Duels stays a default-off
///       engine flag for the pinned RPS tests (DuelSkill.t.sol) and research.
///       It only affects the RPS path; Blotto has its own first-to-3 structure.
///   D17: PLUGGABLE DUEL GAME, gated on cfg.duelGame (default 0 = RPS,
///       byte-exact legacy). duelGame=1 is LANE BLOTTO: each pet picks one
///       of 8 preset splits of 6 power across 3 lanes; strictly-more points
///       takes a lane, more lanes taken wins the round, equal is a drawn
///       round (re-thrown); first to 3 decisive rounds, 15-round cap then
///       seeded coin (~30% of converged-vs-converged duels — mirrored splits
///       draw — vs 35.5% EXPLICIT coin in single-throw RPS whose remaining
///       64.5% was also equilibrium 50/50). Rationale: RPS's equilibrium is uniform,
///       so a random opponent is UNEXPLOITABLE — trained-vs-random is 50/50
///       by game theory no matter how good the brain is. The Blotto menu
///       contains dominated splits that random play wastes mass on, so
///       pruning mistakes IS an edge (measured ~88% trained-vs-random, no
///       fixed pure split beats the learner, monotone frozen-policy ladder —
///       research/duel-game-search.md). Brain: 9 states (opponent's last
///       split index, 8 = first round — reusing Car.rpsLastOpp) x 8 actions,
///       int8, alpha 0.25, 15% explore. Same rpsDuel entry point, same
///       boolean result, same 3-byte rps event stream; win/loss/draw
///       counters are shared with RPS as the car's duel record. duelOnce is
///       a measurement-only harness (callers-gated) driving one duel outside
///       any race, with per-side random/freeze/force knobs that stay zero on
///       the race path. WIRED (2026-08-30): duelGame=1 is hardwired at every
///       non-training multi-car venue — PocketGP tier race / ghost settle /
///       daily, Wagers pvp settle, Workshop race — replacing the D16 bo3
///       writes. GhostPack sites are solo/training (no duels) and untouched.
contract QRaceEngine {
    // --- constants (contract.rs:60-92) ---
    int256 internal constant GAMMA_PPM = 900_000; // 0.9
    uint32 internal constant DEFAULT_ALPHA_PPM = 100_000; // 0.1
    int256 internal constant MAX_Q = 127;
    int256 internal constant MIN_Q = -128;
    uint8 internal constant DEFAULT_BOOST_SPEED = 3;
    uint16 public constant MAX_TICKS = 100;            // default & product race length
    /// Hard ceiling on the tick budget any caller can request. MEASURED basis
    /// (test/GasCeiling.t.sol): the worst-case cold 4-car race on the largest
    /// admissible track (TrackManager.MAX_TRACK_CELLS) stays under the 24M
    /// practical block budget at this tick count; the dominant cost is ~linear
    /// in ticks, so 200 ticks roughly doubles it and blows the budget. Every
    /// production venue leaves cfg.maxTicks == 0 and thus runs MAX_TICKS; this
    /// bound only caps a caller that explicitly over-requests. Equal to
    /// MAX_TICKS today, so race behavior is unchanged.
    uint16 public constant MAX_RACE_TICKS_BOUND = 100;

    uint8 internal constant F_WALL = 1;
    uint8 internal constant F_STICKY = 2;
    uint8 internal constant F_FINISH = 4;

    /// P2 crate (research/p3-staging.md S1): a SMASHABLE obstacle, the SHOOT-
    /// world prerequisite. Encoded as the single byte 0xF0 — every flag bit
    /// (WALL=bit0, STICKY=bit1, FINISH=bit2, START=bit3) is CLEAR, so no
    /// existing flag-driven path fires on it, and the high nibble is 0xF, a
    /// speed value no authored track uses (max shipped tile is 0x2_). It cannot
    /// collide with any canonical tile: wall/goo/finish/start all set a low-
    /// nibble bit 0xF0 lacks; boost is tileSpeed>=3 but isCrate() is checked
    /// BEFORE tileSpeed everywhere the byte is interpreted; paint is nibble 0
    /// (0x00). An INTACT crate OBSERVES as a wall (observation-level only — the
    /// tile grid in storage is NEVER mutated); once smashed it behaves and
    /// observes as speed-1 road. The intact/smashed state lives in a race-local
    /// overlay (Sim.crateIntact), reset every race.
    uint8 internal constant CRATE = 0xF0;
    /// X-AFF (research/l2-rules-as-data.md, 2026-09-05): a SECOND fireable tile
    /// class — the "NOVA crate", byte 0xF1. Same encoding family as CRATE (all
    /// flag bits clear, high nibble 0xF), so it too cannot collide with any
    /// canonical tile and the reachability BFS already treats it as passable.
    /// It exists to test the affordance claim of the L2 rules-as-data memo: the
    /// FIRE verb's senses are AFFORDANCE-shaped, not identity-shaped, so a brain
    /// that only ever saw 0xF0 must engage 0xF1 identically with zero retraining.
    uint8 internal constant NOVA_CRATE = 0xF1;
    /// The FIRE verb's AFFORDANCE predicate — the single test the whole fire/
    /// sense/smash/overlay path keys off. A byte is "fireable" iff it is a crate
    /// class; identity beyond that is never read downstream. isCrate delegates
    /// here so EVERY existing 0xF0 comparison site becomes affordance-typed at
    /// once — the property under test in X-AFF. With no 0xF1 tile on a track the
    /// predicate is byte-exact with the old `b == CRATE` (0xF1 is authored
    /// nowhere), so every legacy replay is unchanged.
    /// L2 step 1 (research/l2-rules-as-data.md): the affordance predicates are
    /// now ROWS of the default tile-class table (TileTable), and these are the
    /// engine's local adapters onto them — so every existing call site is
    /// table-routed with no change of its own. isFireable == TileTable.fireable,
    /// byte-exact with the old `b == CRATE || b == NOVA_CRATE`.
    function isFireable(uint8 b) internal pure returns (bool) { return TileTable.fireable(b); }
    function isCrate(uint8 b) internal pure returns (bool) { return isFireable(b); }
    /// MOVEMENT-BLOCKING affordance row (TileTable.movementBlocking), DERIVED
    /// from the affordance bits: a fireable is never a movement wall BY
    /// CONSTRUCTION. This one row replaces the six hand-placed
    /// `& F_WALL != 0 && !isFireable` flag-nibble-plus-exclusion checks X-AFF
    /// had to scatter (research/l2-rules-as-data.md X-AFF MEASURED, the lesson).
    function movementBlocking(uint8 b) internal pure returns (bool) { return TileTable.movementBlocking(b); }

    /// P3 hurdle (research/p3-staging.md S2, owner 2026-09-05): JUMP's own tile,
    /// as crates are FIRE's. Byte 0xE0 — all flag bits clear, high nibble 0xE
    /// unused as a speed by any authored track; full-byte check BEFORE any
    /// nibble interpretation, exactly like isCrate, so it cannot collide with
    /// canonical tiles. Hurdles are NON-ENTERABLE for movement (wall-like
    /// bounce), observe as WALL canonically, are NOT smashable/shootable (crates
    /// own that; a hurdle blocks the fire scan like a wall), and are the ONLY
    /// intermediate a JUMP may cross — walls stay absolute, authors can trust
    /// containment forever. See TrackManager.HURDLE for the BFS jump edges.
    uint8 internal constant HURDLE = 0xE0;
    /// L2 step 1: the JUMP-affordance (traversable-barrier) row of the default
    /// tile-class table (TileTable.traversable), byte-exact with `b == HURDLE`.
    function isHurdle(uint8 b) internal pure returns (bool) { return TileTable.traversable(b); }

    /// L2 step 2b (research/l2-rules-as-data.md, research/coop-farming.md): the
    /// CONTACT-affordance row of the default tile-class table (TileTable.isPlot),
    /// byte 0xD0 — the harvest PLOT. The FIRST tile class with a STATE MACHINE +
    /// TIMER: untended -CONTACT-> tended -TIMER(mode.ripenTicks)-> ripe -CONTACT->
    /// harvested (emits an EV_HARVEST event). Non-blocking road (movementBlocking
    /// is false by construction), so a car drives ONTO it and the CONTACT verb is
    /// the tend/harvest — no new action. Race-local state lives in Sim.plotState /
    /// Sim.plotTendTick, seeded once per race exactly as the crate overlay is;
    /// authored nowhere in existing tracks, so every legacy replay is byte-exact.
    function isPlot(uint8 b) internal pure returns (bool) { return TileTable.isPlot(b); }
    /// CARRY v1 (research/verb-frontier.md, the co-op sweep's #1 verb): the CONTACT
    /// pickup/drop affordances. An item tile (0x90) with EMPTY hands auto-picks-up;
    /// a deposit tile (0xA0, the "DEPOSIT-ON-ROUTE belt") while HOLDING auto-drops
    /// + emits EV_DELIVER. ZERO new actions (drive-onto contact, the harvest/P2
    /// pattern). Both are non-blocking road (reservedClass), authored nowhere in
    /// existing tracks, and only read when a race arms carryEnabled — so every
    /// legacy replay is byte-exact. The "holding" bit is the FIRST internal-state
    /// sense (all prior senses are world-relative); see raceStateHash CARRY_HOLD_BIT.
    function isPickupItem(uint8 b) internal pure returns (bool) { return TileTable.isPickupItem(b); }
    function isDeposit(uint8 b) internal pure returns (bool) { return TileTable.isDeposit(b); }
    // Plot STATE-MACHINE states (Sim.plotState byte per cell). RIPE is DERIVED
    // (lazy), never stored: a tended plot reads ripe once mode.ripenTicks ticks
    // have elapsed since plotTendTick (plotStateAt) — no per-tick cell scan, the
    // crate-overlay discipline (act only on contact/observe).
    uint8 internal constant P_UNTENDED = 0;
    uint8 internal constant P_TENDED = 1;
    uint8 internal constant P_RIPE = 2;
    uint8 internal constant P_HARVESTED = 3;
    uint8 internal constant DEFAULT_RIPEN_TICKS = 3; // used when a plot track leaves cfg.ripenTicks 0

    /// P3 FIRE (research/p3-staging.md S2, owner 2026-09-05 FINAL): auto-aim
    /// WITHIN THE VISIBILITY CONE. Fire destroys the nearest intact crate within
    /// this many cells across the PRE-move heading axis plus both perpendiculars
    /// — BACKWARD EXCLUDED (facing stays meaningful). Per-axis outward scan:
    /// walls (and hurdles) block, smashed crates pass; nearest-by-range wins,
    /// ties heading-first then left then right. v1 has no ammo/cooldown.
    uint8 internal constant SHOOT_RANGE = 3;

    // --- storage ---
    address public owner;
    mapping(address => bool) public callers;   // may runRace (game, workshop)
    TrackManager public immutable trackManager;

    /// Lever 2: qTable stores a PACKED word per (carId, stateHash) instead of a
    /// bare int8[4]. Bytes 0..3 hold the 4 int8 Q-values (little-endian, two's
    /// complement); bit 32 (Q_SEEN_BIT) is the "seen" sentinel that used to live
    /// in a SEPARATE `qSeen` map. Folding it here removes one cold SLOAD per
    /// state read in chooseAction/applyQUpdates (the qSeen probe and the qTable
    /// read were two distinct slots). Q-values and action choices are bit-for-bit
    /// unchanged — see _packQ/_unpackQ; the differential tests are the referee.
    mapping(uint256 => mapping(uint32 => uint256)) internal qTable;
    uint256 internal constant Q_SEEN_BIT = 1 << 32;

    function _packQ(int8[4] memory q) internal pure returns (uint256 w) {
        w = Q_SEEN_BIT
            | uint256(uint8(q[0]))
            | (uint256(uint8(q[1])) << 8)
            | (uint256(uint8(q[2])) << 16)
            | (uint256(uint8(q[3])) << 24);
    }
    function _unpackQ(uint256 w) internal pure returns (int8[4] memory q) {
        q[0] = int8(uint8(w));
        q[1] = int8(uint8(w >> 8));
        q[2] = int8(uint8(w >> 16));
        q[3] = int8(uint8(w >> 24));
    }

    /// --- RPS brain (port of membrane-core's rps-engine) -------------------
    /// Corner duels used to be a pure coin flip: the winner fell out of a
    /// seeded hash, so there was nothing to learn and nothing to show a player.
    /// Now each car carries a tiny bandit over throws, keyed by what the
    /// opponent threw last time it met one (state 3 = "never duelled").
    ///   state:  0..2 = opponent's previous throw, 3 = no history
    ///   action: 0 rock, 1 paper, 2 scissors
    mapping(uint256 => mapping(uint8 => int8[3])) internal rpsQ;
    mapping(uint256 => uint32) public rpsWins;
    mapping(uint256 => uint32) public rpsLosses;
    mapping(uint256 => uint32) public rpsDraws;
    int256 internal constant RPS_ALPHA_PPM = 250_000;   // 0.25 — few samples, learn fast

    /// --- D17: Lane Blotto duel brain ----------------------------------
    /// 8 preset splits of 6 power across lanes L0/L1/L2, packed 3 nibbles
    /// per action (L0 | L1<<4 | L2<<8), action k at bit k*12:
    ///   0:(0,6,0) 1:(1,4,1) 2:(1,5,0) 3:(2,0,4)
    ///   4:(2,4,0) 5:(3,1,2) 6:(4,2,0) 7:(6,0,0)
    /// Menu found by exhaustive search over all C(28,8) split menus: max
    /// best-response edge vs uniform (+0.625/round) subject to NO action
    /// that never loses (the first hand menu had one — meta collapse) and
    /// >=2 dominated "trap" splits for random play to waste.
    uint96 internal constant BLOT_SPLITS = 0x006024213042402051141060;
    /// state 0..7 = opponent's last split, 8 = first round of a duel
    mapping(uint256 => mapping(uint8 => int8[8])) internal blotQ;

    mapping(uint256 => uint32[]) internal qStates;

    /// --- v1 neural brains (research/neural-brain-spike.md staging) --------
    /// 0 = tabular (legacy, default), 1 = linear head, 2 = MLP 72->16->4,
    /// 3 = MLP 72->16->9 (movement + strafe-fire + JUMP; P3 skill-stacking, only
    /// kind that emits actions 4..8). See QBrainLib and research/p3-staging.md S2.
    /// NN cars keep the SAME observation (raceStateHash nibbles), the same
    /// action-selection machinery (int8[4] rows through bestTie/epsPick, same
    /// in-race cache), and the same reward function; only the Q-function
    /// representation changes. Weights are int8 packed 32/word (QBrainLib);
    /// a whole MLP brain is 21 words — flat weight I/O per training race
    /// instead of one SSTORE per newly-seen state.
    mapping(uint256 => uint8) public brainKind;
    mapping(uint256 => uint256[]) internal nnW;
    mapping(uint256 => uint32) internal nnSeed; // init seed, reused by resetBrain

    struct LastRace {
        uint8 tierTag;
        bool training;
        uint16 ticks;
        uint8 numCars;
        uint8 subjectRank;   // rank of car index 0
        bytes32 replayHash;  // Lever 1: keccak256(abi.encode(pbp, rps)) — a
                             // tamper-evident commitment to the replay that is
                             // now delivered by the RaceReplay event, not SSTORE'd
        bytes rankIdx;       // car indexes in finishing order
        uint16[] steps;
        bytes finishedFlags; // 1 byte per car
        // DEATHMATCH readout (research/deathmatch.md). Populated only when the
        // stored race ran with cfg.dmHp > 0; empty otherwise. Read via
        // getLastRaceDm. Off the replay path (does not touch replayHash/pbp).
        uint16[] dmHits;     // fire hits dealt, per car
        bytes dmAlive;       // 1 = alive at race end, 0 = eliminated, per car
        uint16[] dmOutTick;  // 1-based elimination tick, per car (0 = alive)
        // L2 step 2b HARVEST readout: per-car harvest tally. Populated only when
        // the stored race ran EVENT_COUNT; empty otherwise. Off the replay path
        // (does not touch replayHash/pbp). Read via getLastRaceHarvest.
        uint16[] harvests;
        // RAM v1 readout (research/verb-frontier.md): per-car shove tally.
        // Populated only when the stored race ran ramEnabled; empty otherwise.
        // Off the replay path (does not touch replayHash/pbp). Read via
        // getLastRaceRams.
        uint16[] rams;
        // CARRY v1 readout (research/verb-frontier.md): per-car cumulative pickups
        // and deliveries. Populated only when the stored race ran carryEnabled;
        // empty otherwise. Off the replay path. Read via getLastRaceCarry. Pickups
        // and delivers together diagnose which loop half a brain learned.
        uint16[] pickups;
        uint16[] delivers;
        // DRAFT v1 readout (research/verb-frontier.md): per-car slipstream tally
        // (successful +1-cell advances while tucked behind a rival). Populated only
        // when the stored race ran draftEnabled; empty otherwise. Off the replay
        // path (does not touch replayHash/pbp). Read via getLastRaceDrafts.
        uint16[] drafts;
    }
    mapping(address => LastRace) internal lastRace;

    /// Lever 1: the tick-by-tick replay used to be SSTORE'd (1–2 KB) into
    /// lastRace[player].pbp/.rps on every race — the single largest storage cost
    /// in runRace. It is now emitted here and only committed to on-chain (the
    /// keccak in LastRace.replayHash). Off-chain viewers reconstruct animation by
    /// filtering this log by `player` (the tx receipt pins the exact race) and
    /// decoding pbp/rps with the identical 3-byte layout as before:
    ///   pbp: (ticks+1) x numCars x 3 bytes {x, y, flags}
    ///   rps: 3-byte entries {tick, winnerCarIdx, loserCarIdx}
    /// Render-relevant MODE info (2026-09-27, DEV-NOTES "replay format gaps"):
    ///   modeFlags: bit0 = carryEnabled, bit1 = ramEnabled, bit2 = draftEnabled,
    ///              bits 3-7 reserved = 0 (bit3 is earmarked for a plot/harvest
    ///              switch; plots are TRACK-driven today — no cfg switch — so a
    ///              renderer detects them from the 0xD0 tile bytes).
    ///   ripenTicks: the EFFECTIVE plot ripen timer (cfg.ripenTicks, or
    ///              DEFAULT_RIPEN_TICKS when cfg left it 0) — i.e. mode.ripenTicks.
    /// Both are OFF the commitment: replayHash stays keccak256(abi.encode(pbp, rps)).
    event RaceReplay(
        address indexed player, uint16 ticks, uint8 numCars, bytes pbp, bytes rps, uint8 modeFlags, uint8 ripenTicks
    );

    error NotAuthorized();

    constructor(TrackManager tm) { owner = msg.sender; trackManager = tm; }
    function setCaller(address c, bool ok) external { if (msg.sender != owner) revert NotAuthorized(); callers[c] = ok; }
    function setGame(address g) external { if (msg.sender != owner) revert NotAuthorized(); callers[g] = true; }

    // ------------------------------------------------------------------ RNG
    /// contract.rs:105-121, exact u32 wrapping semantics
    function pseudoRandom(uint32 seed, uint32 modulus) internal pure returns (uint32) {
        unchecked { return (1103515245 * seed + 12345) % modulus; }
    }
    function mixSeed(uint32 a, uint32 b) internal pure returns (uint32 x) {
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
    struct Trk { uint8 w; uint8 h; uint16 fastest; bytes tiles; bytes progress; bytes starts; bytes ext; }

    function dirDelta(uint256 k) internal pure returns (int32 dx, int32 dy) {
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
    function tileByte(Trk memory t, int32 x, int32 y) internal pure returns (uint8) {
        return uint8(t.tiles[uint256(int256(y)) * t.w + uint256(int256(x))]);
    }
    function progressAt(Trk memory t, int32 x, int32 y) internal pure returns (uint8) {
        return uint8(t.progress[uint256(int256(y)) * t.w + uint256(int256(x))]);
    }
    function inBounds(Trk memory t, int32 x, int32 y) internal pure returns (bool) {
        return x >= 0 && y >= 0 && x < int32(uint32(t.w)) && y < int32(uint32(t.h));
    }
    /// L2 step 1: the SPEED row of the default tile-class table
    /// (TileTable.speed), byte-exact with the old `b >> 4` (0 -> 1).
    function tileSpeed(uint8 b) internal pure returns (uint8 s) {
        return TileTable.speed(b);
    }

    /// contract.rs:1309-1348 — 4 dirs x 4-bit TileFlag, lookahead scaled by
    /// current speed, OOB counts as Wall.
    /// TileFlag: Wall=0 Sticky=1 Boost=2 Finish=3 Normal=4 Paint=6 (D12;
    /// Opponent=5 is overlaid by raceStateHash, not here — this pure view
    /// stays position-only for UI/tooling).
    /// D9: the Rust compares speed_modifier > DEFAULT_BOOST_SPEED, so a
    /// standard boost(3) pad hashed as plain Normal and pets could not learn to
    /// seek one. Measured both ways: on maps where pads sit OFF the racing line
    /// visibility is a wash or worse, but on maps where pads sit ON it,
    /// convergence rose on 3 of 4 maps (60%->90%, 80%->100%) and one map's laps
    /// got 22% faster (12.0 -> 9.3 steps). Pads are now visible, and the track
    /// authors place them on the racing line so the signal is worth having.
    function stateHash(Trk memory t, int32 x, int32 y, uint8 speed) public pure returns (uint32 key) {
        for (uint256 i; i < 4; i++) {
            (int32 dx, int32 dy) = dirDelta(i);
            int32 tx = x + dx * int32(uint32(speed));
            int32 ty = y + dy * int32(uint32(speed));
            uint32 flag;
            if (!inBounds(t, tx, ty)) flag = 0;
            else {
                uint8 b = tileByte(t, tx, ty);
                if (isCrate(b)) flag = 0; // P2: a crate observes as a WALL in the
                                          // canonical/position-only sense. This
                                          // pure view has no race overlay, so it
                                          // always shows the intact appearance;
                                          // raceStateHash flips SMASHED crates to
                                          // road below.
                else if (isHurdle(b)) flag = 0; // P3: a hurdle observes as a WALL
                                                // (non-enterable, never smashed —
                                                // no overlay flip ever applies)
                else if (TileTable.isWall(b)) flag = 0;
                else if (TileTable.isSticky(b)) flag = 1;
                else if (tileSpeed(b) >= DEFAULT_BOOST_SPEED) flag = 2;
                else if (TileTable.isFinish(b)) flag = 3;
                else if (TileTable.isPaint(b)) flag = 6; // paint (D12): road physics, distinct look
                else flag = 4;
            }
            key |= flag << (i * 4);
        }
    }

    // ------------------------------------------------------------- race state
    struct Car {
        uint256 id;
        int32 x; int32 y;
        bool stuck; bool finished; bool hitWall;
        uint16 steps;
        uint8 lastAction;
        uint8 speed;
        uint16 histLen;
        uint32[] histHash;
        uint8[] histAct;
        uint16[] histTile;   // pre-move tile index (the Rust stores the tile struct)
        uint16 cacheLen;
        uint32[] cacheHash;
        int8[4][] cacheQ;
        uint8 rpsLastOpp;   // 0..2 = what the last opponent threw, 3 = none
        uint8 kind;         // brainKind snapshot for this race (0 = tabular)
        int256[] model;     // unpacked NN params, loaded once per race (kind != 0)
        uint32[] histExt;   // NN cars: ext observation per history entry
        uint32[] cacheExt;  // NN cars: ext key beside cacheHash (no aliasing)
        bool crateSmash;    // P2: this tick the car removed a crate — a contact
                            // smash (move blocked, car stayed put) OR a P3 SHOOT
                            // hit. Replay flag bit3. Reset each tick beside
                            // hitWall. Field index 21 -> offset 0x2a0; the later
                            // `heading` append leaves this offset (and every
                            // earlier field's) unchanged, so writeSnapshot's
                            // 0x2a0 read still lands here.
        uint8 heading;      // P3 (research/p3-staging.md S2): current facing
                            // 0-3 in dirDelta order (U/D/L/R). Set to the move
                            // direction d by movement (0-3, d=act) and strafe-
                            // fire (4-7, d=act-4, AFTER the fire resolves along
                            // the OLD heading); JUMP (8) acts along heading and
                            // leaves it unchanged. Initialized to 1 (down —
                            // ladders descend). Appended LAST (field index 22 ->
                            // offset 0x2c0) so all prior memory offsets used by
                            // writeSnapshot/cacheFind stay valid; heading itself
                            // is not written to the replay stream.
        uint8[] histCrate;  // INDIVIDUAL crate credit only: per training-step
                            // flag, 1 = this car smashed a crate that tick.
                            // Recorded beside histAct in simulateTick, read in
                            // applyQUpdates to fold cfg.crateReward into the
                            // smashing step's reward. Empty (length 0) unless
                            // cfg.crateReward != 0, so the legacy path allocates
                            // nothing and every crate replay stays byte-exact.
                            // Appended LAST (field index 23 -> offset 0x2e0) so
                            // every writeSnapshot/cacheFind assembly offset
                            // (all <= 0x2c0) stays valid.
        // DEATHMATCH state (research/deathmatch.md). All zero / empty unless
        // cfg.dmHp > 0, so the legacy path never touches them and every crate/
        // replay byte stays exact. All appended AFTER histCrate (field indices
        // 24-29 -> offsets 0x300-0x3a0), so every writeSnapshot / cacheFind
        // assembly offset (all <= 0x2e0) stays valid.
        uint8 hp;         // current HP (set to cfg.dmHp at spawn; 0 = unused).
        bool dmOut;       // eliminated: hp reached 0 -> frozen, non-blocking,
                          // non-collidable, non-targetable.
        bool hitDealt;    // this tick this car landed a fire hit on a rival
                          // (per-tick, reset beside crateSmash; -> histHit).
        uint16 hits;      // cumulative fire hits this car dealt (accessor tally).
        uint16 outTick;   // 1-based tick this car was eliminated (0 = alive).
        uint8[] histHit;  // INDIVIDUAL hit credit: per training-step flag, 1 =
                          // this car landed a fire hit that tick. Allocated only
                          // when cfg.dmHp>0 && cfg.hitReward!=0; read in
                          // applyQUpdates to fold hitReward into the shooter's
                          // step reward. Empty (length 0) on every other path.
        // S-DM2 DODGE (research/deathmatch.md #45, kind-4 only). All zero/empty
        // unless a kind-4 car races in dmMode, so every legacy / kind-3 path is
        // byte-exact. Appended AFTER histHit (field indices 30-33) so every
        // writeSnapshot / cacheFind assembly offset (all <= 0x2e0) stays valid.
        bool dmDodge;     // this tick this car played DODGE (act 9): the fire-
                          // resolution pass negates every incoming hit on it.
        bool dmStun;      // set the tick a DODGE is played; the NEXT tick the car
                          // is stunned (no move, no fire) — the mandatory tradeoff.
        uint8 defTick;    // per-tick defensive credit code (reset beside hitDealt):
                          // 1 = took a hit this tick, 2 = dodged an incoming hit.
        uint8[] histDef;  // per-step copy of defTick; allocated only when
                          // dmHp>0 && hitPenalty!=0. Folded (+/- hitPenalty) into
                          // the step reward in applyQUpdates (defCredit).
        // L2 step 2b HARVEST (research/coop-farming.md). All zero/empty unless a
        // plot track arms harvestReward, so every legacy/crate/dm path is byte-
        // exact. Appended AFTER histDef so every writeSnapshot / cacheFind
        // assembly offset (all <= 0x2e0) stays valid.
        bool harvested;      // this tick this car harvested a ripe plot (per-tick,
                             // reset beside crateSmash). Drives histHarvest; the
                             // replay bit3 is reused via crateSmash on plot-only
                             // tracks (writeSnapshot needs no new offset).
        uint16 harvests;     // cumulative harvests this car made (EVENT_COUNT readout).
        uint8[] histHarvest; // INDIVIDUAL harvest credit: per-step flag, 1 = this
                             // car harvested that tick. Allocated only when
                             // harvestReward != 0; empty (byte-exact) otherwise.
        // RAM / SHOVE (research/verb-frontier.md, RAM v1). Cumulative shoves this
        // car DEALT this race. Only ever incremented when s.mode.ramEnabled
        // (RaceCfg.ramEnabled) — every legacy / dm / harvest path leaves it 0 and
        // reads nothing. Appended LAST (after histHarvest) so every
        // writeSnapshot / cacheFind assembly offset (all <= 0x2e0) stays valid.
        uint16 rams;
        // CARRY v1 (research/verb-frontier.md). All zero/empty unless a race arms
        // carryEnabled, so every legacy / crate / dm / harvest path is byte-exact.
        // Appended AFTER rams so every writeSnapshot / cacheFind assembly offset
        // (all <= 0x2e0) stays valid. `carrying` is the persistent INTERNAL STATE
        // (the holding bit — survives across ticks); `delivered` is the per-tick
        // drop flag (reset beside crateSmash/harvested, drives histDeliver + the
        // reused replay bit3). pickups/delivers are cumulative loop-diagnosis
        // readouts (pickup happens by driving; delivery needs the holding sense to
        // redirect — so pickups>0 & delivers==0 pinpoints a starved delivery half).
        bool carrying;
        bool delivered;
        uint16 pickups;
        uint16 delivers;
        // INDIVIDUAL deliver credit: per-step flag, 1 = this car delivered that
        // tick. Allocated only when deliverReward != 0; empty (byte-exact) else.
        uint8[] histDeliver;
        // DRAFT v1 (research/verb-frontier.md). Cumulative slipstream advances this
        // car earned this race (a +1-cell bonus taken while tucked behind a rival).
        // Only ever incremented when s.mode.draftEnabled (RaceCfg.draftEnabled) —
        // every legacy / dm / harvest / carry path leaves it 0 and reads nothing.
        // Appended LAST so every writeSnapshot / cacheFind assembly offset (all
        // <= 0x2e0) stays valid. There is NO per-tick flag / no history column:
        // DRAFT arms no reward event (the tempo IS the reward, paid through the
        // existing finish-order/progress signal), so it needs no histDraft.
        uint16 drafts;
    }

    struct RaceCfg {
        bool training;
        uint8 epsPct;     // training initial epsilon, percent
        bool decay;
        uint8[] raceEps;  // per-car nerves, percent (non-training; D5)
        uint16 maxTicks;
        uint32 seed;
        uint32 alphaPpm;
        uint8 tierTag;
        bool opponentSense; // D12: live cars appear as flag 5 in observations
        uint8 contentionMode; // D14: 0 = legacy seeded RPS; 1 = merit-priority
        uint8 noContactTiles; // D15: >0 disables contention within N tiles of finish
        bool bo3Duels;        // D16: duels are first-to-2 rounds, draws re-throw
        uint8 duelGame;       // D17: 0 = RPS (legacy), 1 = Lane Blotto
        bool meritTrace; // diagnostics only: when a contention's cars differed in
                         // progress, winner event byte |= 0x80; and if the
                         // higher-progress car won, loser byte |= 0x80. Default
                         // off = legacy byte-exact rps stream.
        uint8 noLearnMask; // bit k: car index k plays its policy (explore kept)
                           // but does NOT write its duel (RPS/Blotto) brain.
                           // Used on the race path to freeze a RETIRED pet's
                           // brain: its movement Q-table is already frozen by
                           // training==false, and this closes the last write
                           // path (the duel minigame). Default 0 = everyone
                           // learns, byte-exact legacy race behavior.
        bool nnExtInputs;  // Tier A/C senses for NN cars (sensor-abi-v1.md):
                           // tile-speed + own-speed columns, plus opponent-
                           // speed columns when opponentSense is also on.
                           // No effect on tabular cars. Default off.
        uint16 nnTrainMask; // NN cars: PER-ACTION-COLUMN TD train mask (S2,
                           // research/p3-staging.md). 0 = legacy FULL TD
                           // (default, byte-compatible). Nonzero = W1/features
                           // FROZEN and ONLY columns whose bit is set train:
                           // the head-only regime that provably cannot destroy
                           // a converged brain (finding #19). headOnly == 0x0F
                           // (kind 2); kind 3 W3 raising uses 0x0F0 (the four
                           // strafe-fire columns 4-7), W4 uses 0x100 (JUMP,
                           // column 8) — movement columns 0-3 stay frozen under
                           // both. No effect on tabular cars.
        // RACE-SCOPED EVENT REWARD (research/coop-farming.md). When a car
        // SMASHES a crate (contact or fire) during a TRAINING race, the smash
        // contributes `crateReward` to a step reward in applyQUpdates. Default
        // 0 = byte-exact legacy (no reward folded, no per-step smash recorded,
        // no per-tick counter allocated — every crate replay stays byte-exact).
        // crateRewardTeam == false: only the SMASHING car is paid (individual
        // credit, via Car.histCrate). crateRewardTeam == true: EVERY car in the
        // race is paid `crateReward` for EACH smash that tick (team credit, via
        // Sim.smashPerTick) — team total reward equals the individual total,
        // just redistributed to all cars. The deathmatch hit-reward will reuse
        // this exact shape. Kind-agnostic: folded at the reward layer, so it
        // applies to tabular and NN brains identically.
        int16 crateReward;
        bool crateRewardTeam;
        // DEATHMATCH (research/deathmatch.md, S-DM v1). dmHp > 0 turns the mode
        // ON with that starting HP per car; 0 (default) leaves EVERY fire / cone
        // / collision / reward path byte-exact legacy (no HP, no car targeting,
        // no allocation). In dmMode the fire scan targets the nearest LIVE rival
        // CAR in the visibility cone (range SHOOT_RANGE, walls + hurdles + intact
        // crates block — cover, backward excluded) BEFORE falling back to the
        // crate scan; a hit decrements the target's hp; at hp 0 the car is OUT
        // (freezes in place like a finished car — no further move, and it no
        // longer blocks / collides / can be targeted). A hit resolves ENTIRELY
        // in the fire path — it never enters the collision-duel machinery.
        // hitReward is the shooter-paid per-hit credit, folded via the same
        // smash-credit seam as crateReward (kind-agnostic reward layer).
        // Replay: a hit sets the crateSmash replay bit3 like a smash; the pbp
        // format is NOT extended for v1 (dm replay rendering deferred). Per-car
        // hit tallies, alive flags, and elimination tick are exposed off the
        // pbp path via getLastRaceDm.
        uint8 dmHp;
        int16 hitReward;
        // S-DM2 DODGE tradeoff reward (research/deathmatch.md #45). When nonzero
        // (and dmHp>0), a car that TAKES a fire hit is charged -hitPenalty on that
        // step and a car that DODGES an incoming hit is paid +hitPenalty on the
        // dodge step — the signal that makes DODGE learnable (avoiding damage is
        // worth something) while the 1-tick stun keeps it from dominating. 0 =
        // no defensive credit recorded/allocated (byte-exact off; the offense-only
        // hitReward path is unchanged). Kind-agnostic reward-layer fold.
        int16 hitPenalty;
        // S-DM2 stun-credit policy (measurement knob). Default false: the stun
        // tick records history as a dodge step, so a hit taken while stunned
        // back-presses the dodge column (dodge is break-even: +hitPenalty avoided
        // on the dodge tick, -hitPenalty taken on the stun tick). true: the stun
        // tick records NO history, so the dodge column is NOT back-pressed and the
        // only stun cost is foregone tempo — used to characterize the dodge
        // knife-edge (never-used vs stall). Off any non-dm path.
        bool dmStunNoHist;
        // L2 step 2b HARVEST (research/coop-farming.md). All additive with zero =
        // legacy byte-exact (the shipped invariant): a plot-free track never
        // allocates or reads any of them, and buildMode maps them 1:1 into the
        // ModeSpec HARVEST rows. harvestReward != 0 arms the plot EVENT_REWARD;
        // harvestRewardTeam selects the finding-#41 TEAM payee. ripenTicks is the
        // plot TIMER (0 -> DEFAULT_RIPEN_TICKS). winCond/winEventClass/winEventTeam
        // expose the EVENT_COUNT WIN-CONDITION selector (winCond == WIN_EVENT_COUNT);
        // winCond 0 keeps the legacy dm?ELIMINATION:FINISH_ORDER derivation.
        int16 harvestReward;
        bool harvestRewardTeam;
        uint8 ripenTicks;
        uint8 winCond;        // 0 = auto (legacy); 2 = EVENT_COUNT
        uint8 winEventClass;  // eventClass tallied under EVENT_COUNT (EV_HARVEST)
        bool winEventTeam;    // team-sum vs per-car tally under EVENT_COUNT
        // RAM / SHOVE (research/verb-frontier.md, RAM v1). false (default) = every
        // movement/collision byte-exact legacy: the RAM resolution pass in
        // simulateTick is skipped entirely, so no nxA/nyA is mutated beyond the
        // legacy path and no rps duel entry is added/removed/reordered. true turns
        // the resolution rule ON: a car MOVING into a STATIONARY rival's cell
        // shoves it one cell along the mover's heading iff the cell behind is free
        // (else the move just stops). No new action column and no new sense channel
        // — the pet reads the enemy-ahead signal off the EXISTING D12 opponentSense
        // flag-5 route nibble (set opponentSense too to train/exploit it). Racing
        // mode: the shove deals no damage; shove-into-hazard damage is a deferred
        // deathmatch follow-up. Kind-agnostic (tabular and NN).
        bool ramEnabled;
        // CARRY v1 (research/verb-frontier.md). All additive with zero/false =
        // legacy byte-exact (the shipped invariant): a non-carry race allocates and
        // reads nothing, and buildMode maps these 1:1 into the ModeSpec CARRY rows.
        // carryEnabled is the MECHANIC gate (arms the pickup/drop contact machinery
        // + the item overlay + the holding sense — like dmHp gates the fire mechanic
        // independent of hitReward), so pickups/drops/carrying update even in a
        // reward-free eval race. deliverReward is the SEPARATE credit (folded only
        // in training, like hitReward); deliverRewardTeam selects the payee, default
        // false = INDIVIDUAL credit (the finding-#47 default ruling). Unlocks
        // CTF/delivery/Overcooked as pure L2 config (EVENT_COUNT + winEventClass =
        // EV_DELIVER). Kind-agnostic mechanic; the SENSE is tabular-only in v1.
        bool carryEnabled;
        int16 deliverReward;
        bool deliverRewardTeam;
        // DRAFT v1 (research/verb-frontier.md). false (default) = every movement/
        // collision byte-exact legacy: the DRAFT resolution pass in simulateTick is
        // skipped entirely, so no nxA/nyA is mutated beyond the legacy/RAM path and
        // no rps duel entry is added/removed/reordered. true turns the move-modifier
        // ON: a car MOVING while TUCKED behind a rival (a live rival occupies the
        // cell exactly `speed` ahead on its heading — THE SAME cell the D12
        // opponentSense flag-5 overlay lights) advances ONE extra cell along its
        // heading iff that cell is free (else the move is unchanged). No new action
        // column, no new sense channel (the pet reads the pocket off the EXISTING
        // flag-5 route nibble — set opponentSense too to train/exploit it), and no
        // reward event (the tempo edge is paid by the existing finish-order signal).
        // Kind-agnostic (tabular and NN). The slipstream CAN overtake (unlike RAM's
        // forward-shove): the drafter ends one cell past the rival's pocket.
        bool draftEnabled;
    }

    // ================= L2 MODE SPEC (step 2a: deathmatch as data) =============
    // The per-race MODE configuration, DERIVED from RaceCfg at race init
    // (buildMode) and stored in Sim.mode. It re-expresses the deathmatch plumbing
    // as three of the four L2 tables (research/l2-rules-as-data.md "The four
    // tables"): the WIN-CONDITION table, the (FIRE,CAR) ENTITY row toggle +
    // CAR/ENTITY PARAMS (carHp), and the EVENT-REWARD table (SMASH/HIT re-keyed
    // from crateReward/hitReward). Racing is winCondition FINISH_ORDER, the
    // (FIRE,CAR) row OFF, carHp 0 — byte-exact legacy. Deathmatch is ELIMINATION
    // + entityFireRow + carHp + a HIT event reward. INTERNAL only: RaceCfg keeps
    // its external shape and maps 1:1, so ABI/storage/callers are unchanged. Not
    // creator-facing (WorldRegistry registration is step 4). The delivery
    // geometries this mode COMPOSES — the cone scan, the car-before-crate
    // priority, the seed-rotated fire-resolution rotation, the dodge/stun verb —
    // stay ENGINE TRUTH (memo "What stays engine truth"); the mode only toggles
    // whether they apply and supplies their params.
    uint8 internal constant WIN_FINISH_ORDER = 0;
    uint8 internal constant WIN_ELIMINATION = 1;
    uint8 internal constant WIN_EVENT_COUNT = 2; // L2 step 2b: most events at maxTicks wins (harvest)
    uint8 internal constant EV_SMASH = 0;   // event class: fire/contact removed a crate
    uint8 internal constant EV_HIT = 1;     // event class: fire hit a rival car (dm)
    uint8 internal constant EV_HARVEST = 2; // L2 step 2b: CONTACT harvested a ripe plot
    uint8 internal constant EV_DELIVER = 3; // CARRY v1: CONTACT dropped a carried item on a deposit
    uint8 internal constant PAYEE_ACTOR = 0; // reward paid to the acting car only
    uint8 internal constant PAYEE_TEAM = 1;  // reward paid to every car per tick-event

    struct ModeSpec {
        uint8 winCondition;   // FINISH_ORDER | ELIMINATION (the finish/allDone rule)
        uint8 carHp;          // CAR/ENTITY PARAMS: starting HP/car; 0 unless ELIMINATION
        bool entityFireRow;   // the (FIRE,CAR) row: fire targets a rival car before a crate
        // EVENT-REWARD rows (eventClass -> amount, payee). amount 0 = DISARMED:
        // no fold, no allocation, byte-exact — matching the shipped crateReward/
        // hitReward seam exactly. SMASH is mode-agnostic (coop-farming uses it in
        // FINISH_ORDER too); HIT is ELIMINATION-only, ACTOR-paid in v1.
        int16 smashReward; uint8 smashPayee; // EV_SMASH  (<- crateReward/crateRewardTeam)
        int16 hitReward;   uint8 hitPayee;   // EV_HIT    (<- hitReward)
        int16 hitPenalty;  // dodge defensive credit (S-DM2). The dodge STATUS
                           // effect (stun) itself stays engine code — the L2
                           // status-effect table is a deferred 5th table (memo).
        // L2 step 2b HARVEST (research/coop-farming.md). The plot state machine's
        // TIMER param + its EVENT-REWARD row. amount 0 = DISARMED (no fold, no
        // allocation) exactly like SMASH/HIT, so a plot-free track is byte-exact.
        // TEAM payee is the finding-#41 ruling (perfect division of labor).
        uint8 ripenTicks;                        // TIMER: tended -> ripe delay
        int16 harvestReward; uint8 harvestPayee; // EV_HARVEST (<- harvestReward/harvestRewardTeam)
        // WIN-CONDITION extra fields for EVENT_COUNT (win by event tally at
        // maxTicks). Inert unless winCondition == WIN_EVENT_COUNT.
        uint8 winEventClass; // which eventClass is tallied (EV_HARVEST for harvest mode)
        bool winTeamSum;     // true = team-sum tally, false = per-car
        // RAM / SHOVE resolution rule (research/verb-frontier.md, RAM v1). The
        // (MOVE-into-occupied -> SHOVE) delivery geometry stays engine truth; this
        // flag only decides WHETHER it applies. false = byte-exact legacy.
        bool ramEnabled;     // <- cfg.ramEnabled
        // CARRY v1 (research/verb-frontier.md). carryEnabled arms the pickup/drop
        // CONTACT machinery + item overlay + holding sense; deliverReward/payee is
        // the EV_DELIVER event-reward row (amount 0 = DISARMED, byte-exact, like
        // SMASH/HIT/HARVEST). Default false/0 = legacy byte-exact.
        bool carryEnabled;                       // <- cfg.carryEnabled
        int16 deliverReward; uint8 deliverPayee; // EV_DELIVER (<- deliverReward/deliverRewardTeam)
        // DRAFT v1 (research/verb-frontier.md). The (MOVE-while-tucked -> +1-cell
        // SLIPSTREAM) delivery geometry stays engine truth; this flag only decides
        // WHETHER it applies. false = byte-exact legacy.
        bool draftEnabled;   // <- cfg.draftEnabled
    }

    /// Derive the per-race ModeSpec from RaceCfg (L2 step 2a). Every value maps
    /// 1:1 from the existing fields, so the mode reads below are byte-exact with
    /// the `cfg.dmHp > 0` / `cfg.crateReward` checks they replace. Pure, built
    /// ONCE per race (not per-cell/per-tick — the step-1 flat-gas concern was
    /// per-cell memory structs; one per-race struct is negligible).
    function buildMode(RaceCfg memory cfg) internal pure returns (ModeSpec memory m) {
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
    function replayModeFlags(ModeSpec memory m) internal pure returns (uint8 f) {
        if (m.carryEnabled) f |= 1;
        if (m.ramEnabled) f |= 2;
        if (m.draftEnabled) f |= 4;
    }

    struct Sim {
        Trk trk;
        Car[] cars;
        RaceCfg cfg;
        bytes pbp; uint256 pbpLen;
        bytes rps; uint256 rpsLen;
        uint16 tick;
        // D17 measurement-only knobs, set exclusively by duelOnce — always
        // zero on the race path, so race behavior is byte-exact legacy.
        uint8 duelRandomMask;  // bit k: car index k plays uniform-random, no learning
        uint8 duelFreezeMask;  // bit k: car index k plays pure argmax (no explore), no learning
        uint8 duelNoLearnMask; // bit k: car index k plays its policy (explore kept), no learning
        uint8[8] duelForce;    // 0 = none; else forced action+1 for car index k, no learning
        // P2 crates: race-local intact-crate overlay, one byte per cell
        // (1 = intact crate here, 0 = none/smashed). Seeded by a single tile
        // scan in runRace and cleared per smash; the storage tile grid is NEVER
        // mutated. EMPTY (length 0) for crate-free tracks, which makes every
        // crate code path a no-op and keeps those replays byte-exact. Fresh per
        // runRace call (Sim is memory), so crates reset between races.
        bytes crateIntact;
        // TEAM crate credit only: smashPerTick[tick] = number of crate smashes
        // by ANY car that tick (== smashLen in simulateTick). Empty (length 0)
        // unless cfg.crateReward != 0 && cfg.crateRewardTeam, so the legacy and
        // individual-credit paths allocate nothing and stay byte-exact. Step
        // index i in applyQUpdates equals tick i for every still-racing car
        // (each unfinished car records exactly one history entry per tick), so
        // smashPerTick[i] is the team credit basis for each car's step i.
        uint16[] smashPerTick;
        // L2 step 2a: the per-race MODE configuration, derived from cfg by
        // buildMode at race init. The dm branches read this instead of the
        // implicit `cfg.dmHp > 0` flag. Appended last; no assembly indexes Sim by
        // raw offset (writeSnapshot/shrink operate on named-loaded locals), so
        // this is offset-safe.
        ModeSpec mode;
        // L2 step 2b PLOT overlay (research/coop-farming.md): the race-local plot
        // STATE store, one byte per cell (P_UNTENDED/P_TENDED/P_HARVESTED; P_RIPE
        // is DERIVED, never stored — see plotStateAt). EMPTY (length 0) for plot-
        // free tracks, which makes every plot code path a no-op and keeps those
        // replays byte-exact. Seeded by one tile scan in runRace, mutated on
        // CONTACT; the storage tile grid is NEVER mutated. Fresh per runRace call.
        bytes plotState;
        // The TIMER basis: the tick each tended plot was tended, so ripeness is a
        // lazy read (tick >= plotTendTick + mode.ripenTicks). Same length/lifetime
        // as plotState; only the P_TENDED entries are meaningful.
        uint16[] plotTendTick;
        // TEAM harvest credit only: harvestPerTick[tick] = number of harvests by
        // ANY car that tick. Empty unless harvestReward != 0 && TEAM payee — the
        // exact shape of smashPerTick. Step index i in applyQUpdates == tick i.
        uint16[] harvestPerTick;
        // CARRY v1 (research/verb-frontier.md): the race-local ITEM overlay, one
        // byte per cell (1 = an un-picked item still on this pickup tile, 0 =
        // none/picked). Seeded by the same O(cells) init scan the crate/plot
        // overlays use, but ONLY when carryEnabled (an item tile on a non-carry
        // race stays inert reserved road). Mutated to 0 on PICKUP; v1 items do NOT
        // respawn (finite-item delivery mode). EMPTY (length 0) for carry-free /
        // non-carry races, making every carry path a no-op = byte-exact. The
        // storage tile grid is NEVER mutated; fresh per runRace (Sim is memory).
        bytes itemPresent;
        // TEAM deliver credit only: deliverPerTick[tick] = deliveries by ANY car
        // that tick. Empty unless deliverReward != 0 && TEAM payee — the exact
        // shape of harvestPerTick. Step index i in applyQUpdates == tick i.
        uint16[] deliverPerTick;
    }

    /// L2 step 2b: the DERIVED plot state at a cell (lazy RIPE, no per-tick scan).
    /// A P_TENDED plot reads P_RIPE once mode.ripenTicks ticks have elapsed since
    /// it was tended; every other stored state reads straight through. Only valid
    /// where plotState is allocated (a plot track) — callers gate on
    /// plotState.length. This is the plot STATE MACHINE's TIMER transition, read
    /// on demand exactly where the crate overlay reads intact/smashed on demand.
    function plotStateAt(Sim memory s, uint256 cell) internal pure returns (uint8) {
        uint8 raw = uint8(s.plotState[cell]);
        if (raw == P_TENDED && uint256(s.tick) >= uint256(s.plotTendTick[cell]) + uint256(s.mode.ripenTicks)) {
            return P_RIPE;
        }
        return raw;
    }

    /// AFFORDANCE predicate for the plot sense: a plot is "actionable" (a valid
    /// CONTACT target this tick) iff it is untended or ripe — the two states a
    /// drive-on transitions. This merges the two into ONE affordance-shaped sense
    /// (like the fire cone senses "fireable in cone", not "crate in cone"), so a
    /// brain reads "there is farm work ahead", not the plot's identity/state code.
    function plotActionable(uint8 st) internal pure returns (bool) {
        return st == P_UNTENDED || st == P_RIPE;
    }

    /// CARRY v1 holding-bit sense (research/verb-frontier.md). The FIRST
    /// internal-state sense channel (all others are world-relative). stateHash /
    /// raceStateHash use only the 16 low bits (4 route nibbles); bit 16 is the first
    /// free high bit, so setting it distinguishes the "holding" tabular state from
    /// the empty-handed one WITHOUT touching any route nibble. Read/set only when
    /// carryEnabled, so every non-carry state hash is byte-exact. TABULAR only: the
    /// tabular Q-key is the raw uint32, so bit 16 cleanly forks the policy; the NN
    /// column decoder (activeFromHash) reads only the low nibbles, so a carried
    /// item is invisible to an NN brain in v1 (NN carry sense DEFERRED — it needs a
    /// dedicated Tier-C column + the widened flag decoder; reserve ext bit 29 / col
    /// 57 per the RAM "reserve before spend" precedent).
    uint32 internal constant CARRY_HOLD_BIT = uint32(1) << 16;

    /// D12: the in-race observation — stateHash plus, when cfg.opponentSense,
    /// live unfinished cars overriding their cell's flag with 5. Wall/OOB dirs
    /// (flag 0) can't be occupied and are skipped.
    function raceStateHash(Sim memory s, uint256 carIdx) internal pure returns (uint32 key) {
        Car memory car = s.cars[carIdx];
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
            for (uint256 i; i < 4; i++) {
                (int32 dx, int32 dy) = dirDelta(i);
                int32 tx = car.x + dx * int32(uint32(car.speed));
                int32 ty = car.y + dy * int32(uint32(car.speed));
                if (!inBounds(s.trk, tx, ty)) continue;
                uint256 cell = uint256(int256(ty)) * s.trk.w + uint256(int256(tx));
                uint8 cb = uint8(s.trk.tiles[cell]);
                bool target = holding
                    ? isDeposit(cb)
                    : (isPickupItem(cb) && s.itemPresent.length != 0 && uint8(s.itemPresent[cell]) != 0);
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
    function nnObserve(Sim memory s, uint256 carIdx) internal pure returns (uint32 ext) {
        Car memory car = s.cars[carIdx];
        bool tierA = s.cfg.nnExtInputs;
        bool tierC = s.cfg.nnExtInputs && s.cfg.opponentSense;
        bool world = s.trk.ext.length != 0;
        if (!tierA && !tierC && !world) return 0;
        unchecked {
            for (uint256 i; i < 4; i++) {
                (int32 dx, int32 dy) = dirDelta(i);
                int32 sx = car.x + dx * int32(uint32(car.speed));
                int32 sy = car.y + dy * int32(uint32(car.speed));
                if (!inBounds(s.trk, sx, sy)) continue;
                uint256 cell = uint256(int256(sy)) * s.trk.w + uint256(int256(sx));
                if (tierA) {
                    uint8 b = uint8(s.trk.tiles[cell]);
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

    // --------------------------------------------------------- action choice
    /// Linear scan in assembly (same semantics as the obvious loop). This is
    /// the hottest growing per-tick cost at the race-budget worst case: the
    /// cache reaches ~2x maxTicks entries and every car scans it every tick.
    /// Car memory-struct word offsets (see struct Car): cacheLen = word 13
    /// (0x1a0), cacheHash = word 14 (0x1c0).
    function cacheFind(Car memory car, uint32 hash) internal pure returns (uint256 idx) {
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

    /// NN cars key the cache on (hash, ext) so states sharing flags but
    /// differing in extended senses never alias.
    function cacheFindNN(Car memory car, uint32 hash, uint32 ext) internal pure returns (uint256) {
        for (uint256 i; i < car.cacheLen; i++) {
            if (car.cacheHash[i] == hash && car.cacheExt[i] == ext) return i;
        }
        return type(uint256).max;
    }

    /// contract.rs:1127-1286
    function chooseAction(Sim memory s, uint256 carIdx) internal view returns (uint8) {
        Car memory car = s.cars[carIdx];
        uint32 carIdU32;
        unchecked { carIdU32 = uint32(car.id % 0xFFFFFFFF); } // Rust: car_id % u32::MAX
        uint32 baseSeed;
        unchecked { baseSeed = s.cfg.seed * (carIdU32 + uint32(s.tick)); }
        uint32 hash = raceStateHash(s, carIdx);
        uint32 seed = mixSeed(baseSeed, hash);

        if (car.kind == 3) {
            // 9-action composite MLP (movement + strafe-fire + JUMP). Reference
            // path recomputes the forward pass each tick — the int8[4] in-race
            // cache is 4-wide and does not fit a 9-wide row; correctness over the
            // gas micro-opt, per the S2 build spec. No unseen branch (the net has
            // an opinion everywhere). Selection mirrors the kind-1/2 path with
            // 9-wide tie-break/explore, RESTRICTED to the per-decision legal set
            // (legalMask9): quantization span, greedy scan, and explore draw all
            // ignore illegal verbs. Only kind-3 cars can ever return 4..8.
            uint16 legal = legalMask9(s, carIdx);
            uint32 ext9 = nnObserve(s, carIdx);
            uint256[] memory active9 = QBrainLib.activeFrom(hash, ext9);
            int256[9] memory qu9;
            int256[16] memory hh9;
            QBrainLib.forwardMLP9(car.model, active9, qu9, hh9);
            int8[9] memory q9 = QBrainLib.toQRow9(qu9, legal);
            if (s.cfg.training) {
                // masked-explore focus: practice the columns being raised where
                // they are legal (see epsPick9; 0 when mask is 0 or none legal)
                uint16 focus = s.cfg.nnTrainMask & legal;
                if (s.cfg.epsPct == 0) return bestTie9(q9, seed, legal);
                if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) {
                    uint32 cur = uint32(s.cfg.epsPct)
                        - (uint32(s.cfg.epsPct - 1) * uint32(s.tick)) / uint32(s.cfg.maxTicks);
                    return epsPick9(q9, seed, cur, 3, legal, focus);
                }
                return epsPick9(q9, seed, s.cfg.epsPct, 2, legal, focus);
            }
            uint8 eps9 = carIdx < s.cfg.raceEps.length ? s.cfg.raceEps[carIdx] : 0;
            if (eps9 > 0) return epsPick9(q9, seed, eps9, 2, legal, 0);
            return bestTie9(q9, seed, legal);
        }

        if (car.kind == 4) {
            // 10-action composite MLP (kind 3 + DODGE at column 9). Identical
            // selection contract as kind 3, widened to 10 and restricted to the
            // per-decision legal set (legalMask10 — dodge is legal ONLY when an
            // enemy has this car in its cone this tick). Only kind-4 cars return 9.
            uint16 legal = legalMask10(s, carIdx);
            uint32 ext10 = nnObserve(s, carIdx);
            uint256[] memory active10 = QBrainLib.activeFrom(hash, ext10);
            int256[10] memory qu10;
            int256[16] memory hh10;
            QBrainLib.forwardMLP10(car.model, active10, qu10, hh10);
            int8[10] memory q10 = QBrainLib.toQRow10(qu10, legal);
            if (s.cfg.training) {
                uint16 focus = s.cfg.nnTrainMask & legal;
                if (s.cfg.epsPct == 0) return bestTie10(q10, seed, legal);
                if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) {
                    uint32 cur = uint32(s.cfg.epsPct)
                        - (uint32(s.cfg.epsPct - 1) * uint32(s.tick)) / uint32(s.cfg.maxTicks);
                    return epsPick10(q10, seed, cur, 3, legal, focus);
                }
                return epsPick10(q10, seed, s.cfg.epsPct, 2, legal, focus);
            }
            uint8 eps10 = carIdx < s.cfg.raceEps.length ? s.cfg.raceEps[carIdx] : 0;
            if (eps10 > 0) return epsPick10(q10, seed, eps10, 2, legal, 0);
            return bestTie10(q10, seed, legal);
        }

        int8[4] memory q;
        uint32 ext = car.kind != 0 ? nnObserve(s, carIdx) : 0;
        uint256 ci = car.kind != 0 ? cacheFindNN(car, hash, ext) : cacheFind(car, hash);
        if (ci != type(uint256).max) {
            q = car.cacheQ[ci];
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
                    QBrainLib.forwardMLP(car.model, active, qu, hh);
                }
                q = QBrainLib.toQRow(qu, car.kind);
                car.cacheExt[car.cacheLen] = ext;
            } else {
                uint256 w = qTable[car.id][hash]; // Lever 2: one SLOAD carries value + seen bit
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
            car.cacheQ[car.cacheLen] = q;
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
    function coneTarget(Sim memory s, int32 x, int32 y, uint8 heading)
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
    function coneTargetDm(Sim memory s, uint256 shooter)
        internal pure returns (bool found, uint256 targetIdx, uint32 range)
    {
        Car memory sc = s.cars[shooter];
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
                    Car memory oc = s.cars[j];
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
    function legalMask9(Sim memory s, uint256 carIdx) internal pure returns (uint16 mask) {
        Car memory car = s.cars[carIdx];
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

    /// kind-3 (9-action) twins of epsPick/bestTie, restricted to the LEGAL set:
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
    function epsPick9(int8[9] memory q, uint32 seed, uint32 threshold, uint32 tieOff, uint16 legal, uint16 focus)
        internal pure returns (uint8)
    {
        unchecked {
            if (pseudoRandom(seed, 100) < threshold) {
                uint16 pool9 = legal;
                uint32 drawSeed = seed + 1;
                if (focus != 0) {
                    pool9 = focus;
                    drawSeed = seed + 5;
                }
                uint256 n;
                for (uint256 i; i < 9; i++) if (pool9 & (uint16(1) << i) != 0) n++;
                uint256 r = pseudoRandom(drawSeed, uint32(n));
                for (uint256 i; i < 9; i++) {
                    if (pool9 & (uint16(1) << i) == 0) continue;
                    if (r == 0) return uint8(i);
                    r--;
                }
            }
            return bestTie9(q, seed + tieOff, legal);
        }
    }

    function bestTie9(int8[9] memory q, uint32 seed, uint16 legal) internal pure returns (uint8) {
        uint8[9] memory ties;
        uint256 count;
        int8 best;
        for (uint256 i; i < 9; i++) {
            if (legal & (uint16(1) << i) == 0) continue;
            if (count == 0 || q[i] > best) { best = q[i]; ties[0] = uint8(i); count = 1; }
            else if (q[i] == best) ties[count++] = uint8(i);
        }
        if (count == 1) return ties[0];
        return ties[pseudoRandom(seed, uint32(count))];
    }

    /// S-DM2 DODGE THREAT (research/deathmatch.md #45): is car `i` currently in
    /// some LIVE rival's auto-aim cone — i.e. would a rival's fire hit it THIS
    /// tick? Computed from live positions/headings (not intent): a rival j
    /// threatens i iff coneTargetDm(j)'s nearest target IS i (same cover-blocking
    /// scan the fire path uses, so sense and the hit can never disagree). Drives
    /// both the dodge-threat SENSE (nnObserve, col 56) and dodge LEGALITY
    /// (legalMask10) — bounding dodge to threatened states so it can't spam.
    function threatened(Sim memory s, uint256 i) internal pure returns (bool) {
        Car memory ci = s.cars[i];
        if (ci.finished || ci.dmOut) return false;
        for (uint256 j; j < s.cars.length; j++) {
            if (j == i) continue;
            Car memory oc = s.cars[j];
            if (oc.finished || oc.dmOut) continue;
            (bool found, uint256 tgt,) = coneTargetDm(s, j);
            if (found && tgt == i) return true;
        }
        return false;
    }

    /// kind-4 legal mask: kind-3's legality (movement 0-3 always; fire 4-7 iff a
    /// car/crate is in cone; JUMP 8 iff a hurdle is jumpable) PLUS DODGE (bit 9)
    /// legal ONLY when this car is threatened (an enemy has it in cone this tick).
    function legalMask10(Sim memory s, uint256 carIdx) internal pure returns (uint16 mask) {
        mask = legalMask9(s, carIdx);
        if (s.mode.entityFireRow && threatened(s, carIdx)) mask |= 0x0200; // bit 9 = DODGE
    }

    /// kind-4 (10-action) twins of epsPick9/bestTie9 — same legality-scoped greedy
    /// and legal/focus-set explore draw, widened to 10 columns.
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
    function calcNewPos(Trk memory t, int32 x, int32 y, uint8 action, uint8 moved)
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
    function applyTileEffects(Car memory car, Trk memory t, int32 nx, int32 ny, bool noFinish) internal pure {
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
    function _cellFreeForShove(Sim memory s, int32 bx, int32 by, int32[] memory nxA, int32[] memory nyA)
        internal pure returns (bool)
    {
        if (!inBounds(s.trk, bx, by)) return false;
        uint256 cell = uint256(int256(by)) * s.trk.w + uint256(int256(bx));
        uint8 b = uint8(s.trk.tiles[cell]);
        if (movementBlocking(b)) return false;
        if (isCrate(b) && s.crateIntact.length != 0 && uint8(s.crateIntact[cell]) != 0) return false;
        for (uint256 c; c < s.cars.length; c++) {
            Car memory cc = s.cars[c];
            if (cc.finished || cc.dmOut) continue;
            if (cc.x == bx && cc.y == by) return false;      // currently occupied
            if (nxA[c] == bx && nyA[c] == by) return false;  // someone else moving there
        }
        return true;
    }

    // ------------------------------------------------------------- collisions
    /// Pick a throw for `carId` in `state`, epsilon-greedy over its RPS brain.
    function rpsThrow(uint256 carId, uint8 state, uint32 seed) internal view returns (uint8) {
        // explore 20% of the time so a brain cannot get stuck always throwing rock
        if (pseudoRandom(seed, 100) < 20) return uint8(pseudoRandom(seed + 1, 3));
        return rpsBest(carId, state, seed);
    }

    /// argmax over the RPS row with seeded tie-break (same seed offsets as
    /// the pre-D17 inline, so legacy throws are byte-identical)
    function rpsBest(uint256 carId, uint8 state, uint32 seed) internal view returns (uint8) {
        int8[3] memory q = rpsQ[carId][state];
        uint8 best;
        for (uint8 i = 1; i < 3; i++) if (q[i] > q[best]) best = i;
        // tie -> seeded pick among the joint-best, else it degenerates to rock
        uint8 n; uint8[3] memory ties;
        for (uint8 i; i < 3; i++) if (q[i] == q[best]) ties[n++] = i;
        return n == 1 ? best : ties[pseudoRandom(seed + 2, n)];
    }

    /// D17 harness-aware throw for car index `idx`. On the race path every
    /// knob is zero and this is exactly rpsThrow.
    function _rpsPick(Sim memory s, uint256 idx, uint256 carId, uint8 state, uint32 seed)
        internal view returns (uint8)
    {
        if (s.duelForce[idx] != 0) return s.duelForce[idx] - 1;
        if ((s.duelRandomMask >> idx) & 1 == 1) return uint8(pseudoRandom(seed + 1, 3));
        if ((s.duelFreezeMask >> idx) & 1 == 1) return rpsBest(carId, state, seed);
        return rpsThrow(carId, state, seed);
    }

    /// D17: a side under any harness knob plays but does not learn
    function _learns(Sim memory s, uint256 idx) internal pure returns (bool) {
        return s.duelForce[idx] == 0
            && ((s.duelRandomMask | s.duelFreezeMask | s.duelNoLearnMask) >> idx) & 1 == 0;
    }

    function rpsLearn(uint256 carId, uint8 state, uint8 action, int256 reward) internal {
        int8[3] memory q = rpsQ[carId][state];
        int256 old = q[action];
        int256 v = old + (RPS_ALPHA_PPM * (reward * 100 - old)) / 1e6;
        if (v > MAX_Q) v = MAX_Q;
        if (v < MIN_Q) v = MIN_Q;
        q[action] = int8(v);
        rpsQ[carId][state] = q;
    }

    /// One RPS round: both throw, both learn, both remember the other's throw.
    /// Returns 1 if A took the round, 2 if B did, 0 on a draw.
    function rpsRound(Sim memory s, uint256 i, uint256 j, uint32 seed) internal returns (uint8 outcome) {
        Car memory A = s.cars[i];
        Car memory B = s.cars[j];
        uint8 ta = _rpsPick(s, i, A.id, A.rpsLastOpp, seed);
        uint8 tb = _rpsPick(s, j, B.id, B.rpsLastOpp, mixSeed(seed, 0x9e37));

        int256 ra; int256 rb;
        if (ta == tb) { ra = 0; rb = 0; rpsDraws[A.id]++; rpsDraws[B.id]++; }
        else if ((ta + 3 - tb) % 3 == 1) { ra = 1; rb = -1; outcome = 1; rpsWins[A.id]++; rpsLosses[B.id]++; }
        else { ra = -1; rb = 1; outcome = 2; rpsWins[B.id]++; rpsLosses[A.id]++; }

        if (_learns(s, i)) rpsLearn(A.id, A.rpsLastOpp, ta, ra);
        if (_learns(s, j)) rpsLearn(B.id, B.rpsLastOpp, tb, rb);
        // each remembers what the other just threw
        s.cars[i].rpsLastOpp = tb;
        s.cars[j].rpsLastOpp = ta;
    }

    // --------------------------------------------------- D17: Lane Blotto
    /// points action `a` puts on lane `l` (0..2)
    function blotLane(uint8 a, uint8 l) internal pure returns (uint8) {
        return uint8((BLOT_SPLITS >> (uint256(a) * 12 + uint256(l) * 4)) & 0xF);
    }

    /// argmax over the Blotto row with seeded tie-break
    function blotBest(uint256 carId, uint8 state, uint32 seed) internal view returns (uint8) {
        int8[8] memory q = blotQ[carId][state];
        uint8 best;
        for (uint8 i = 1; i < 8; i++) if (q[i] > q[best]) best = i;
        uint8 n; uint8[8] memory ties;
        for (uint8 i; i < 8; i++) if (q[i] == q[best]) ties[n++] = i;
        return n == 1 ? best : ties[pseudoRandom(seed + 2, n)];
    }

    /// epsilon-greedy split pick: 15% explore (sim-tuned; 20% overpays the
    /// explore tax with 8 actions), else argmax
    function blotThrow(uint256 carId, uint8 state, uint32 seed) internal view returns (uint8) {
        if (pseudoRandom(seed, 100) < 15) return uint8(pseudoRandom(seed + 1, 8));
        return blotBest(carId, state, seed);
    }

    function _blotPick(Sim memory s, uint256 idx, uint256 carId, uint8 state, uint32 seed)
        internal view returns (uint8)
    {
        if (s.duelForce[idx] != 0) return s.duelForce[idx] - 1;
        if ((s.duelRandomMask >> idx) & 1 == 1) return uint8(pseudoRandom(seed + 1, 8));
        if ((s.duelFreezeMask >> idx) & 1 == 1) return blotBest(carId, state, seed);
        return blotThrow(carId, state, seed);
    }

    /// same TD rule as rpsLearn, on the 8-wide Blotto row
    function blotLearn(uint256 carId, uint8 state, uint8 action, int256 reward) internal {
        int8[8] memory q = blotQ[carId][state];
        int256 old = q[action];
        int256 v = old + (RPS_ALPHA_PPM * (reward * 100 - old)) / 1e6;
        if (v > MAX_Q) v = MAX_Q;
        if (v < MIN_Q) v = MIN_Q;
        q[action] = int8(v);
        blotQ[carId][state] = q;
    }

    /// One Blotto round: both split, strictly-more points takes a lane, more
    /// lanes taken wins. 1 = A took the round, 2 = B, 0 = drawn round.
    /// Counters and rpsLastOpp mirror rpsRound (the duel record is shared).
    function blotRound(Sim memory s, uint256 i, uint256 j, uint32 seed) internal returns (uint8 outcome) {
        Car memory A = s.cars[i];
        Car memory B = s.cars[j];
        uint8 ta = _blotPick(s, i, A.id, A.rpsLastOpp, seed);
        uint8 tb = _blotPick(s, j, B.id, B.rpsLastOpp, mixSeed(seed, 0x9e37));

        uint8 wa; uint8 wb;
        for (uint8 l; l < 3; l++) {
            uint8 la = blotLane(ta, l);
            uint8 lb = blotLane(tb, l);
            if (la > lb) wa++;
            else if (lb > la) wb++;
        }
        int256 ra;
        if (wa > wb) { ra = 1; outcome = 1; rpsWins[A.id]++; rpsLosses[B.id]++; }
        else if (wb > wa) { ra = -1; outcome = 2; rpsWins[B.id]++; rpsLosses[A.id]++; }
        else { rpsDraws[A.id]++; rpsDraws[B.id]++; }

        if (_learns(s, i)) blotLearn(A.id, A.rpsLastOpp, ta, ra);
        if (_learns(s, j)) blotLearn(B.id, B.rpsLastOpp, tb, -ra);
        s.cars[i].rpsLastOpp = tb;
        s.cars[j].rpsLastOpp = ta;
    }

    /// Lane Blotto duel: first to 3 decisive rounds, drawn rounds re-throw,
    /// 15-round cap then seeded coin. Owner raised the cap from 12 on
    /// 2026-08-30: at 12, ~30% of converged-vs-converged duels hit the cap
    /// coin (far less for mixed-experience pairs); 15 halves that per sim at
    /// ~3 extra rounds' worst-case gas. Beyond 15 is diminishing returns —
    /// surviving duels are genuinely dead even, which is what the coin is for.
    function blotDuel(Sim memory s, uint256 i, uint256 j, uint32 seed) internal returns (bool aWins) {
        uint8 wa; uint8 wb;
        for (uint8 rnd; rnd < 15 && wa < 3 && wb < 3; rnd++) {
            uint8 o = blotRound(s, i, j, mixSeed(seed, uint32(rnd) * 0x51ed + 1));
            if (o == 1) wa++;
            else if (o == 2) wb++;
        }
        return wa == wb ? pseudoRandom(seed, 2) == 0 : wa > wb;
    }

    /// A duel both cars can actually get better at. Returns true if A wins.
    /// Legacy: one round, a drawn throw settles the duel by seeded coin.
    /// D16 (cfg.bo3Duels): first to 2 decisive rounds, draws re-throw.
    /// D17 (cfg.duelGame=1): Lane Blotto, first to 3 decisive rounds.
    function rpsDuel(Sim memory s, uint256 i, uint256 j, uint32 seed) internal returns (bool aWins) {
        if (s.cfg.duelGame == 1) return blotDuel(s, i, j, seed);
        if (!s.cfg.bo3Duels) {
            uint8 o = rpsRound(s, i, j, seed);
            return o == 0 ? pseudoRandom(seed, 2) == 0 : o == 1;
        }
        uint8 wa; uint8 wb;
        for (uint8 rnd; rnd < 7 && wa < 2 && wb < 2; rnd++) {
            uint8 o = rpsRound(s, i, j, mixSeed(seed, uint32(rnd) * 0x51ed + 1));
            if (o == 1) wa++;
            else if (o == 2) wb++;
        }
        return wa == wb ? pseudoRandom(seed, 2) == 0 : wa > wb;
    }

    /// Read a car's RPS brain for the UI: 4 states x 3 throws, plus its record.
    function getRpsBrain(uint256 carId)
        external view
        returns (int8[3][4] memory table, uint32 wins, uint32 losses, uint32 draws)
    {
        for (uint8 st; st < 4; st++) table[st] = rpsQ[carId][st];
        return (table, rpsWins[carId], rpsLosses[carId], rpsDraws[carId]);
    }

    /// D17: read a car's Lane Blotto brain: 9 states x 8 splits, plus the
    /// shared duel record.
    function getBlotBrain(uint256 carId)
        external view
        returns (int8[8][9] memory table, uint32 wins, uint32 losses, uint32 draws)
    {
        for (uint8 st; st < 9; st++) table[st] = blotQ[carId][st];
        return (table, rpsWins[carId], rpsLosses[carId], rpsDraws[carId]);
    }

    /// D17 measurement harness: drive ONE duel outside any race so skill
    /// bars are measurable under controlled pairings (test/DuelGame.t.sol).
    /// Never called on the race path; callers-gated like runRace.
    /// mask bit 0 = side A, bit 1 = side B (random = uniform play; freeze =
    /// pure argmax; noLearn = normal epsilon-greedy play, learning off);
    /// forceA/forceB: 0 = none, else action+1 is always played. Knobbed
    /// sides do not learn.
    function duelOnce(
        uint256 idA, uint256 idB, uint32 seed, uint8 duelGame, bool bo3,
        uint8 randomMask, uint8 freezeMask, uint8 noLearnMask, uint8 forceA, uint8 forceB
    ) external returns (bool aWins) {
        if (!callers[msg.sender]) revert NotAuthorized();
        Sim memory s;
        s.cfg.duelGame = duelGame;
        s.cfg.bo3Duels = bo3;
        s.duelRandomMask = randomMask;
        s.duelFreezeMask = freezeMask;
        s.duelNoLearnMask = noLearnMask;
        s.duelForce[0] = forceA;
        s.duelForce[1] = forceB;
        s.cars = new Car[](2);
        s.cars[0].id = idA;
        s.cars[1].id = idB;
        uint8 init = duelGame == 1 ? 8 : 3; // "no duel history yet"
        s.cars[0].rpsLastOpp = init;
        s.cars[1].rpsLastOpp = init;
        return rpsDuel(s, 0, 1, seed);
    }

    // ------------------------------------------------------------------ tick
    /// contract.rs:954-1122 with the D1 index fix
    function simulateTick(Sim memory s) internal {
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
            Car memory car = s.cars[i];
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
            obsA[i] = raceStateHash(s, i);
            if (car.kind != 0) extA[i] = nnObserve(s, i);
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
            uint8 act = chooseAction(s, i);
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
        if (s.mode.entityFireRow && n > 0) {
            uint256 off;
            unchecked { off = uint256(mixSeed(s.cfg.seed, uint32(s.tick))) % n; }
            for (uint256 kk; kk < n; kk++) {
                uint256 si = (kk + off) % n;
                if (!firedDm[si]) continue;
                Car memory sh = s.cars[si];
                if (sh.dmOut || sh.finished) continue; // shooter killed earlier this tick
                uint256 ti = fireTarget[si];
                Car memory tg = s.cars[ti];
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
                Car memory mover = s.cars[a];
                if (mover.finished || mover.dmOut) continue;
                if (actions[a] > 7) continue;                          // jump/dodge cannot ram
                if (nxA[a] == mover.x && nyA[a] == mover.y) continue;  // didn't move -> no ram
                for (uint256 b; b < n; b++) {
                    if (b == a || rammedTgt[b]) continue;
                    Car memory tgt = s.cars[b];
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
                Car memory mover = s.cars[a];
                if (mover.finished || mover.dmOut) continue;
                if (actions[a] > 7) continue;                          // jump/dodge cannot draft
                if (nxA[a] == mover.x && nyA[a] == mover.y) continue;  // didn't move -> no draft
                (int32 hdx, int32 hdy) = dirDelta(mover.heading);
                // the slipstream pocket: the flag-5 cell, `speed` ahead on heading
                int32 px = mover.x + hdx * int32(uint32(mover.speed));
                int32 py = mover.y + hdy * int32(uint32(mover.speed));
                bool tucked;
                for (uint256 b; b < n; b++) {
                    if (b == a) continue;
                    Car memory rv = s.cars[b];
                    if (rv.finished || rv.dmOut) continue;
                    if (rv.x == px && rv.y == py) { tucked = true; break; } // rival in the pocket
                }
                if (!tucked) continue;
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
                        firstWins = rpsDuel(s, i, j, duelSeed);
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
            Car memory car = s.cars[i];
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
                if (!car.carrying && isPickupItem(cb)
                        && s.itemPresent.length != 0 && uint8(s.itemPresent[ccell]) != 0) {
                    car.carrying = true;             // PICKUP: empty hands -> holding
                    s.itemPresent[ccell] = 0;        // item consumed (v1 = no respawn)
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
    function rankCars(Sim memory s) internal pure returns (uint8[] memory order) {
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
            uint256 f;
            for (uint256 i; i < n; i++) {
                uint256 p = f;
                while (p > 0) {
                    uint256 q = order[p - 1];
                    bool goesAfter = tally[q] < tally[i]
                        || (tally[q] == tally[i] && tie[q] > tie[i]);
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

    // ------------------------------------------------------------- Q-update
    /// contract.rs:2095-2165. P1: uses the car's FINAL hitWall for every step.
    /// `hitWall` param: kind-0/1/2 call sites pass car.hitWall — the P1 parity
    /// quirk (the FINAL tick's flag stamped on every step), byte-exact legacy.
    /// Kind-3 passes the TRUE per-step flag (histAct bit 7): on jump-required
    /// tracks a DNF race almost always ends on a bounce (the frozen argmax at a
    /// hurdle state is a wall bump), so P1 stamped -8 onto every step —
    /// including the jump steps that are the ONLY ones training under mask
    /// 0x100 — understating the jump target race after race (JumpSim autopsy,
    /// 2026-09-05).
    function actionReward(
        Sim memory s, Car memory car, uint256 rank,
        uint16 lastTileIdx, uint16 tileIdx, bool hitWall, uint256 actionIndex, uint256 totalActions
    ) internal pure returns (int256 reward) {
        if (car.finished && actionIndex + 1 == totalActions) {
            if (rank == 0) reward += 100;
            else if (rank == 1) reward += 50;
            else if (rank == 2) reward += 25;
            reward += int256((100 * uint256(s.trk.fastest)) / totalActions);
        }
        if (hitWall) reward += -8;              // P1 (kinds 0/1/2); per-step (kind 3)
        uint8 tb = uint8(s.trk.tiles[tileIdx]);
        if (TileTable.isSticky(tb)) reward += -5;
        int256 delta = int256(uint256(uint8(s.trk.progress[tileIdx]))) - int256(uint256(uint8(s.trk.progress[lastTileIdx])));
        if (delta == 0) reward += -1;
        else if (delta < 0) {
            // D7: charge the progress of the tile we LEFT. The Rust charges the
            // ARRIVAL tile, which makes a forward+back oscillation net +1 — a
            // positive-reward cycle that brains provably lock onto (training
            // more made them worse). Measured: this restores monotonic
            // "train more -> race better", which the whole game loop rests on.
            int256 p = int256(uint256(uint8(s.trk.progress[lastTileIdx])));
            if (p < 1) p = 1;
            reward += -1 * p;
        } else {
            reward += int256(uint256(uint8(s.trk.progress[tileIdx]))); // distance * progress
        }
    }

    /// EVENT-REWARD lookup (L2 step 2a): the reward an EVENT CLASS contributes to
    /// step i, keyed off the per-race mode's event table (Sim.mode). This is the
    /// generalization of the shipped crateReward/hitReward seam — ONE lookup for
    /// both classes (research/l2-rules-as-data.md "EVENT-REWARD TABLE"):
    ///   - EV_SMASH (<- crateReward): a fire/contact crate removal. PAYEE_TEAM
    ///     pays every car the amount for EACH of the tick's smashes
    ///     (Sim.smashPerTick[i]); PAYEE_ACTOR pays only the smashing car
    ///     (Car.histCrate[i]). Mode-agnostic (coop-farming arms it in
    ///     FINISH_ORDER too).
    ///   - EV_HIT (<- hitReward): a deathmatch fire hit on a rival car, ACTOR-paid
    ///     (Car.histHit[i]).
    /// amount == 0 is the DISARMED early-out that keeps every legacy replay
    /// byte-exact (no fold, and the paired history array is never allocated). Step
    /// i == tick i for every still-racing car, so smashPerTick[i] aligns.
    /// Byte-exact with the old smashCredit(EV_SMASH) / hitCredit(EV_HIT).
    function eventReward(Sim memory s, Car memory car, uint256 i, uint8 ev) internal pure returns (int256) {
        int256 amt; uint8 payee; uint8[] memory hist; uint16[] memory team;
        if (ev == EV_SMASH) {
            amt = int256(s.mode.smashReward); payee = s.mode.smashPayee; hist = car.histCrate; team = s.smashPerTick;
        } else if (ev == EV_HIT) {
            amt = int256(s.mode.hitReward); payee = s.mode.hitPayee; hist = car.histHit; // team stays empty (ACTOR-only)
        } else if (ev == EV_HARVEST) { // L2 step 2b: plot harvest credit, TEAM per finding #41
            amt = int256(s.mode.harvestReward); payee = s.mode.harvestPayee; hist = car.histHarvest; team = s.harvestPerTick;
        } else { // EV_DELIVER (CARRY v1): drop-on-deposit credit, INDIVIDUAL per finding #47
            amt = int256(s.mode.deliverReward); payee = s.mode.deliverPayee; hist = car.histDeliver; team = s.deliverPerTick;
        }
        if (amt == 0) return 0;
        if (payee == PAYEE_TEAM) {
            return i < team.length ? amt * int256(uint256(team[i])) : int256(0);
        }
        return (i < hist.length && hist[i] != 0) ? amt : int256(0);
    }

    /// S-DM2 DEFENSIVE credit (research/deathmatch.md #45): the dodge-tradeoff
    /// reward folded into step i, from the mode's hitPenalty. histDef[i] == 1
    /// (took a hit) charges -hitPenalty; == 2 (dodged an incoming hit) pays
    /// +hitPenalty. This is the signal that makes DODGE learnable — avoiding
    /// damage is worth exactly the damage avoided, so dodge is net-positive only
    /// when a hit was truly incoming, and the following stun (which records as a
    /// dodge step and can itself take -hitPenalty) back-presses over-dodging.
    /// Empty/0 off every path but an armed ELIMINATION race — byte-exact legacy.
    function defCredit(Car memory car, ModeSpec memory mode, uint256 i) internal pure returns (int256) {
        if (mode.hitPenalty == 0 || i >= car.histDef.length) return 0;
        uint8 d = car.histDef[i];
        if (d == 1) return -int256(mode.hitPenalty);
        if (d == 2) return int256(mode.hitPenalty);
        return 0;
    }

    /// contract.rs:1988-2092 — reverse pass, storage-first old value,
    /// storage-then-cache bootstrap, F1 fixed-point + half-away rounding
    function applyQUpdates(Sim memory s, uint8[] memory order) internal {
        uint256 n = s.cars.length;
        for (uint256 c; c < n; c++) {
            Car memory car = s.cars[c];
            uint256 rank;
            for (uint256 r; r < n; r++) if (order[r] == uint8(c)) { rank = r; break; }
            uint256 len = car.histLen;
            if (car.kind != 0) {
                // NN brain: same reverse walk, same rewards, TD steps applied
                // to the in-memory model, then one flat flush (vs one SSTORE
                // per newly-seen state on the tabular path).
                int256[4] memory qs;
                int256[9] memory qs9;
                int256[10] memory qs10;
                int256[16] memory hs;
                uint256[] memory noNext;
                for (uint256 ii = len; ii > 0; ii--) {
                    uint256 i = ii - 1;
                    bool terminal = i + 1 >= len;
                    int256 reward;
                    if (car.kind >= 3) {
                        // ALIGNED CREDIT (JumpSim root-cause fix, 2026-09-05):
                        // kinds 0/1/2 pay step i for step i-1's move (the ported
                        // Rust pairing — histTile is the PRE-move tile, so the
                        // (histTile[i-1] -> histTile[i]) delta is the PREVIOUS
                        // action's move). With every column training, the
                        // reverse-pass bootstrap washes that shift out; under a
                        // COLUMN MASK it becomes a credit hole for a relocating
                        // exclusive verb: JUMP's own +progress lands on the NEXT
                        // (masked-out) step and is discarded, while the jump
                        // step itself is paid for the preceding walk/bounce.
                        // Kind-3 therefore pays each action for its OWN
                        // transition (histTile[i] -> histTile[i+1], final
                        // position for the last step) with its TRUE per-step
                        // hitWall (histAct bit 7) instead of P1's final-flag
                        // stamp. Kind-3 is PORT-ONLY surface; kinds 0/1/2 stay
                        // byte-exact.
                        uint16 toTile = terminal
                            ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                            : car.histTile[i + 1];
                        reward = actionReward(
                            s, car, rank, car.histTile[i], toTile,
                            car.histAct[i] & 0x80 != 0, i, len
                        );
                    } else {
                        uint16 lastTileIdx = i == 0
                            ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                            : car.histTile[i - 1];
                        reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], car.hitWall, i, len);
                    }
                    reward += eventReward(s, car, i, EV_SMASH);   // race-scoped crate credit
                    reward += eventReward(s, car, i, EV_HIT);     // deathmatch hit credit
                    reward += eventReward(s, car, i, EV_HARVEST); // L2 step 2b plot harvest credit
                    reward += eventReward(s, car, i, EV_DELIVER); // CARRY v1 deposit credit
                    reward += defCredit(car, s.mode, i);          // S-DM2 dodge/took-hit credit
                    uint256[] memory active = QBrainLib.activeFrom(car.histHash[i], car.histExt[i]);
                    uint256[] memory nextActive =
                        terminal ? noNext : QBrainLib.activeFrom(car.histHash[i + 1], car.histExt[i + 1]);
                    if (car.kind == 1) {
                        QBrainLib.trainStepLinear(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm);
                    } else if (car.kind == 2) {
                        QBrainLib.trainStepMLP(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm, qs, hs, s.cfg.nnTrainMask);
                    } else if (car.kind == 3) {
                        QBrainLib.trainStepMLP9(car.model, active, car.histAct[i] & 0x0F, reward, terminal, nextActive, s.cfg.alphaPpm, qs9, hs, s.cfg.nnTrainMask);
                    } else {
                        QBrainLib.trainStepMLP10(car.model, active, car.histAct[i] & 0x0F, reward, terminal, nextActive, s.cfg.alphaPpm, qs10, hs, s.cfg.nnTrainMask);
                    }
                }
                QBrainLib.flush(nnW[car.id], car.model, car.kind);
                continue;
            }
            for (uint256 ii = len; ii > 0; ii--) {
                uint256 i = ii - 1;
                uint32 hash = car.histHash[i];
                uint8 action = car.histAct[i];
                uint16 lastTileIdx = i == 0
                    ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x))) // mirrors contract.rs:2010-2013 (final tile)
                    : car.histTile[i - 1];
                int256 reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], car.hitWall, i, len);
                reward += eventReward(s, car, i, EV_SMASH);   // race-scoped crate credit
                reward += eventReward(s, car, i, EV_HIT);     // deathmatch hit credit
                reward += eventReward(s, car, i, EV_HARVEST); // L2 step 2b plot harvest credit
                reward += eventReward(s, car, i, EV_DELIVER); // CARRY v1 deposit credit

                uint256 wcur = qTable[car.id][hash]; // Lever 2: single SLOAD (value + seen)
                int8[4] memory q = (wcur & Q_SEEN_BIT != 0) ? _unpackQ(wcur) : emptyQ(); // storage-first (contract.rs:2022)
                int256 oldValue = q[action];
                int256 nextMax = 0;
                if (i + 1 < len) {
                    uint32 nh = car.histHash[i + 1];
                    int8[4] memory nq;
                    uint256 wn = qTable[car.id][nh];
                    if (wn & Q_SEEN_BIT != 0) nq = _unpackQ(wn);
                    else {
                        uint256 ci = cacheFind(car, nh);
                        if (ci != type(uint256).max) nq = car.cacheQ[ci];
                    }
                    nextMax = nq[0];
                    for (uint256 k = 1; k < 4; k++) if (nq[k] > nextMax) nextMax = nq[k];
                }
                // Q(s,a) <- Q + alpha * (r + gamma*maxQ' - Q), rounded half-away
                int256 new1e6 = oldValue * 1e6
                    + (int256(uint256(s.cfg.alphaPpm)) * (reward * 1e6 + GAMMA_PPM * nextMax - oldValue * 1e6)) / 1e6;
                int256 rounded = (new1e6 + (new1e6 >= 0 ? int256(500_000) : int256(-500_000))) / 1e6;
                if (rounded > MAX_Q) rounded = MAX_Q;
                if (rounded < MIN_Q) rounded = MIN_Q;
                q[action] = int8(rounded);

                if (wcur & Q_SEEN_BIT == 0) qStates[car.id].push(hash); // first sight of this state
                qTable[car.id][hash] = _packQ(q);
                // keep the cache consistent for subsequent bootstrap reads
                uint256 ci2 = cacheFind(car, hash);
                if (ci2 != type(uint256).max) car.cacheQ[ci2] = q;
                else { car.cacheHash[car.cacheLen] = hash; car.cacheQ[car.cacheLen] = q; car.cacheLen++; }
            }
        }
    }
    function emptyQ() internal pure returns (int8[4] memory q) {}

    // ------------------------------------------------------------- full race
    /// carIds[0] is the subject whose LastRace is stored under `player`.
    function runRace(address player, uint256[] calldata carIds, uint256 trackId, RaceCfg calldata cfgIn)
        external returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps)
    {
        if (!callers[msg.sender]) revert NotAuthorized();
        Sim memory s;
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
            if (hasItem) {
                bytes memory iv = new bytes(tn);
                for (uint256 i; i < tn; i++) { if (isPickupItem(uint8(tiles[i]))) iv[i] = 0x01; }
                s.itemPresent = iv;
            }
        }

        uint256 n = carIds.length;
        require(n >= 1 && n <= 8, "cars");
        s.cars = new Car[](n);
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
            Car memory car = s.cars[i];
            car.id = carIds[i];
            uint256 si = (perm[i] + startOff) % numStarts;
            car.x = int32(uint32(uint8(s.trk.starts[si * 2])));
            car.y = int32(uint32(uint8(s.trk.starts[si * 2 + 1])));
            car.speed = tileSpeed(tileByte(s.trk, car.x, car.y));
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
            car.cacheQ = new int8[4][](s.cfg.maxTicks * 2);
            car.rpsLastOpp = s.cfg.duelGame == 1 ? 8 : 3;   // no duel history yet (D17: Blotto start state is 8)
            car.heading = 1; // P3: face DOWN at the line (ladders descend); only
                             // movement actions change it. Inert for kind 0/1/2.
            // DEATHMATCH: seed HP (CAR/ENTITY PARAMS) and (when the EV_HIT reward
            // is armed for training) the per-step hit-credit history. Both gated on
            // carHp>0 so legacy (FINISH_ORDER) races allocate nothing and stay
            // byte-exact.
            if (s.mode.carHp > 0) {
                car.hp = s.mode.carHp;
                if (s.mode.hitReward != 0) car.histHit = new uint8[](s.cfg.maxTicks);
                // S-DM2 defensive-credit history (dodge learnability); only when armed.
                if (s.mode.hitPenalty != 0) car.histDef = new uint8[](s.cfg.maxTicks);
            }
            car.kind = brainKind[car.id];
            if (car.kind != 0) {
                car.model = QBrainLib.load(nnW[car.id], car.kind);
                car.histExt = new uint32[](s.cfg.maxTicks);
                car.cacheExt = new uint32[](s.cfg.maxTicks * 2);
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
        writeSnapshot(s);

        // WIN-CONDITION termination: the race ends when every car is done. Under
        // FINISH_ORDER "done" == finished; under ELIMINATION a car is also done
        // once eliminated (dmOut). Byte-exact with the old `!finished && !dmOut`
        // because dmOut can only ever be set under ELIMINATION (the fire pass is
        // entityFireRow-gated), so the `elim &&` term never changes the result.
        bool elim = s.mode.winCondition == WIN_ELIMINATION;
        // L2 step 2b: EVENT_COUNT (harvest) runs the FULL maxTicks — the winner is
        // the event tally at the limit, so an early all-finished break would cut
        // farming short. Every FINISH_ORDER / ELIMINATION path is untouched.
        bool eventCount = s.mode.winCondition == WIN_EVENT_COUNT;
        while (s.tick < s.cfg.maxTicks) {
            bool allDone = true;
            for (uint256 i; i < n; i++) if (!s.cars[i].finished && !(elim && s.cars[i].dmOut)) { allDone = false; break; }
            if (allDone && !eventCount) break;
            simulateTick(s);
            s.tick++;
            writeSnapshot(s);
        }

        uint8[] memory order = rankCars(s);
        if (s.cfg.training) applyQUpdates(s, order);

        // shrink dynamic byte buffers to their filled length
        bytes memory pbp = s.pbp; uint256 pl = s.pbpLen;
        bytes memory rps = s.rps; uint256 rl = s.rpsLen;
        assembly ("memory-safe") { mstore(pbp, pl) mstore(rps, rl) }

        for (uint256 r; r < n; r++) if (order[r] == 0) { subjectRank = uint8(r); break; }
        subjectFinished = s.cars[0].finished;
        subjectSteps = s.cars[0].steps;

        LastRace storage lr = lastRace[player];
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

    /// Byte-exact assembly of the obvious loop (3 bounds-checked bytes1
    /// stores per car per tick, twice per tick incl. the post-move snapshot).
    /// Car memory-struct word offsets: x=0x20 y=0x40 stuck=0x60
    /// finished=0x80 hitWall=0xa0 lastAction=0xe0 crateSmash=0x2a0.
    /// Flags byte: bit0 finished, bit1 stuck, bit2 hitWall, bit3 crateSmash
    /// (P2 — always 0 for crate-free tracks, so those replays are byte-exact),
    /// bits4-7 lastAction.
    function writeSnapshot(Sim memory s) internal pure {
        bytes memory pbp = s.pbp;
        uint256 p = s.pbpLen;
        Car[] memory cars = s.cars;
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

    // ---------------------------------------------------------------- views
    /// Lever 1: `pbp`/`rps` are no longer returned here (they are event-only).
    /// `replayHash` is the on-chain commitment; retrieve the replay bytes from
    /// the RaceReplay event (filter by `player`) and verify against this hash.
    function getLastRace(address player)
        external view
        returns (uint8 tierTag, bool training, uint16 ticks, uint8 numCars, uint8 subjectRank,
                 bytes32 replayHash, bytes memory rankIdx, uint16[] memory steps, bytes memory finishedFlags)
    {
        LastRace storage lr = lastRace[player];
        return (lr.tierTag, lr.training, lr.ticks, lr.numCars, lr.subjectRank, lr.replayHash, lr.rankIdx, lr.steps, lr.finishedFlags);
    }

    /// DEATHMATCH readout for the stored race (research/deathmatch.md). Per car:
    /// `hits` = fire hits dealt, `alive` = 1 byte (1 alive / 0 eliminated),
    /// `outTick` = 1-based elimination tick (0 = alive). All empty unless the
    /// stored race ran with cfg.dmHp > 0.
    function getLastRaceDm(address player)
        external view
        returns (uint16[] memory hits, bytes memory alive, uint16[] memory outTick)
    {
        LastRace storage lr = lastRace[player];
        return (lr.dmHits, lr.dmAlive, lr.dmOutTick);
    }

    /// L2 step 2b HARVEST readout: per-car harvest tally for the stored race.
    /// Empty unless the stored race ran EVENT_COUNT (cfg.winCond == WIN_EVENT_COUNT).
    function getLastRaceHarvest(address player) external view returns (uint16[] memory harvests) {
        return lastRace[player].harvests;
    }

    /// RAM v1 readout (research/verb-frontier.md): per-car shove tally for the
    /// stored race. Empty unless the stored race ran with cfg.ramEnabled.
    function getLastRaceRams(address player) external view returns (uint16[] memory rams) {
        return lastRace[player].rams;
    }

    /// CARRY v1 readout (research/verb-frontier.md): per-car pickups and delivers
    /// for the stored race. Empty unless the stored race ran with cfg.carryEnabled.
    function getLastRaceCarry(address player)
        external view
        returns (uint16[] memory pickups, uint16[] memory delivers)
    {
        LastRace storage lr = lastRace[player];
        return (lr.pickups, lr.delivers);
    }

    /// DRAFT v1 readout (research/verb-frontier.md): per-car slipstream tally
    /// (successful +1-cell advances taken while tucked behind a rival) for the
    /// stored race. Empty unless the stored race ran with cfg.draftEnabled.
    function getLastRaceDrafts(address player) external view returns (uint16[] memory drafts) {
        return lastRace[player].drafts;
    }

    /// Port of the Rust `ResetQ { car_id }` handler (contract.rs:282-296):
    /// wipe a car's learned Q-table. Bounded by MAX_POSSIBLE_STATES (625).
    function resetBrain(uint256 carId) external {
        if (!callers[msg.sender]) revert NotAuthorized();
        if (brainKind[carId] != 0) {
            // NN brain: reset = deterministic re-init from the stored seed
            QBrainLib.initModel(nnW[carId], brainKind[carId], nnSeed[carId]);
            return;
        }
        uint32[] storage st = qStates[carId];
        for (uint256 i; i < st.length; i++) {
            delete qTable[carId][st[i]]; // clears value + seen bit (Lever 2)
        }
        delete qStates[carId];
    }

    /// v1 NN brains: switch a car's Q-function representation. Any change
    /// wipes learned state — tabular rows are cleared, and entering kind 1/2
    /// initializes fresh small-random weights from `seed` (stored so
    /// resetBrain can re-derive them deterministically).
    function setBrainKind(uint256 carId, uint8 kind, uint32 seed) external {
        if (!callers[msg.sender]) revert NotAuthorized();
        require(kind <= 4, "kind");
        uint32[] storage st = qStates[carId];
        for (uint256 i; i < st.length; i++) {
            delete qTable[carId][st[i]];
        }
        delete qStates[carId];
        brainKind[carId] = kind;
        if (kind == 0) {
            delete nnW[carId];
            delete nnSeed[carId];
            return;
        }
        nnSeed[carId] = seed;
        QBrainLib.initModel(nnW[carId], kind, seed);
    }

    /// NN twin of getBrain: packed weight words for UI policy rendering
    /// (client runs the forward pass per cell to draw a heatmap).
    function getNNBrain(uint256 carId) external view returns (uint8 kind, uint256[] memory words) {
        kind = brainKind[carId];
        words = nnW[carId];
    }

    /// Import packed weight words into an NN brain (brain tooling + tests).
    /// The car must already be its target kind (call setBrainKind first) and
    /// `words` must be exactly that kind's packed length. Mirrors getNNBrain on
    /// the write side; never touched by the race path.
    function setNNBrainWeights(uint256 carId, uint256[] calldata words) external {
        if (!callers[msg.sender]) revert NotAuthorized();
        uint8 kind = brainKind[carId];
        require(kind != 0, "not nn");
        (, uint256 nWords) = QBrainLib.paramsOf(kind);
        require(words.length == nWords, "len");
        uint256[] storage w = nnW[carId];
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
        if (!callers[msg.sender]) revert NotAuthorized();
        require(brainKind[parentId] == 2, "parent kind");
        int256[] memory dst = QBrainLib.promote(QBrainLib.load(nnW[parentId], 2));
        // wipe the child's prior tabular rows, if any
        uint32[] storage cst = qStates[childId];
        for (uint256 i; i < cst.length; i++) delete qTable[childId][cst[i]];
        delete qStates[childId];
        brainKind[childId] = 3;
        nnSeed[childId] = seed;
        QBrainLib.initModel(nnW[childId], 3, seed); // size the storage array to 80 words
        QBrainLib.flush(nnW[childId], dst, 3);      // overwrite with the promoted weights
    }

    /// PROMOTE3->4 (S-DM2, research/deathmatch.md #45): grow a converged kind-3
    /// shooter into a kind-4 (DODGE-capable) bud. Every kind-3 feature (W1) and
    /// all nine action columns are frozen into the child BY CONSTRUCTION — only
    /// the new DODGE column 9 ever trains, gated by cfg.nnTrainMask (0x200). Every
    /// kind-3 argmax (movement, fire, jump) is preserved EXACTLY. Parent must be
    /// kind 3; caller-gated like promoteBrain. The child's prior brain is wiped.
    function promoteToDodge(uint256 parentId, uint256 childId, uint32 seed) external {
        if (!callers[msg.sender]) revert NotAuthorized();
        require(brainKind[parentId] == 3, "parent kind");
        int256[] memory dst = QBrainLib.promote3to4(QBrainLib.load(nnW[parentId], 3));
        uint32[] storage cst = qStates[childId];
        for (uint256 i; i < cst.length; i++) delete qTable[childId][cst[i]];
        delete qStates[childId];
        brainKind[childId] = 4;
        nnSeed[childId] = seed;
        QBrainLib.initModel(nnW[childId], 4, seed); // size the storage array to 84 words
        QBrainLib.flush(nnW[childId], dst, 4);      // overwrite with the promoted weights
    }

    /// On-chain forward pass for one observation — the NN brain-viewer read
    /// path (policy heatmaps) and the research harness's probe.
    function nnQRow(uint256 carId, uint32 hash) external view returns (int8[4] memory) {
        uint8 kind = brainKind[carId];
        require(kind == 1 || kind == 2, "use nnQRow9"); // kind 3 has a 9-wide row
        int256[] memory m = QBrainLib.load(nnW[carId], kind);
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
        require(brainKind[carId] == 3, "not kind3");
        int256[] memory m = QBrainLib.load(nnW[carId], 3);
        uint256[] memory active = QBrainLib.activeFromHash(hash);
        int256[9] memory qu;
        int256[16] memory hh;
        QBrainLib.forwardMLP9(m, active, qu, hh);
        return QBrainLib.toQRow9(qu, 0x1FF);
    }

    /// kind-4 twin of nnQRow9: the 10-action Q row (movement + strafe-fire + JUMP
    /// + DODGE) for one observation. Representation view, quantized over all 10.
    function nnQRow10(uint256 carId, uint32 hash) external view returns (int8[10] memory) {
        require(brainKind[carId] == 4, "not kind4");
        int256[] memory m = QBrainLib.load(nnW[carId], 4);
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
        if (!callers[msg.sender]) revert NotAuthorized();
        {
            // NN brains breed unit-granular (whole hidden neurons / input
            // columns), never by Q-row — weight-space row crossover is
            // meaningless under permutation symmetry. All three cars must
            // share one kind; inheritPct (young-brain row discount) has no
            // weight analogue and is ignored for NN kinds in v1.
            uint8 ka = brainKind[parentA];
            if (ka != 0 || brainKind[parentB] != 0) {
                require(ka == brainKind[parentB] && ka == brainKind[childId], "brain kind mismatch");
                int256[] memory child = QBrainLib.breed(
                    QBrainLib.load(nnW[parentA], ka), QBrainLib.load(nnW[parentB], ka), ka, seed, mutatePct
                );
                QBrainLib.flush(nnW[childId], child, ka);
                return;
            }
            require(brainKind[childId] == 0, "brain kind mismatch");
        }
        // wipe the child
        uint32[] storage cst = qStates[childId];
        for (uint256 i; i < cst.length; i++) {
            delete qTable[childId][cst[i]]; // clears value + seen bit (Lever 2)
        }
        delete qStates[childId];

        _inheritRows(parentA, parentB, childId, seed, true, mutatePct, inheritPct);   // A's states (coin-flip vs B)
        _inheritRows(parentB, parentA, childId, seed, false, mutatePct, inheritPct);  // B-only states
    }

    /// pass 1 (flipVsOther=true): iterate `from`'s states, coin-flip against
    /// `other` where both know the state. pass 2: only states `other` lacks.
    function _inheritRows(uint256 from, uint256 other, uint256 childId, uint32 seed, bool flipVsOther, uint8 mutatePct, uint8 inheritPct) internal {
        uint32[] storage st = qStates[from];
        for (uint256 i; i < st.length; i++) {
            uint32 h = st[i];
            if (!flipVsOther) {
                if (qTable[other][h] & Q_SEEN_BIT != 0) continue;  // already handled in pass 1
            }
            // young-brain discount: keep this row with p = inheritPct/100. The
            // roll is deterministic per (seed, h), a distinct salt from the
            // mutation roll below, so a dropped row is dropped reproducibly.
            if (inheritPct < 100 && pseudoRandom(mixSeed(seed ^ 0xA11CE, h), 100) >= inheritPct) continue;
            int8[4] memory q;
            if (flipVsOther && (qTable[other][h] & Q_SEEN_BIT != 0)) {
                q = pseudoRandom(mixSeed(seed, h), 2) == 0 ? _unpackQ(qTable[from][h]) : _unpackQ(qTable[other][h]);
            } else {
                q = _unpackQ(qTable[from][h]);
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
            qStates[childId].push(h);
            qTable[childId][h] = _packQ(q);
        }
    }

    /// Full brain dump for UI policy overlays. Q packed little-endian:
    /// byte k of word = two's-complement q[k].
    function getBrain(uint256 carId) external view returns (uint32[] memory hashes, uint32[] memory packedQ) {
        uint32[] storage st = qStates[carId];
        hashes = new uint32[](st.length);
        packedQ = new uint32[](st.length);
        for (uint256 i; i < st.length; i++) {
            uint32 h = st[i];
            hashes[i] = h;
            int8[4] memory q = _unpackQ(qTable[carId][h]);
            packedQ[i] = uint32(uint8(q[0])) | (uint32(uint8(q[1])) << 8) | (uint32(uint8(q[2])) << 16) | (uint32(uint8(q[3])) << 24);
        }
    }

    /// contract.rs:1530-1591 — states seen, avg confidence, wall-preferring states
    function brainStats(uint256 carId) external view returns (uint32 statesSeen, uint32 avgConfPct, uint32 wallStates) {
        uint32[] storage st = qStates[carId];
        statesSeen = uint32(st.length);
        if (statesSeen == 0) return (0, 0, 0);
        uint256 confSum;
        for (uint256 i; i < st.length; i++) {
            uint32 h = st[i];
            int8[4] memory q = _unpackQ(qTable[carId][h]);
            uint256 best;
            int8 bv = q[0];
            for (uint256 k = 1; k < 4; k++) if (q[k] > bv) { bv = q[k]; best = k; }
            if (bv > 0) confSum += uint256(uint8(bv)) * 100 / 127;
            if ((h >> (best * 4)) & 0xF == 0) wallStates++;
        }
        avgConfPct = uint32(confSum / statesSeen);
    }
}
