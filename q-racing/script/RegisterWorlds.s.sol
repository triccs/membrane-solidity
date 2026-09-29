// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    CAMPAIGN-WORLD REGISTRATION — post-deploy WorldCampaign wiring

    Deploy.s.sol / DeployMainnet.s.sol deploy WorldCampaign but deliberately
    register NO worlds (see WorldCampaign.sol's header: "worlds registered
    later via worldCampaign.registerWorld(...), not here"). This script is
    that "later": it turns the measured curriculum research
    (movement-curriculum.md M0-M4, research/neural-brain-v1.md findings
    #21/#24/#25) into the two production worlds.

    World 1 "Movement" (rootable — the campaign's entry point):
        rungs  = ROOKIE, 1J(0xA1), 3J(0xB2), 6-ladder GRR pool
                 (salts 0x60+i*7, i=0..5), 2 line-spread/venturi rungs
                 (0x0A, 0x0B — the M4 rung, finding #24)
        trial  = the 7J ladder (salt 0x21) behind a 4-cell lead-in
                 corridor (WorldBuilder.buildLeadLadder), never a rung
        protocol = bar 700 MEASURED (WorldBuilder.W1_TRIAL_BAR_X10,
                   2026-09-28 luck-proofing, research/inverted-ghost.md §11:
                   on the bare ladder single-rung memorizers certified at
                   650; on the lead-in trial 0/1920 memorizer attempts pass,
                   the curriculum certifies 7/8 seeds 40/40), dnf 100,
                   maxTicks engine-default (registerWorldFull)

    World 2 "Venturi" (NOT rootable — buds must branch in from a certified
    World-1 bud, finding #25's "branch-and-raise" path):
        rungs  = the W2D 4-rung venturi ladder (salts 0x0A, 0x0B, 0x0E, 0x2D)
        trial  = a venturi track (salt 0x0C), never a rung
        protocol = bar 600, dnf 100, maxTicks engine-default (finding #25)

    World 3 "Jumping" (NOT rootable — the first new-VERB world; buds branch
    in from a certified movement bud and raise only the jump column). Content
    is research/w4-jumping-world.md (the memo's "w4" naming predates the
    2026-09-05 campaign-order ruling — movement worlds first, JUMPING 3rd,
    SHOOTING 4th — so it is this THIRD world):
        rungs  = R0 single-hurdle corridor, then the funded 3-track hurdle-
                 ladder rotation (JumpSim.test_jump_funded salts 0x71/0x7A/0x33,
                 nJ 6/7/8)
        trial  = hurdle ladder salt 0xBA (nJ=6, the funded run's mastered-class
                 eval), never a rung
        protocol = bar 600 MEASURED (2026-09-05, #32 grind protocol: funded
                   jumper 395-552 passes 40/40 at 600; a movement-only promoted
                   pet is flat 1000 x40 — jump-required geometry is physically
                   ungrindable, so the 552-vs-1000 gap is total), dnf 100,
                   maxTicks engine-default

    World 4 "Shooting" (NOT rootable — the SHOOT-verb world; same branch-in-
    and-raise path masking the fire columns). Content is
    research/w3-shooting-world.md ("w3" = this FOURTH world under the ruling):
        rungs  = R0 single-crate corridor, two in-lane crate ladders (salts
                 0x71/0x7A, nJ 6/7 — DIFFERENT tracks from W3's same-salt hurdle
                 ladders, different builder), two crate walls (salts 0x8E/0x97)
        trial  = in-lane crate ladder salt 0xE2 (nJ=8, the measured mastered-
                 class draw), never a rung
        protocol = bar 650 DRAFT, dnf 100, maxTicks engine-default (strong band
                   508-717 rotating)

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
        bar 20 MEASURED (test/FarmWorldSim.t.sol v2; higher is better).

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
        if (mcAddr != address(0)) m5 = ContentBuilder.buildM5(tm, MirrorChapter(mcAddr), r.world1Id);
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
        console.log("  rookie          ", r.rookie);
        console.log("  1J ladder 0xA1  ", r.t1j);
        console.log("  3J ladder 0xB2  ", r.t3j);
        for (uint256 i; i < 6; i++) {
            console.log("  pool ladder", i, r.pool[i]);
        }
        console.log("  venturi 0x0A    ", r.venturiA);
        console.log("  venturi 0x0B    ", r.venturiB);
        console.log("  venturi 0x0E    ", r.venturiE);
        console.log("  venturi 0x2D    ", r.venturi2D);
        console.log("  trial1 lead-in 7J 0x21", r.trial1);
        console.log("  trial2 venturi 0x0C", r.trial2);

        console.log("== world 3 (Jumping) tracks ==");
        console.log("  R0 hurdle          ", r.jumpR0);
        console.log("  hurdle ladder 0x71 ", r.hurdle71);
        console.log("  hurdle ladder 0x7A ", r.hurdle7A);
        console.log("  hurdle ladder 0x33 ", r.hurdle33);
        console.log("  jump trial 0xBA    ", r.jumpTrial);

        console.log("== world 4 (Shooting) tracks ==");
        console.log("  R0 crate           ", r.crateR0);
        console.log("  crate ladder 0x71  ", r.crate71);
        console.log("  crate ladder 0x7A  ", r.crate7A);
        console.log("  crate wall 0x8E    ", r.wall8E);
        console.log("  crate wall 0x97    ", r.wall97);
        console.log("  shoot trial 0xE2   ", r.shootTrial);

        console.log("== world 5 (Delivery) tracks ==");
        console.log("  R0 porter corridor ", r.w5R0);
        console.log("  R1 shuttle         ", r.w5R1);
        console.log("  R2 fork            ", r.w5R2);
        console.log("  delivery-run trial ", r.w5Trial);

        console.log("== worlds registered ==");
        console.log("  world1 (Movement) id", r.world1Id);
        console.log("  world2 (Venturi)  id", r.world2Id);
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
        commitDailyWager / settleDailyWager — win 2x stake + dailyReward, loss
        burns the stake, one try per wallet per world per day.)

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
