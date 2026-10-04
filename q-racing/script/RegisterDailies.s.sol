// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    CAMPAIGN DAILIES GO-LIVE — mazes, daily ghosts, rewards, wager ghosts

    Runs AFTER RegisterWorlds.s.sol (W1-W6 live) and RegisterStarters.s.sol.
    Supersedes running RegisterGhosts.s.sol separately (that script stays as
    the ghost-only re-import). The core is script/DailiesSetup.sol (see its
    header for the four steps per world); test/RegisterDailies.t.sol runs the
    same core after the real deploy and then claims a solo daily and settles
    both ghost wagers on the real contracts.

    ENV:
        ENGINE=<QRaceEngine>  WORLD_LOOPS=<WorldLoops>      (required)
        WORLD_IDS="1,2,3,4,5,6"        campaign worldIds of W1..W6 (RegisterWorlds' order)
        DAILY_REWARDS="40,40,40,40,40,40"  BYTES per achieved daily per world (= max wager stake)
        TRIAL_WAGERS=true              register the trial-track wager ghost on W1-W4
        GHOST_CAR_BASE=<uint>          daily-ghost carId base (default 0x6D6C0000)

    RUN (anvil / local):
        ENGINE=<addr> WORLD_LOOPS=<addr> \
        forge script script/RegisterDailies.s.sol:RegisterDailies \
            --rpc-url http://127.0.0.1:8545 --broadcast
    (mainnet: simulate first, then --broadcast)

    PRECONDITION: the broadcaster owns QRaceEngine and WorldLoops (the deploy
    key). It grants itself engine-caller rights once (RegisterStarters'
    AUTH PATH). Re-runnable: every step overwrites with the same values.
//////////////////////////////////////////////////////////////////////////*/

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {DailiesSetup} from "./DailiesSetup.sol";
import {GhostImport} from "./GhostImport.sol";

contract RegisterDailies is Script {
    error EngineUnset();
    error WorldLoopsUnset();
    error BadList(string what);

    function run() external {
        address engineAddr = vm.envOr("ENGINE", address(0));
        address wlAddr = vm.envOr("WORLD_LOOPS", address(0));
        if (engineAddr == address(0)) revert EngineUnset();
        if (wlAddr == address(0)) revert WorldLoopsUnset();
        QRaceEngine engine = QRaceEngine(engineAddr);
        WorldLoops wl = WorldLoops(wlAddr);

        uint256[6] memory ids = _six(vm.envOr("WORLD_IDS", string("1,2,3,4,5,6")), "WORLD_IDS");
        uint32[6] memory worlds;
        for (uint256 i; i < 6; i++) worlds[i] = uint32(ids[i]);
        DailiesSetup.Plan memory p = DailiesSetup.defaultPlan(worlds);
        p.rewards = _six(vm.envOr("DAILY_REWARDS", string("40,40,40,40,40,40")), "DAILY_REWARDS");
        p.trialWagers = vm.envOr("TRIAL_WAGERS", true);
        p.ghostBase = vm.envOr("GHOST_CAR_BASE", GhostImport.GHOST_CAR_BASE_DEFAULT);
        string memory json = vm.readFile(GhostImport.DATA_PATH);

        console.log("== RegisterDailies ==");
        vm.startBroadcast();
        engine.setCaller(engine.owner(), true);
        DailiesSetup.Result memory r = DailiesSetup.register(vm, engine, wl, json, p);
        vm.stopBroadcast();

        for (uint256 i; i < 6; i++) {
            console.log("  W", i + 1, "world", worlds[i]);
            console.log("     reward / max stake (BYTES)", p.rewards[i]);
            console.log("     daily ghost carId (0 = solo only)", r.ghostIds[i]);
            console.log("     trial-track wager ghost", r.trialWager[i] ? "registered" : "none (mode world or off)");
        }
    }

    function _six(string memory s, string memory what) internal pure returns (uint256[6] memory out) {
        string[] memory parts = vm.split(s, ",");
        if (parts.length != 6) revert BadList(what);
        for (uint256 i; i < 6; i++) out[i] = vm.parseUint(parts[i]);
    }
}
