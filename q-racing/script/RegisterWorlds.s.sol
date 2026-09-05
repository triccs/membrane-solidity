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
        trial  = a 7J ladder (salt 0x21), never a rung
        protocol = DEFAULT (WorldCampaign.TRIAL_BAR_X10 — currently 650
                   post finding #32's grind-hardening, dnf 100, maxTicks
                   engine-default; this script calls the convenience
                   registerWorld() so it tracks the live constant instead
                   of hardcoding a bar)

    World 2 "Venturi" (NOT rootable — buds must branch in from a certified
    World-1 bud, finding #25's "branch-and-raise" path):
        rungs  = the W2D 4-rung venturi ladder (salts 0x0A, 0x0B, 0x0E, 0x2D)
        trial  = a venturi track (salt 0x0C), never a rung
        protocol = bar 600, dnf 100, maxTicks engine-default (finding #25)

    World 1 and World 2 SHARE the 0x0A/0x0B venturi tracks: WorldBuilder
    builds each ONCE and both worlds' rung lists reference the same trackId.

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

        vm.startBroadcast();
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        vm.stopBroadcast();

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
        console.log("  trial1 7J 0x21  ", r.trial1);
        console.log("  trial2 venturi 0x0C", r.trial2);

        console.log("== worlds registered ==");
        console.log("  world1 (Movement) id", r.world1Id);
        console.log("  world2 (Venturi)  id", r.world2Id);
    }
}
