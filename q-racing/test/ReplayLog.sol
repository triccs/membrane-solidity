// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";

/// Lever 1 test helper: the tick-by-tick replay (pbp, rps) is no longer returned
/// by getLastRace — it is emitted in the `RaceReplay(address,uint16,uint8,bytes,
/// bytes)` event. Tests that need the replay bytes call `vm.recordLogs()` BEFORE
/// the race, then `ReplayLog.last(vm.getRecordedLogs())` after it, which returns
/// the decoded fields of the most recent RaceReplay log.
library ReplayLog {
    function sig() internal pure returns (bytes32) {
        return keccak256("RaceReplay(address,uint16,uint8,bytes,bytes)");
    }

    /// most recent RaceReplay in `logs`
    function last(Vm.Log[] memory logs)
        internal pure
        returns (uint16 ticks, uint8 numCars, bytes memory pbp, bytes memory rps)
    {
        bytes32 s = sig();
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics.length != 0 && logs[i - 1].topics[0] == s) {
                return abi.decode(logs[i - 1].data, (uint16, uint8, bytes, bytes));
            }
        }
        revert("ReplayLog: no RaceReplay event");
    }
}
