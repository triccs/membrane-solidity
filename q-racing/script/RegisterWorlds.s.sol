// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    CAMPAIGN-WORLD REGISTRATION — post-deploy WorldCampaign wiring

    Deploy.s.sol / DeployMainnet.s.sol deploy WorldCampaign but deliberately
    register NO worlds (see WorldCampaign.sol's header: "worlds registered
    later via worldCampaign.registerWorld(...), not here"). This script is
    that "later": WorldBuilder.build registers the PROBE-GATED curriculum
    (owner rulings 2026-09-30, research/campaign-trials.md). Every world
    below W5 gets setCurriculum (per-rung probe pools of fresh family draws,
    tile-distinct from every rung; the gate WorldBuilder.gate()/verbGate())
    and setTrialPool (a pooled Trial of 16 unseen draws, per race <=
    ceil(1.3 x optimal), 7 of 8 races must pass). The tile guard
    (CurriculumLib.requireUnseen) refuses any trial/probe draw whose tiles
    equal a rung's.

    World 1 "Movement" (rootable — the campaign's entry point):
        rungs  = the FLOW family lessons (script/FlowTracks.sol): J1, TURNS,
                 J3, GOO (one skill: junction reading on down/east flow)
        probes = 8 distinct fresh draws per rung (J1 has 5), gate 6 current +
                 8 review races within 1.5x optimal, rehearse 1-in-4, alpha
                 drop after the first graduation
        trial  = 16 KIND_TRIAL draws (lead-in + 3-4 junctions + 1-2 jogs)

    World 2 "Venturi" (NOT rootable — branch in from a certified W1 bud):
        rungs  = venturi salts 0x0A, 0x0E, 0x2D; probe + trial pools are
                 fresh venturi layouts (keccak("w2venturi", s)), same gate

    World 3 "Jumping" / World 4 "Shooting" (NOT rootable — branch in from a
    certified W1 bud; the bud is PROMOTED to kind 3 and trains the verb
    heads only: W3 mask 0x100 JUMP, W4 mask 0x0F0 strafe-fire):
        rungs  = R0 single-hurdle / single-crate corridor, then two flow
                 lessons with the verb obstacle (HJ1/HJ2, CJ1/CW)
        gate   = verbGate(): 4 current + 4 review probe races, 40-tick budget
        trial  = 16 one-junction verb draws (HTRIAL / CTRIAL)

    World 5 "Delivery" (NOT rootable — the CARRY-verb world; same branch-in-
    and-raise path as W3/W4, masking the carry column). Content is
    research/verb-frontier.md's CARRY verb as measured by test/CarrySim.t.sol
    (contact pickup on an ITEM tile 0x90 with empty hands, contact drop +
    EV_DELIVER on a DEPOSIT tile 0xA0 while holding; TABULAR-only in v1):
        rungs  = R0 "porter corridor" (single item -> single deposit, no
                 fork — the intro rung), R1 "shuttle" (byte-for-byte port of
                 CarrySim's M-CAR1, the measured 24/24 perfect loop), R2
                 "fork" (NEW geometry: two fork/merge segments gating the
                 efficient line on carry state — item branch while empty,
                 deposit branch while holding)
        trial  = "delivery run" (NEW geometry, never a rung): a fork-gated
                 item, a second on-line item, then a fork-gated deposit
        protocol = carryEnabled=true, deliverReward=40 (CarrySim's measured
                   DREWARD), deliverTeam=false (individual credit), win
                   condition EVENT_COUNT / EV_DELIVER, dnf 100, maxTicks 44
                   (CarrySim's TICKS). trialBarX10 = 12 MEASURED
                   (2026-09-06, #32 grind protocol, test/W5DeliverySim.t.sol
                   on the registered WorldBuilder geometry: INTENDED 16-20
                   passes 40/40 at 12, BLIND max 2 / MEMORIZER max 7 both
                   0/40 — mid-gap of the perfect-separation window (7,16];
                   scoring is deliveries, HIGHER is better, ceiling 20)

    2026-09-27 CONTENT (script/ContentBuilder.sol, owner rulings #4/#7/#8/#10):
      - M5 "Signs & mirrors" CHAPTER on MirrorChapter, bound to World 1
        (env MIRROR_CHAPTER; skipped if unset): deck = Gate3's 1J flash-card
        pair + CurriculumM5Sim mirror salts 0x01/0x02 (true pairs), held-out
        exam = fresh-id 1J pair, quality bar 115 MEASURED (1J only).
      - 8-PET VENUES GOOWEAVE / BOOSTGLIDE / PAIRMERGE (env WAGER_ESCROW;
        skipped if unset) + write-once WagerEscrow venue presets (maxTicks
        100/100/60, merit-priority contention, Lane Blotto) — paid 8-pet
        races are WagerEscrow tournaments on these tracks.
      - World 6 "Farm" (co-op farming, NOT rootable): rung = Farm2Sim field,
        trial = outer-lanes field, EVENT_COUNT on EV_HARVEST with TEAM
        scoring + individual credit, harvest 25 / ripen 2 / 30 ticks, trial
        bar 20 MEASURED (test/FarmWorldSim.t.sol v2; higher is better) —
        RE-MEASURED ON NN 2026-09-30: bar 32 (ContentBuilder.FARM_TRIAL_BAR_X10,
        research/dailies-difficulty.md §5.3).

    World 1 and World 2 SHARE the 0x0A/0x0B venturi tracks: WorldBuilder
    builds each ONCE and both worlds' rung lists reference the same trackId.
    Worlds 3 and 4 introduce only NEW tracks (no sharing with W1/W2, and even
    their shared 0x71/0x7A salts yield distinct trackIds via distinct builders).

    All track-generation math (keccak("track", salt) ladders,
    keccak("venturi", salt) rings) lives in script/WorldBuilder.sol, ported
    byte-for-byte from test/ProductRaceSim.t.sol / test/CurriculumM4Sim.t.sol
    so every track registered here is identical to the one the research
    measured. test/RegisterWorlds.t.sol calls the same WorldBuilder.build()
    entrypoint this script does, so the deploy artifact and its regression
    test can never silently diverge.

    RUN (anvil / local):
        WORLD_CAMPAIGN=<addr> TRACK_MANAGER=<addr> \
        forge script script/RegisterWorlds.s.sol:RegisterWorlds \
            --rpc-url http://127.0.0.1:8545 --broadcast

    RUN (mainnet — simulate first, THEN add --broadcast):
        WORLD_CAMPAIGN=<addr> TRACK_MANAGER=<addr> \
        forge script script/RegisterWorlds.s.sol:RegisterWorlds \
            --rpc-url <rpc> -vvvv
        (add --broadcast only once the simulation output looks right)

    PRECONDITION: TrackManager.addTrack is `onlyAuthoring` (owner or a
    whitelisted author) and WorldCampaign's registerWorld/registerWorldFull
    are `onlyOwner`. Both roles are fixed at construction to the deploying
    key — so this
    script MUST be broadcast from the SAME key that ran Deploy.s.sol
    (msg.sender) / DeployMainnet.s.sol (OWNER). Any other broadcaster
    reverts with TrackManager.NotOwner / WorldCampaign.NotOwner.
//////////////////////////////////////////////////////////////////////////*/

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldBuilder} from "./WorldBuilder.sol";
import {ContentBuilder} from "./ContentBuilder.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {WagerEscrow} from "../src/WagerEscrow.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {DailySpecs} from "./DailySpecs.sol";

contract RegisterWorlds is Script {
    error TrackManagerUnset();
    error WorldCampaignUnset();

    function run() external {
        address tmAddr = vm.envOr("TRACK_MANAGER", address(0));
        address wcAddr = vm.envOr("WORLD_CAMPAIGN", address(0));
        if (tmAddr == address(0)) revert TrackManagerUnset();
        if (wcAddr == address(0)) revert WorldCampaignUnset();

        console.log("== RegisterWorlds: pre-flight ==");
        console.log("  TRACK_MANAGER  ", tmAddr);
        console.log("  WORLD_CAMPAIGN ", wcAddr);

        TrackManager tm = TrackManager(tmAddr);
        WorldCampaign wc = WorldCampaign(wcAddr);

        // 2026-09-27 owner-ruled content (script/ContentBuilder.sol): the M5
        // flash-card chapter (on MirrorChapter, bound to W1), the three measured
        // 8-pet venues (+ their write-once WagerEscrow venue presets), and the
        // co-op FARM world (W6). MIRROR_CHAPTER / WAGER_ESCROW are optional so
        // the base worlds can still be registered alone; both contracts must be
        // owned by this broadcaster.
        address mcAddr = vm.envOr("MIRROR_CHAPTER", address(0));
        address escAddr = vm.envOr("WAGER_ESCROW", address(0));
        // Dailies v2: WORLD_LOOPS (optional, owner key) registers each world's
        // DAILY-MAZE spec (script/DailySpecs.sol) — deterministic content like
        // the tracks here. Rewards + daily ghosts stay the owner's follow-on.
        address wlAddr = vm.envOr("WORLD_LOOPS", address(0));

        vm.startBroadcast();
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        ContentBuilder.M5Result memory m5;
        ContentBuilder.VenueResult memory venues;
        // M5 RETIRED on the gated W1 (2026-10-02, research/campaign-trials.md
        // §12, MEASURED on chain, test/M5FlowSim.t.sol): flow-certified buds pass
        // the M5 exam 1/24 untrained and 0/24 after 64 flash cards, and the
        // drilling trains AROUND the gate and destroys W1 driving (all four W1
        // rung probes: 22/24 control -> 5/24 drilled). MirrorChapter now refuses
        // gated worlds; MIRROR_CHAPTER is accepted and ignored.
        mcAddr;
        if (escAddr != address(0)) venues = ContentBuilder.buildVenues(tm, WagerEscrow(escAddr));
        ContentBuilder.FarmResult memory farm = ContentBuilder.buildFarm(tm, wc, ContentBuilder.FARM_TRIAL_BAR_X10);
        if (wlAddr != address(0)) {
            DailySpecs.registerAll(
                WorldLoops(wlAddr), [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, farm.worldId]
            );
        }
        vm.stopBroadcast();

        console.log("== 2026-09-27 content ==");
        console.log("  M5 chapter id (0 = MIRROR_CHAPTER unset)", m5.chapterId);
        console.log("  venue GOOWEAVE   ", venues.gooweave);
        console.log("  venue BOOSTGLIDE ", venues.boostglide);
        console.log("  venue PAIRMERGE  ", venues.pairmerge);
        console.log("  world6 (Farm) id ", farm.worldId);

        console.log("== tracks built ==");
        console.log("  W1 J1 lesson (built, not a rung)", r.w1Rungs[0]);
        console.log("  W1 rung TURNS (flow)", r.w1Rungs[1]);
        console.log("  W1 rung J3 (flow)   ", r.w1Rungs[2]);
        console.log("  W1 rung GOO (flow)  ", r.w1Rungs[3]);
        console.log("  W1 pooled Trial draws", r.w1TrialDraws);
        console.log("  W2 rung SLICK (speed)", r.w2Rungs[0]);
        console.log("  W2 rung BOOST (speed)", r.w2Rungs[1]);
        console.log("  W2 pooled Trial draws", r.w2TrialDraws);
        console.log("  retired venturi 0x0A / 0x0E / 0x2D (built, unregistered)", r.venturiA, r.venturiE);

        console.log("== world 3 (Jumping) tracks ==");
        console.log("  R0 hurdle          ", r.jumpR0);
        console.log("  HJUNC lesson (v2)  ", r.w3Lessons[0]);
        console.log("  HJOG lesson (v2)   ", r.w3Lessons[1]);
        console.log("  pooled Trial draws ", r.w3TrialDraws);

        console.log("== world 4 (Shooting) tracks ==");
        console.log("  R0 crate           ", r.crateR0);
        console.log("  CJUNC lesson (v2)  ", r.w4Lessons[0]);
        console.log("  CJOG lesson (v2)   ", r.w4Lessons[1]);
        console.log("  pooled Trial draws ", r.w4TrialDraws);

        console.log("== world 5 (Delivery) tracks ==");
        console.log("  R0 porter corridor ", r.w5R0);
        console.log("  R1 shuttle         ", r.w5R1);
        console.log("  R2 fork            ", r.w5R2);
        console.log("  delivery-run trial ", r.w5Trial);

        console.log("== worlds registered ==");
        console.log("  world1 (Movement) id", r.world1Id);
        console.log("  world2 (Venturi / SPEED) id", r.world2Id);
        console.log("  world3 (Jumping)  id", r.world3Id);
        console.log("  world4 (Shooting) id", r.world4Id);
        console.log("  world5 (Delivery) id", r.world5Id);
    }

    /*//////////////////////////////////////////////////////////////////////
        FOLLOW-ON (NOT executed by this script): WorldLoops per-world ops

        Deploy.s.sol / DeployMainnet.s.sol now also deploy WorldLoops (the
        per-world DAILY + wagerable GHOST unification layer, src/WorldLoops.sol)
        and wire engine.setCaller + game.setTokenMinter for it, but — same
        reasoning as "worlds registered later, not here" above — they register
        NO per-world dailies or ghosts. That is deliberately a SEPARATE,
        owner-run op, same shape as this file, run AFTER both RegisterWorlds
        (worlds must be `live` — registerDaily/registerWorldGhost both revert
        BadWorld() otherwise) and the owner minting + training a certified
        ghost-stock brain per world (the same "certified stock the owner mints
        and trains off this contract" op Genesis starter lines / GhostPack
        members already use — see WorldLoops.sol's registerWorldGhost comment).

        Per world (Movement / Venturi / Jumping / Shooting / Delivery), the
        owner would run, from the WorldLoops address (WORLD_LOOPS env var,
        owner key). (Dailies v2, 2026-09-28: with WORLD_LOOPS set THIS script
        already registers each world's DAILY-MAZE spec — DailySpecs.registerAll.
        The daily ghost is registerDailyGhost(worldId, carId, true) — any world,
        mode worlds included; unset, the daily WAGER races the wager ghost
        below, and with neither there is no daily wager. Owner ruling
        2026-09-29: claimDaily is SOLO; the ghost race is the BYTES wager
        commitDailyWager / settleDailyWager — 2026-10-03: double-or-nothing,
        stake <= dailyReward, win 2x stake, loss burns the stake, one try per
        wallet per world per day; the trial-track wager is the same model.)

            worldLoops.registerDaily(worldId, rewardBytes, true);
                // rewardBytes: flat BYTES paid once/day/(player,world) on an
                // ACHIEVED eval race over that world's rungs (see claimDaily).
                // claimDaily is mode-aware (W5 go-live): it applies the
                // world's frozen ModeSpec (ModeCfgLib.applyMode — byte-exact
                // no-op for W1-W4) and pays on the world's own objective —
                // a finish for a racing world, >=1 delivery for W5's
                // EVENT_COUNT (finish tiles are disarmed under EVENT_COUNT,
                // so a fin-gated payout would never fire there). W5's daily
                // IS registrable like the others.

            worldLoops.registerWorldGhost(worldId, ghostCarId, true);
                // ghostCarId: a certified stock brain minted+trained by the
                // owner OFF this contract (engine.setBrainKind/breedBrains,
                // same op as Genesis lines / GhostPack members), then
                // referenced here — WorldLoops never trains it, only races it
                // via runRace(cfg.duelGame = 1, D17 Lane Blotto) at settle.
                // RACING-ONLY AT LAUNCH: this call REVERTS
                // (ModeGhostUnsupported) for any non-FINISH_ORDER world, so
                // W5 "Delivery" gets NO wagered ghost until a mode-duel
                // settle design is measured — the runbook's wager-lane
                // ruling enforced in code, not by operator discipline.

        This is deliberately left as documentation, not code: unlike track
        registration (deterministic from WorldBuilder's salts), the per-world
        rewardBytes economics and the certified ghostCarId per world are owner
        judgment calls made post-deploy, after watching each world's live
        curriculum — exactly the class of op RegisterWorlds itself is NOT
        (RegisterWorlds is deterministic content, this is tuned economics).
    //////////////////////////////////////////////////////////////////////*/
}
