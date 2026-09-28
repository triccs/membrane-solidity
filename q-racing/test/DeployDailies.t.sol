// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {DeployStack} from "../script/DeployStack.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailySpecs} from "../script/DailySpecs.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

/// The shared deploy routine (Deploy.s.sol / DeployMainnet.s.sol) run as a
/// plain call: the dailies-v2 roller is deployed, authored and wired into both
/// loops, and _assertWired / _assertEngine pass.
contract DailiesDeployHarness is DeployStack {
    function go() external {
        _deployStack(address(new MockUSDC()), address(new MockCDT()), address(0));
        _assertEngine();
        _assertWired();
    }

    /// RegisterWorlds' content (W1-W5 + the W6 farm) + the dailies presets,
    /// then today's maze rolled for every world.
    function content() external returns (uint32[6] memory ids, bool[6] memory ok) {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, worldCampaign);
        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, worldCampaign, ContentBuilder.FARM_TRIAL_BAR_X10);
        ids = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, f.worldId];
        DailySpecs.registerAll(worldLoops, ids);
        for (uint256 i; i < 6; i++) (ok[i],) = worldLoops.rollDaily(ids[i]);
    }

    function maze() external view returns (WorldDailyMaze) {
        return worldDailyMaze;
    }

    function loops() external view returns (address wl, address cl) {
        return (address(worldLoops), address(communityLoops));
    }
}

contract DeployDailiesTest is Test {
    function test_deploy_stack_wires_world_daily_maze() public {
        DailiesDeployHarness h = new DailiesDeployHarness();
        h.go();
        WorldDailyMaze m = h.maze();
        (address wl, address cl) = h.loops();
        assertTrue(m.rollers(wl));
        assertTrue(m.rollers(cl));
        assertEq(m.owner(), address(h), "owner = the deploying key");
        // the six presets register on the REAL campaign worlds (W5 carry mode,
        // W6 harvest mode, W3/W4 always-live hurdle/crate rows) and roll today
        (uint32[6] memory ids, bool[6] memory ok) = h.content();
        for (uint256 i; i < 6; i++) {
            assertEq(ids[i], i + 1);
            assertTrue(ok[i], "today's maze rolled for every campaign world");
        }
    }
}
