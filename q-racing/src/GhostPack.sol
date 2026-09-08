// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";

/// @title GhostPack — the evolving endgame boss
/// @notice A PACK of 4 ghost brains that absorb community training and
///         periodically "molt": the least reliable member is culled and its
///         slot re-bred from the two best, then probation-tested before it is
///         allowed to fight players. Member 0 is the legacy GHOST_ID (0x6057),
///         so the ghost brain/history the game has already trained carries over.
///
/// EVERY CONSTANT HERE IS MEASURED, not guessed. Provenance:
///   demo/analysis/molt.js (cadence/corruption/dud-recovery) and breed.js
///   (child-viability sweep). Findings the design rests on:
///   - Q1 corruption: absorption at the COOLED schedule does NOT corrupt a
///     converged brain — 0/3 broke even at 400 absorbed races. Molting is the
///     safety net for DUDS that form on NEW tracks, not a treadmill for good
///     brains.
///   - Q2 cadence: 50 absorbed races per member keeps the pack mean ~99% and
///     clears an injected dud in a single molt. MOLT_CADENCE = 50.
///   - Q3 probation: 17-25% of bred children are broken, so probation
///     (>= 5 of 6 eval finishes) is MANDATORY. Fallback when a child fails is a
///     mutation-free CLONE of the champion (breedBrains(champ, champ, .., 0)).
///   - breed.js: mutation 15% is safe (28/28 viable children of converged
///     parents). MUTATE_PCT = 15.
///
/// This contract is also the intended TEMPLATE for player-pet breeding later,
/// so it is kept small and self-documenting.
contract GhostPack {
    // --- measured constants -------------------------------------------------
    uint256 public constant PACK_SIZE = 4;      // 4 ghost brains
    uint256 public constant MOLT_CADENCE = 50;  // absorbed races PER MEMBER between molts
    uint256 public constant EVAL_RACES = 6;     // non-training races used to score a member/child
    uint8 public constant EVAL_EPS = 3;         // "race nerves" epsilon during evaluation (percent)
    uint256 public constant PROBATION_MIN = 5;  // a child must finish >= 5 of EVAL_RACES to be fielded
    uint8 public constant MUTATE_PCT = 15;      // crossover mutation rate for a bred child
    uint256 public constant GHOST_BASE = 0x6057; // member 0 == legacy PocketGP GHOST_ID

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    address public owner;
    mapping(address => bool) public trainers; // the game contract is set as a trainer at deploy

    // --- pack state ---------------------------------------------------------
    uint256[PACK_SIZE] internal members;              // fixed member ids (never reassigned)
    uint256[PACK_SIZE] public absorbedTotal;          // lifetime absorbed races per member (drives cooling)
    uint256[PACK_SIZE] public lastEvalFinishes;       // per-member finishes from the most recent molt eval
    uint256 public absorbedSinceMolt;                 // absorbed races across the pack since the last molt
    uint256 public nextMember;                        // round-robin absorb cursor
    uint256 public generation;                        // molts completed
    uint256 public championIdx;                        // slot of the current champion (the brain to fight)

    error NotOwner();
    error NotTrainer();
    error NotReady();

    /// @param culledSlot   pack slot that was re-bred
    /// @param championSlot pack slot of the champion (parent A / clone source)
    /// @param passed       true if the bred child passed probation, false if it
    ///                      was replaced by a mutation-free clone of the champion
    /// @param scores       per-member eval finishes that drove this molt
    event Molt(uint256 indexed generation, uint256 culledSlot, uint256 championSlot, bool passed, uint256[] scores);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyTrainer() { if (!trainers[msg.sender]) revert NotTrainer(); _; }

    constructor(QRaceEngine _engine) {
        engine = _engine;
        owner = msg.sender;
        // member 0 keeps the legacy GHOST_ID so its trained brain carries over;
        // members 1..3 are derived (0x60570001, 0x60570002, 0x60570003).
        members[0] = GHOST_BASE;
        for (uint256 i = 1; i < PACK_SIZE; i++) {
            members[i] = (GHOST_BASE << 16) | i;
        }
    }

    function setTrainer(address t, bool ok) external onlyOwner { trainers[t] = ok; }

    // ------------------------------------------------------------------ absorb
    /// Run ONE training race for the next member (round-robin) on `trackId`.
    /// The Ghost pack learns from community activity through this call. Epsilon
    /// follows the SAME cooling schedule used everywhere else in this game
    /// (see PocketGP/_train): as a member accumulates absorbed races its
    /// exploration cools from 90% down to a 15% floor, which is exactly the
    /// regime measured non-corrupting in molt.js Q1.
    function absorb(uint256 trackId, uint8 tierTag) external onlyTrainer {
        uint256 idx = nextMember;
        uint256 id = members[idx];

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        // cooled schedule: drop = absorbedTotal*4/10; eps = drop>=75 ? 15 : 90-drop
        uint256 drop = absorbedTotal[idx] * 4 / 10;
        cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
        cfg.decay = true;
        cfg.raceEps = new uint8[](0);
        cfg.alphaPpm = 100_000; // engine default alpha (0.1)
        cfg.tierTag = tierTag;
        // seed from mixed block data + per-member/pack counters (deterministic
        // within a block but varies race-to-race so absorption samples widely)
        unchecked {
            cfg.seed = uint32(uint256(keccak256(
                abi.encodePacked(block.timestamp, block.prevrandao, id, absorbedTotal[idx], absorbedSinceMolt)
            )));
        }

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        engine.runRace(address(uint160(id)), ids, trackId, cfg);

        absorbedTotal[idx]++;
        absorbedSinceMolt++;
        nextMember = (idx + 1) % PACK_SIZE;
    }

    // -------------------------------------------------------------------- molt
    /// True once the pack has absorbed a full cadence's worth per member.
    function moltReady() public view returns (bool) {
        return absorbedSinceMolt >= MOLT_CADENCE * PACK_SIZE;
    }

    /// PERMISSIONLESS once ready. There is no discretion in a molt: the eval is
    /// an objective count of finishes on `trackId`, the cull/champion selection
    /// is argmin/argmax, and probation is a hard threshold — so anyone may
    /// trigger the boss's evolution. Nothing here can be gamed by the caller
    /// except the choice of eval track, which only makes the boss better at
    /// that track.
    function molt(uint256 trackId) external {
        if (!moltReady()) revert NotReady();

        // 1) score every member: EVAL_RACES non-training solo races, distinct
        //    deterministic seeds (a per-slot base folded with the generation so
        //    the eval is reproducible within a molt but rotates across molts).
        uint256[PACK_SIZE] memory sc;
        for (uint256 i; i < PACK_SIZE; i++) {
            sc[i] = _evalFinishes(members[i], trackId, _evalSeed(i));
            lastEvalFinishes[i] = sc[i];
        }

        // 2) champion = best; cull = worst; secondBest = best of the rest.
        //    The champion is never the culled slot even under ties.
        uint256 bestI = 0;
        for (uint256 i = 1; i < PACK_SIZE; i++) if (sc[i] > sc[bestI]) bestI = i;
        uint256 secondI = bestI == 0 ? 1 : 0;
        uint256 worstI = bestI == 0 ? 1 : 0;
        for (uint256 i; i < PACK_SIZE; i++) {
            if (i == bestI) continue;
            if (sc[i] > sc[secondI]) secondI = i;
            if (sc[i] < sc[worstI]) worstI = i;
        }

        uint256 culledId = members[worstI];
        uint256 champId = members[bestI];

        // 3) breed the culled slot from the two best (crossover + 15% mutation).
        uint32 bseed;
        unchecked { bseed = uint32(uint256(keccak256(abi.encodePacked("molt", generation, block.prevrandao, trackId)))); }
        // inheritPct=100: pack children inherit the parents' full union — a boss
        // must not start handicapped (measured protocol; player pets use 40).
        engine.breedBrains(champId, members[secondI], culledId, bseed, MUTATE_PCT, 100);

        // 4) probation: the fresh child must finish >= PROBATION_MIN of
        //    EVAL_RACES. 17-25% of children are broken (molt.js Q3), so a
        //    failing child is replaced by a mutation-free CLONE of the champion.
        uint256 childF = _evalFinishes(culledId, trackId, _evalSeed(PACK_SIZE));
        bool passed = childF >= PROBATION_MIN;
        if (!passed) {
            uint32 cseed;
            unchecked { cseed = uint32(uint256(keccak256(abi.encodePacked("clone", generation)))); }
            engine.breedBrains(champId, champId, culledId, cseed, 0, 100); // mutatePct=0, inheritPct=100 => exact clone
        }
        // record the new member's tested quality for the UI (clone ~= champion)
        lastEvalFinishes[worstI] = passed ? childF : sc[bestI];

        championIdx = bestI;
        absorbedSinceMolt = 0;
        generation++;

        uint256[] memory scores = new uint256[](PACK_SIZE);
        for (uint256 i; i < PACK_SIZE; i++) scores[i] = sc[i];
        emit Molt(generation, worstI, bestI, passed, scores);
    }

    /// Run EVAL_RACES non-training solo races and count finishes.
    function _evalFinishes(uint256 id, uint256 trackId, uint32 seedBase) internal returns (uint256 f) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint256 r; r < EVAL_RACES; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = EVAL_EPS;
            unchecked { cfg.seed = seedBase + uint32(r * 977); }
            (, bool fin,) = engine.runRace(address(uint160(id)), ids, trackId, cfg);
            if (fin) f++;
        }
    }

    /// Deterministic per-slot eval seed base, rotated by generation.
    function _evalSeed(uint256 slot) internal view returns (uint32) {
        unchecked { return uint32(5000 + slot * 7919 + generation * 104729); }
    }

    // ------------------------------------------------------------------- views
    /// The current champion member id — the brain challengeGhost should fight.
    function championId() external view returns (uint256) { return members[championIdx]; }

    function memberIds() external view returns (uint256[] memory ids) {
        ids = new uint256[](PACK_SIZE);
        for (uint256 i; i < PACK_SIZE; i++) ids[i] = members[i];
    }

    /// Per-member snapshot for the UI: id, lifetime absorbed races, and last
    /// eval finishes (from the most recent molt).
    function packStats()
        external view
        returns (uint256[] memory ids, uint256[] memory absorbed, uint256[] memory finishes)
    {
        ids = new uint256[](PACK_SIZE);
        absorbed = new uint256[](PACK_SIZE);
        finishes = new uint256[](PACK_SIZE);
        for (uint256 i; i < PACK_SIZE; i++) {
            ids[i] = members[i];
            absorbed[i] = absorbedTotal[i];
            finishes[i] = lastEvalFinishes[i];
        }
    }
}
