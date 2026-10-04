// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {DailySpecs} from "./DailySpecs.sol";
import {GhostImport} from "./GhostImport.sol";

/// @title DailiesSetup — the campaign dailies' go-live core (W1-W6)
/// @notice Audit fix (research/design-vs-implementation.md item 9, 2026-10-03):
///         nothing registered `registerDaily`, so every campaign world's solo
///         daily, both ghost wagers and the Treasury Monday pot were inert until
///         an owner did it by hand. This is the ONE registration routine, shared
///         by script/RegisterDailies.s.sol (JSON + broadcast) and
///         test/RegisterDailies.t.sol (the full deploy + registration + a
///         claimed daily + a settled wager), so they cannot drift — the
///         StarterImport / GhostImport / WorldBuilder split.
///
///         Per campaign world W1..W6 (in RegisterWorlds' order):
///           1. the DAILY-MAZE spec: the family-draw preset (DailySpecs.registerAll;
///              idempotent if RegisterWorlds already ran with WORLD_LOOPS);
///           2. the DAILY GHOST: the certified NN brain from
///              script/data/daily-ghosts.json imported into
///              GHOST_CAR_BASE + i and registered (registerDailyGhost) — the
///              RegisterGhosts ceremony (GhostImport.importGhost);
///           3. the REWARD: registerDaily(world, reward, live) — the BYTES an
///              achieved solo daily mints once per (wallet, world, day), and the
///              MAX STAKE of both ghost wagers (WorldLoops.wagerMaxStake,
///              owner ruling 2026-10-03);
///           4. the TRIAL-TRACK WAGER ghost on the RACING worlds (W1-W4):
///              registerWorldGhost(world, the same ghost, live). The mode worlds
///              (W5 delivery, W6 farm: EVENT_COUNT) refuse it in code
///              (ModeGhostUnsupported), so they get the daily wager only. One
///              ghost per world for both wagers is exactly the configuration
///              research/wager-house-edge.md measured (§0.1).
///
///         AUTH: the broadcaster owns QRaceEngine and WorldLoops (the single
///         deploy key) and is an engine CALLER (setBrainKind /
///         setNNBrainWeights are caller-gated): the script self-grants it once,
///         as RegisterStarters / RegisterGhosts do.
library DailiesSetup {
    /// The default reward per world: PocketGP.DAILY_REWARD (40 BYTES, the base
    /// game's daily). It is also each world's max ghost-wager stake. NOT
    /// CALIBRATED against a BYTES budget (owner flag): override per world.
    uint256 internal constant DEFAULT_REWARD = 40;
    uint8 internal constant WIN_FINISH_ORDER = 0;

    struct Plan {
        uint32[6] worlds;   // campaign worldIds of W1..W6
        uint256[6] rewards; // BYTES per achieved solo daily (= max wager stake)
        bool trialWagers;   // register the trial-track wager ghost on racing worlds
        uint256 ghostBase;  // GhostImport carId base (GhostImport.GHOST_CAR_BASE_DEFAULT)
    }

    struct Result {
        bool[6] dailyGhost;  // a daily ghost was imported + registered
        bool[6] trialWager;  // the trial-track wager ghost was registered
        uint256[6] ghostIds; // carIds (0 = none)
    }

    function defaultPlan(uint32[6] memory worlds) internal pure returns (Plan memory p) {
        p.worlds = worlds;
        for (uint256 i; i < 6; i++) p.rewards[i] = DEFAULT_REWARD;
        p.trialWagers = true;
        p.ghostBase = GhostImport.GHOST_CAR_BASE_DEFAULT;
    }

    /// Register everything for W1..W6. `ghostsJson` = script/data/daily-ghosts.json.
    function register(Vm vm, QRaceEngine engine, WorldLoops wl, string memory ghostsJson, Plan memory p)
        internal
        returns (Result memory r)
    {
        DailySpecs.registerAll(wl, p.worlds);
        for (uint256 i; i < 6; i++) {
            uint32 w = p.worlds[i];
            GhostImport.Ghost memory g = GhostImport.parse(vm, ghostsJson, i + 1);
            if (g.present) {
                uint256 carId = GhostImport.carIdOf(p.ghostBase, i + 1);
                GhostImport.importGhost(
                    engine, wl, w, carId, g, uint32(uint256(keccak256(abi.encodePacked("DG", i + 1))))
                );
                r.dailyGhost[i] = true;
                r.ghostIds[i] = carId;
            }
            wl.registerDaily(w, p.rewards[i], true);
            if (p.trialWagers && g.present && wl.campaign().worldMode(w).winCondition == WIN_FINISH_ORDER) {
                wl.registerWorldGhost(w, r.ghostIds[i], true);
                r.trialWager[i] = true;
            }
        }
    }
}
