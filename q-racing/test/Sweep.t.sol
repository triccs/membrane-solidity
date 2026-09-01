// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test, console2} from "forge-std/Test.sol";
import {MazeGen, Learnability} from "../src/MazeGen.sol";

/// What openness does the ON-CHAIN generator need to clear the learnability bar?
contract SweepTest is Test {
    function test_sweep_openness() public pure {
        uint256[5] memory opens = [uint256(20), 30, 40, 50, 60];
        for (uint256 o; o < 5; o++) {
            uint256 pass; uint256 sum; uint256 n;
            for (uint32 s = 1; s <= 40; s++) {
                bytes memory t = MazeGen.generate(11, 11, s * 7919, opens[o]);
                uint256 a = Learnability.aliasPct(t, 11, 11);
                sum += a; n++;
                if (a <= 25) pass++;
            }
            console2.log(string.concat(
                "open ", vm.toString(opens[o]), "%  -> pass ",
                vm.toString(pass * 100 / n), "%  avgAlias ", vm.toString(sum / n), "%"));
        }
    }
}
