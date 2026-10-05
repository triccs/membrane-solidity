// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    DAILY-GHOST CEREMONY — import the certified NN daily ghosts on-chain

    Runs AFTER RegisterWorlds.s.sol (worlds live; with WORLD_LOOPS set it also
    registered each world's DAILY-MAZE spec) and RegisterStarters.s.sol. Reads
    script/data/daily-ghosts.json (research/dailies-difficulty.md §7, re-picked
    2026-10-04 on the integrated content / learner: certified NN brains raised
    on the product path — Genesis line -> starter -> W1 gated curriculum ->
    budFromBud -> the world's curriculum -> Trial — EVERY certified calibration
    bud a candidate, picked on calibration days by the pre-registered rule and
    confirmed on held-out days) and, per campaign world index 1..6 present in
    the file:
        engine.setBrainKind(carId, kind, seed)
        engine.setNNBrainWeights(carId, words)
        worldLoops.registerDailyGhost(worldId, carId, true)
    carId = GHOST_CAR_BASE (default 0x6D6C0000) + worldIndex.

    The daily ghost IS the daily ghost WAGER's opponent (WorldLoops
    commitDailyWager / settleDailyWager — the only ghost wager since the
    trial-track wager was retired, owner ruling 2026-10-04); the wager opens
    once the world's daily reward (its max stake) is registered.

    ENV:
        ENGINE=<QRaceEngine>  WORLD_LOOPS=<WorldLoops>   (required)
        WORLD_IDS="1,2,3,4,5,6"   campaign worldIds of W1..W6 in order
                                  (RegisterWorlds' order; default 1..6)
        GHOST_CAR_BASE=<uint>      (optional)

    RUN (anvil / local):
        ENGINE=<addr> WORLD_LOOPS=<addr> \
        forge script script/RegisterGhosts.s.sol:RegisterGhosts \
            --rpc-url http://127.0.0.1:8545 --broadcast
    (mainnet: simulate first, then --broadcast)

    PRECONDITION: the broadcaster owns QRaceEngine AND WorldLoops (the single
    deploy key; see RegisterStarters.s.sol's AUTH PATH). It grants itself
    engine-caller rights once, exactly as RegisterStarters does. Re-runnable:
    a re-run overwrites the same carIds with the same words.
//////////////////////////////////////////////////////////////////////////*/

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {GhostImport} from "./GhostImport.sol";

contract RegisterGhosts is Script {
    error EngineUnset();
    error WorldLoopsUnset();
    error BadWorldIds();

    function run() external {
        address engineAddr = vm.envOr("ENGINE", address(0));
        address wlAddr = vm.envOr("WORLD_LOOPS", address(0));
        if (engineAddr == address(0)) revert EngineUnset();
        if (wlAddr == address(0)) revert WorldLoopsUnset();
        uint256 base = vm.envOr("GHOST_CAR_BASE", GhostImport.GHOST_CAR_BASE_DEFAULT);
        uint32[6] memory ids = _worldIds(vm.envOr("WORLD_IDS", string("1,2,3,4,5,6")));

        QRaceEngine engine = QRaceEngine(engineAddr);
        WorldLoops wl = WorldLoops(wlAddr);
        string memory json = vm.readFile(GhostImport.DATA_PATH);

        console.log("== RegisterGhosts ==");
        vm.startBroadcast();
        engine.setCaller(engine.owner(), true);
        for (uint256 i = 1; i <= 6; i++) {
            GhostImport.Ghost memory g = GhostImport.parse(vm, json, i);
            if (!g.present) {
                console.log("  [skip] world index", i, "(no ghost in data; daily stays solo)");
                continue;
            }
            uint256 carId = GhostImport.carIdOf(base, i);
            GhostImport.importGhost(engine, wl, ids[i - 1], carId, g, uint32(uint256(keccak256(abi.encodePacked("DG", i)))));
            console.log("  [ok]   world index", i, "carId", carId);
        }
        vm.stopBroadcast();
    }

    function _worldIds(string memory s) internal pure returns (uint32[6] memory ids) {
        string[] memory p = vm.split(s, ",");
        if (p.length != 6) revert BadWorldIds();
        for (uint256 i; i < 6; i++) ids[i] = uint32(vm.parseUint(p[i]));
    }
}
