// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {DeployStack} from "../script/DeployStack.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// The shared deploy routine (Deploy.s.sol / DeployMainnet.s.sol) run as a
/// plain call: the dailies-v2 roller is deployed, authored and wired into both
/// loops, and _assertWired / _assertEngine pass.
contract DailiesDeployHarness is DeployStack {
    function go() external {
        _deployStack(address(new MockUSDC()), address(new MockCDT()), address(0));
        _assertEngine();
        _assertWired();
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
        // the campaign presets validate against a plain racing world's spec
        assertEq(DailySpecs.movement().w, 11);
    }
}
