// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {QRaceRunner} from "./QRaceRunner.sol";
import {QRulesV1} from "./QRulesV1.sol";
import {QRulesV1Duel} from "./QRulesV1Duel.sol";
import {BrainStore} from "./BrainStore.sol";
import {
    MAX_TICKS as BASE_MAX_TICKS,
    MAX_RACE_TICKS_BOUND as BASE_MAX_RACE_TICKS_BOUND,
    pseudoRandom as _pseudoRandom,
    mixSeed as _mixSeed,
    stateHash as _stateHash
} from "./QRaceBase.sol";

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
///
/// CODE LAYOUT — EIP-170 split + RULES MODULES (2026-09-27,
/// research/rules-modules.md): the single contract had grown to 59,742 bytes of
/// runtime code (2.4x the 24,576-byte EIP-170 limit). It is now split by ROLE so
/// the game can be modded live without ever touching a pet's brain:
///   BrainStore    — PERMANENT, non-upgradeable home of every brain (tabular Q,
///                   NN words + kind, duel brains + record). Created by this
///                   contract, which is its writer; its owner can authorize a
///                   future engine. Holds no rules.
///   rules modules — the per-tick game rules, versioned in this contract's
///                   append-only, PERMISSIONLESS registry (registerRules; a
///                   version's module + codehash are immutable). Version 1 is
///                   the linked library QRulesV1 (+ QRulesV1Duel) = today's
///                   exact behavior. A module is STATICCALLed once per race with
///                   the whole race state (memory image) and can read brains but
///                   write nothing.
///   this contract — orchestrator: auth, the rules registry + per-car rules
///                   binding (a module only ever writes brains bound to its
///                   version — bindRules), LastRace, and every external entry
///                   point (all 34 pre-split selectors unchanged; brain ops and
///                   brain views FORWARD verbatim to the BrainStore). The race
///                   body runs in the linked library QRaceRunner; the TD pass
///                   runs inside the BrainStore (linked BrainLearner).
/// Byte-exactness is pinned by test/DemoParity.t.sol + test/demo-parity.js.
contract QRaceEngine {
    // --- constants (contract.rs:60-92) ---
    // The engine's internal constants and pure helpers (tile predicates, RNG,
    // track memory, packed-Q) live in QRaceBase.sol (file-level, shared by the
    // race libraries); the two public constants are re-exported unchanged.
    uint16 public constant MAX_TICKS = BASE_MAX_TICKS; // default & product race length
    /// Hard ceiling on the tick budget any caller can request (see
    /// QRaceBase.MAX_RACE_TICKS_BOUND for the measured basis). Equal to
    /// MAX_TICKS today, so race behavior is unchanged.
    uint16 public constant MAX_RACE_TICKS_BOUND = BASE_MAX_RACE_TICKS_BOUND;

    // --- storage ---
    address public owner;
    mapping(address => bool) public callers;   // may runRace (game, workshop)
    TrackManager public immutable trackManager;
    /// The permanent brain store (created here; this engine is its writer).
    BrainStore public immutable brainStore;
    /// Who registered rules version v (registerRules' msg.sender; v1 = the
    /// deployer). The ONLY address that may register v's learner in the
    /// BrainStore (BrainStore.setLearner) — so a permissionless learner slot
    /// cannot be front-run by a third party.
    mapping(uint16 => address) public rulesAuthor;

    /// Engine-side race state, grouped so the race libraries take ONE storage
    /// reference: the per-player LastRace record, the rules registry and the
    /// per-car rules binding.
    struct EngineStore {
        mapping(address => LastRace) lastRace;
        /// rules registry: version v (1-based) = rules[v - 1]; append-only.
        address[] rules;
        /// extcodehash of each module at registration (pinned: a version's
        /// code can never change under it — checked before every race).
        bytes32[] rulesCodehash;
        /// rules version a car's brain is bound to; 0 = never bound = v1.
        mapping(uint256 => uint16) carRules;
        /// RESUMABLE races (beginRace / stepRace / finishRace).
        mapping(uint256 => Resume) resumes;
        uint256 raceCount;
    }

    /// An open resumable race: who may drive it, the race inputs (an SSTORE2
    /// blob of abi.encode(carIds, trackId, cfg)) and the latest checkpoint of
    /// its mutable state (SSTORE2 blobs, QRaceRunner checkpoint codec).
    struct Resume {
        address caller;
        address player;
        bool done;
        uint16 version; // the race's rules version (beginRaceRules; 1 = beginRace)
        address inputs;
        address[] ckpt;
    }
    EngineStore internal st;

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

    event RulesRegistered(uint16 indexed version, address indexed module, address indexed registrant);
    event RulesBound(uint256 indexed carId, uint16 indexed version);

    error NotAuthorized();
    error UnknownRules(uint16 version);
    error RulesCodeChanged(uint16 version);
    error NoCode(address module);
    error AlreadyBound(uint256 carId, uint16 version);
    error BrainNotFresh(uint256 carId);

    constructor(TrackManager tm) {
        owner = msg.sender;
        trackManager = tm;
        // The permanent store: its OWNER (who may authorize a future engine as
        // writer) is this engine's deployer; the writer is this engine.
        brainStore = new BrainStore(msg.sender, address(this));
        // version 1 = today's rules (linked library, auto-deployed + linked)
        _register(address(QRulesV1));
    }
    function setCaller(address c, bool ok) external { if (msg.sender != owner) revert NotAuthorized(); callers[c] = ok; }
    function setGame(address g) external { if (msg.sender != owner) revert NotAuthorized(); callers[g] = true; }

    // ------------------------------------------------------------------ RNG
    /// contract.rs:105-121, exact u32 wrapping semantics (QRaceBase.pseudoRandom /
    /// mixSeed; kept as engine members for the PRNG-parity harness).
    function pseudoRandom(uint32 seed, uint32 modulus) internal pure returns (uint32) {
        return _pseudoRandom(seed, modulus);
    }
    function mixSeed(uint32 a, uint32 b) internal pure returns (uint32 x) {
        return _mixSeed(a, b);
    }

    // ------------------------------------------------------------- track mem
    struct Trk { uint8 w; uint8 h; uint16 fastest; bytes tiles; bytes progress; bytes starts; bytes ext; }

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
        return _stateHash(t, x, y, speed); // QRaceBase.stateHash (the tick path's copy)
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
        uint256[] cacheQ;   // Q rows, PACKED (QRaceBase _packQ; the seen bit is
                            // set and ignored) — 1 word/row instead of a 4-word
                            // array + pointer, so the race memory image stays small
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
        // SCRIPTED brain kind (kind == SCRIPTED_KIND): the car's action script,
        // loaded from the BrainStore at race setup. Appended LAST (offsets).
        bytes script;
        uint16 scriptMoves; // SCRIPTED: move count (bytes before the 0xFF separator)
        uint16 duelRounds;  // SCRIPTED: duel rounds played so far this race
        // GAS-OPT (2026-10-04, research/gas-optimization.md): the MLP brain's
        // PACKED words exactly as stored (16 int16 lanes / word; word c = W1 row
        // c, word 72 = b1). Kinds 2-4 only (empty otherwise). The v1 kernels
        // read W1 rows from here (SIMD row sums) and W2 / b2 from `model`; the
        // v1 learner trains W1 here and W2 in `model`. `model` stays the full
        // unpacked image ABI for third-party modules / learners. Appended LAST
        // (field 47, past QRaceCkpt.CAR_WORDS): a pointer the checkpoint codec
        // never reads (rebuilt by _build on resume, like `model`).
        uint256[] modelW;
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
    // (The WIN_* / EV_* / PAYEE_* constants live in QRaceBase.sol.)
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

    struct Sim {
        Trk trk;
        Car[] cars;
        RaceCfg cfg;
        bytes pbp; uint256 pbpLen;
        bytes rps; uint256 rpsLen;
        uint16 tick;
        // bit k: car index k plays its duel policy (explore kept) but does not
        // learn — cfg.noLearnMask on the race path. (The D17 measurement-only
        // random/freeze/force knobs that used to sit beside it were only ever
        // set by duelOnce, which now hands them straight to QRulesV1Duel.duel; on
        // the race path they were always zero.)
        uint8 duelNoLearnMask;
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
        // RULES-MODULE split: the race's DUEL OVERLAY — per distinct car id a
        // 7-word QRulesV1Duel entry (duel brains + dirty bits + record deltas),
        // loaded from the BrainStore on a car's first duel and committed by the
        // runner after the race. duelOvLen = entries in use.
        uint256[] duelOv;
        uint256 duelOvLen;
        // per car index: may this race write that car's brain (bound to the
        // race's rules version)? Recomputed by the runner, never trusted from
        // the module.
        bool[] writable;
        // finishing order (rankCars), handed to the learner (BrainStore.learn)
        uint8[] order;
        // the BrainStore the rules module reads (set by the module from its
        // call header)
        address brainStore;
        // SCRIPTED cars: first tick (1-based) at which a scripted car played an
        // action outside its legal set (0 = none) — validateScript's verdict.
        uint16 scriptBad;
        // RESUMABLE races (beginRace/stepRace): the Q-row caches live in the
        // image (persisted between chunks) instead of the module's frame.
        bool keepCache;
    }

    // ============================================================ rules registry
    /// PERMISSIONLESS (owner ruling 2026-09-27): anyone may register a rules
    /// module; it gets the next version id and is immutable from then on (the
    /// address is append-only and its codehash is pinned). Safe because a
    /// module can only ever WRITE brains bound to its own version, and only a
    /// caller (a world contract) can bind a FRESH car (a bud / frozen clone) to
    /// a version — see bindRules. The module must implement
    /// `loop(address,uint256,uint256)` (the QRulesV1 image entry).
    function registerRules(address module) external returns (uint16 version) {
        return _register(module);
    }

    function _register(address module) internal returns (uint16 version) {
        if (module.code.length == 0) revert NoCode(module);
        st.rules.push(module);
        st.rulesCodehash.push(module.codehash);
        version = uint16(st.rules.length);
        rulesAuthor[version] = msg.sender;
        emit RulesRegistered(version, module, msg.sender);
    }

    function rulesCount() external view returns (uint16) { return uint16(st.rules.length); }
    function rulesModule(uint16 version) external view returns (address) { return st.rules[_checkRules(version) - 1]; }
    /// the rules version a car's brain is bound to (unbound cars report 1)
    function carRules(uint256 carId) external view returns (uint16 v) {
        v = st.carRules[carId];
        if (v == 0) v = 1;
    }

    /// Bind a FRESH car's brain to a rules version (a world contract does this
    /// when it creates a bud or a frozen clone for a world pinned to `version`).
    /// Callers-gated, once per car, and only while the car has no brain at all
    /// — so an existing pet can never be handed to another version's module.
    function bindRules(uint256 carId, uint16 version) external {
        if (!callers[msg.sender]) revert NotAuthorized();
        _checkRules(version);
        if (st.carRules[carId] != 0) revert AlreadyBound(carId, st.carRules[carId]);
        if (!brainStore.isFresh(carId)) revert BrainNotFresh(carId);
        st.carRules[carId] = version;
        emit RulesBound(carId, version);
    }

    function _checkRules(uint16 version) internal view returns (uint16) {
        if (version == 0 || version > st.rules.length) revert UnknownRules(version);
        if (st.rules[version - 1].codehash != st.rulesCodehash[version - 1]) revert RulesCodeChanged(version);
        return version;
    }

    // ------------------------------------------------------------- full race
    /// carIds[0] is the subject whose LastRace is stored under `player`.
    /// Runs rules version 1 (today's rules) — every pre-module caller.
    function runRace(address player, uint256[] calldata carIds, uint256 trackId, RaceCfg calldata cfgIn)
        external returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps)
    {
        if (!callers[msg.sender]) revert NotAuthorized();
        return QRaceRunner.run(st, trackManager, address(brainStore), 1, player, carIds, trackId, cfgIn);
    }

    // ------------------------------------------------------ resumable race
    /// RESUMABLE race (chunked settlement of races above the block gas limit):
    /// beginRace + stepRace(maxTicks)* + finishRace produce EXACTLY the outcome,
    /// replay (RaceReplay event + replayHash), LastRace readouts and brain
    /// writes (duel learning) of runRace for the same inputs — pinned by
    /// test/ResumableRace.t.sol across chunk sizes. Rules v1, NON-training
    /// races only (training reverts: its histories are too large to checkpoint).
    /// Between txs the race's mutable state is checkpointed as SSTORE2 blobs
    /// and the rest is rebuilt from the inputs; the cars' brains must not be
    /// modified while the race is open (frozen clones — the settle use case).
    /// Caller-gated like runRace; only the beginning caller can step/finish.
    function beginRace(address player, uint256[] calldata carIds, uint256 trackId, RaceCfg calldata cfg)
        external returns (uint256 raceId)
    {
        if (!callers[msg.sender]) revert NotAuthorized();
        return QRaceRunner.begin(st, trackManager, address(brainStore), 1, player, carIds, trackId, cfg);
    }

    /// beginRace under an explicit rules version (a world's pinned version):
    /// every chunk runs that version's module (codehash re-checked per chunk,
    /// gas-capped for versions >= 2) and finishRace writes only cars bound to
    /// it — exactly runRaceRules, chunked.
    function beginRaceRules(
        address player, uint256[] calldata carIds, uint256 trackId, RaceCfg calldata cfg, uint16 version
    ) external returns (uint256 raceId) {
        if (!callers[msg.sender]) revert NotAuthorized();
        _checkRules(version);
        return QRaceRunner.begin(st, trackManager, address(brainStore), version, player, carIds, trackId, cfg);
    }

    /// Advance an open race by at most `maxTicks` ticks; true when the race is
    /// over (every car done, or the tick budget spent) and finishRace may run.
    function stepRace(uint256 raceId, uint16 maxTicks) external returns (bool done) {
        if (!callers[msg.sender]) revert NotAuthorized();
        return QRaceRunner.step(st, trackManager, address(brainStore), raceId, maxTicks);
    }

    /// Settle a finished resumable race exactly as runRace would have (rank,
    /// duel-learning commit, LastRace, RaceReplay); returns runRace's tuple.
    function finishRace(uint256 raceId) external returns (uint8 rank, bool finished, uint16 steps) {
        if (!callers[msg.sender]) revert NotAuthorized();
        return QRaceRunner.finish(st, trackManager, address(brainStore), raceId);
    }

    /// runRace under an explicit rules version (a world's pinned version).
    /// Brains are only written for cars bound to `version`.
    function runRaceRules(
        address player, uint256[] calldata carIds, uint256 trackId, RaceCfg calldata cfgIn, uint16 version
    ) external returns (uint8 subjectRank, bool subjectFinished, uint16 subjectSteps) {
        if (!callers[msg.sender]) revert NotAuthorized();
        _checkRules(version);
        return QRaceRunner.run(st, trackManager, address(brainStore), version, player, carIds, trackId, cfgIn);
    }

    /// D17 measurement harness: drive ONE duel outside any race so skill
    /// bars are measurable under controlled pairings (test/DuelGame.t.sol).
    /// Never called on the race path; callers-gated like runRace.
    /// mask bit 0 = side A, bit 1 = side B (random = uniform play; freeze =
    /// pure argmax; noLearn = normal epsilon-greedy play, learning off);
    /// forceA/forceB: 0 = none, else action+1 is always played. Knobbed
    /// sides do not learn. Rules v1 duel (QRulesV1Duel); the result is
    /// committed to the BrainStore for ids bound to v1.
    function duelOnce(
        uint256 idA, uint256 idB, uint32 seed, uint8 duelGame, bool bo3,
        uint8 randomMask, uint8 freezeMask, uint8 noLearnMask, uint8 forceA, uint8 forceB
    ) external returns (bool aWins) {
        if (!callers[msg.sender]) revert NotAuthorized();
        uint256 init = duelGame == 1 ? 8 : 3; // "no duel history yet"
        uint256 opts = uint256(duelGame) | (bo3 ? uint256(1) << 8 : 0)
            | (uint256(forceA) << 16) | (uint256(forceB) << 24)
            | (uint256(randomMask & 3) << 32) | (uint256(freezeMask & 3) << 34) | (uint256(noLearnMask & 3) << 36)
            | (uint256(seed) << 40) | (init << 72) | (init << 80) | (idA == idB ? uint256(1) << 88 : 0);
        (uint256 res, uint256[7] memory ea, uint256[7] memory eb) =
            QRulesV1Duel.duel(_duelEntry(idA), _duelEntry(idB), opts);
        aWins = res & 1 == 1;
        bool okA = st.carRules[idA] <= 1;
        bool okB = idA != idB && st.carRules[idB] <= 1;
        uint256[] memory out = new uint256[]((okA ? 7 : 0) + (okB ? 7 : 0));
        uint256 k;
        if (okA) for (uint256 w; w < 7; w++) out[k++] = ea[w];
        if (okB) for (uint256 w; w < 7; w++) out[k++] = eb[w];
        if (k != 0) brainStore.commitDuels(out);
    }

    function _duelEntry(uint256 id) internal view returns (uint256[7] memory e) {
        (uint256 rps, uint256[3] memory blot) = brainStore.duelBrain(id);
        e[0] = id; e[2] = rps; e[3] = blot[0]; e[4] = blot[1]; e[5] = blot[2];
    }

    // ============================================== SCRIPTED brain kind (mod)
    /// Register a SCRIPTED car (research/rules-modules.md §6): its policy is a
    /// fixed per-tick action script (one byte per tick, <= 100), optionally
    /// followed by 0xFF + a per-duel-round choice stream (<= 128). Callers-gated
    /// (InvertedGhost passes its own reserved-domain id, e.g. keccak
    /// "IG.ghost"); the car must be fresh and unbound (scripted cars always run
    /// rules v1); the script is immutable. See BrainStore.registerScriptedCar.
    function registerScriptedCar(uint256 carId, bytes calldata) external {
        if (st.carRules[carId] != 0) revert AlreadyBound(carId, st.carRules[carId]);
        _fwdOp();
    }

    /// The stored script of a scripted car (empty otherwise).
    function scriptOf(uint256) external view returns (bytes memory) { _fwdView(); }

    /// Posting-time check for a scripted car: simulate `script` ALONE on
    /// `trackId` under `modeCfg` (the world's ModeSpec-applied RaceCfg; training
    /// forced off, seed only matters for contention, of which a solo run has
    /// none) with rules v1. legal = every played action was in the car's legal
    /// set that tick and the script fits the tick budget; illegalAt = the first
    /// offending tick (1-based, 0 = none); finishTicks = ticks to the finish
    /// (0 if it never finishes). Writes nothing.
    function validateScript(uint256 trackId, bytes calldata script, RaceCfg calldata modeCfg)
        external view returns (bool legal, bool finishes, uint16 finishTicks, uint16 illegalAt)
    {
        return QRaceRunner.validate(trackManager, address(brainStore), st.rules[0], trackId, script, modeCfg);
    }

    /// validateScript under an explicit rules version.
    function validateScriptRules(uint256 trackId, bytes calldata script, RaceCfg calldata modeCfg, uint16 version)
        external view returns (bool legal, bool finishes, uint16 finishTicks, uint16 illegalAt)
    {
        address module = st.rules[_checkRules(version) - 1];
        return QRaceRunner.validate(trackManager, address(brainStore), module, trackId, script, modeCfg);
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
        LastRace storage lr = st.lastRace[player];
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
        LastRace storage lr = st.lastRace[player];
        return (lr.dmHits, lr.dmAlive, lr.dmOutTick);
    }

    /// L2 step 2b HARVEST readout: per-car harvest tally for the stored race.
    /// Empty unless the stored race ran EVENT_COUNT (cfg.winCond == WIN_EVENT_COUNT).
    function getLastRaceHarvest(address player) external view returns (uint16[] memory harvests) {
        return st.lastRace[player].harvests;
    }

    /// RAM v1 readout (research/verb-frontier.md): per-car shove tally for the
    /// stored race. Empty unless the stored race ran with cfg.ramEnabled.
    function getLastRaceRams(address player) external view returns (uint16[] memory rams) {
        return st.lastRace[player].rams;
    }

    /// CARRY v1 readout (research/verb-frontier.md): per-car pickups and delivers
    /// for the stored race. Empty unless the stored race ran with cfg.carryEnabled.
    function getLastRaceCarry(address player)
        external view
        returns (uint16[] memory pickups, uint16[] memory delivers)
    {
        LastRace storage lr = st.lastRace[player];
        return (lr.pickups, lr.delivers);
    }

    /// DRAFT v1 readout (research/verb-frontier.md): per-car slipstream tally
    /// (successful +1-cell advances taken while tucked behind a rival) for the
    /// stored race. Empty unless the stored race ran with cfg.draftEnabled.
    function getLastRaceDrafts(address player) external view returns (uint16[] memory drafts) {
        return st.lastRace[player].drafts;
    }

    // ============================================ brain views + ops (forwarded)
    // The brain surface lives in the permanent BrainStore with IDENTICAL
    // signatures; these entry points keep every pre-split selector on the
    // engine. Views STATICCALL the store with this call's calldata verbatim;
    // ops check this engine's callers[] first (same NotAuthorized revert) and
    // then CALL the store (whose writer is this engine). Return data and
    // revert data pass through untouched.

    /// Read a car's RPS brain for the UI: 4 states x 3 throws, plus its record.
    function getRpsBrain(uint256)
        external view returns (int8[3][4] memory, uint32, uint32, uint32) { _fwdView(); }
    /// D17: read a car's Lane Blotto brain: 9 states x 8 splits, plus the
    /// shared duel record.
    function getBlotBrain(uint256)
        external view returns (int8[8][9] memory, uint32, uint32, uint32) { _fwdView(); }
    function rpsWins(uint256) external view returns (uint32) { _fwdView(); }
    function rpsLosses(uint256) external view returns (uint32) { _fwdView(); }
    function rpsDraws(uint256) external view returns (uint32) { _fwdView(); }
    function brainKind(uint256) external view returns (uint8) { _fwdView(); }
    /// NN twin of getBrain: packed weight words for UI policy rendering.
    function getNNBrain(uint256) external view returns (uint8, uint256[] memory) { _fwdView(); }
    /// On-chain forward pass for one observation (kinds 1/2) — brain viewer.
    function nnQRow(uint256, uint32) external view returns (int8[4] memory) { _fwdView(); }
    /// kind-3 9-action Q row (representation view, full legal mask).
    function nnQRow9(uint256, uint32) external view returns (int8[9] memory) { _fwdView(); }
    /// kind-4 10-action Q row (representation view, full legal mask).
    function nnQRow10(uint256, uint32) external view returns (int8[10] memory) { _fwdView(); }
    /// Full tabular brain dump for UI policy overlays.
    function getBrain(uint256) external view returns (uint32[] memory, uint32[] memory) { _fwdView(); }
    /// contract.rs:1530-1591 — states seen, avg confidence, wall-preferring states
    function brainStats(uint256) external view returns (uint32, uint32, uint32) { _fwdView(); }

    /// Port of the Rust `ResetQ { car_id }` handler — see BrainStore.resetBrain.
    function resetBrain(uint256) external { _fwdOp(); }
    /// Switch a car's Q-function representation — see BrainStore.setBrainKind.
    function setBrainKind(uint256, uint8, uint32) external { _fwdOp(); }
    /// Import packed NN weight words — see BrainStore.setNNBrainWeights.
    function setNNBrainWeights(uint256, uint256[] calldata) external { _fwdOp(); }
    /// PROMOTE kind 2 -> 3 — see BrainStore.promoteBrain.
    function promoteBrain(uint256, uint256, uint32) external { _fwdOp(); }
    /// PROMOTE kind 3 -> 4 — see BrainStore.promoteToDodge.
    function promoteToDodge(uint256, uint256, uint32) external { _fwdOp(); }
    /// Generic head PROMOTE into any wider (built-in or registered) MLP kind —
    /// see BrainStore.promoteHeads (new with the rules-module design).
    function promoteHeads(uint256, uint256, uint8, uint32) external { _fwdOp(); }
    /// Breed a child brain from two parents — see BrainStore.breedBrains.
    function breedBrains(uint256, uint256, uint256, uint32, uint8, uint8) external { _fwdOp(); }

    function _fwdView() internal view {
        address bs = address(brainStore);
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := staticcall(gas(), bs, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }

    function _fwdOp() internal {
        if (!callers[msg.sender]) revert NotAuthorized();
        address bs = address(brainStore);
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := call(gas(), bs, 0, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }
}
