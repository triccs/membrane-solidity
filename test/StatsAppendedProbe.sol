// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";

/// @title  StatsAppendedProbe
/// @notice Reads `LiquidationEngine.StatsAppended` records back out of recorded
///         logs.
/// @dev    PROPOSAL D1 (`proposal/liquidation-gas-behavioral`): the engine no
///         longer persists its `_stats` ring, so `statsLength()` and
///         `statAt(i)` are gone. Every field those views were asserted on —
///         `positionId`, `positionOwner`, `outcome`, `debtRepaid` — is still
///         carried by the `StatsAppended` log, unchanged, so the suites keep
///         the same assertions and read them from here instead.
///         (`blockTime` and `timerStartedAt` are NOT in the event and are no
///         longer observable; no test asserted on either.)
///
///         Usage: `vm.recordLogs()` before the measured call, then
///         `StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), i)`.
///         `vm.getRecordedLogs()` DRAINS the buffer — call it once per assert
///         block, or re-arm `vm.recordLogs()` per iteration in a loop.
library StatsAppendedProbe {
    struct Stat {
        uint256 positionId;
        address positionOwner;
        uint256 outcome;
        uint256 debtRepaid;
    }

    /// @dev `LiquidationOutcome` is a `uint8` in the canonical event signature.
    function topic0() internal pure returns (bytes32) {
        return LiquidationEngine.StatsAppended.selector;
    }

    function count(Vm.Log[] memory logs, address emitter) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (_isStat(logs[i], emitter)) ++n;
        }
    }

    /// @notice The `k`-th `StatsAppended` from `emitter`, oldest first —
    ///         the logical index the removed `statAt(k)` used.
    function at(Vm.Log[] memory logs, address emitter, uint256 k) internal pure returns (Stat memory) {
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (_isStat(logs[i], emitter)) {
                if (n == k) return _decode(logs[i]);
                ++n;
            }
        }
        revert("StatsAppendedProbe: index out of range");
    }

    function last(Vm.Log[] memory logs, address emitter) internal pure returns (Stat memory) {
        uint256 n = count(logs, emitter);
        require(n != 0, "StatsAppendedProbe: no StatsAppended log");
        return at(logs, emitter, n - 1);
    }

    function _isStat(Vm.Log memory l, address emitter) private pure returns (bool) {
        return l.emitter == emitter && l.topics.length == 3 && l.topics[0] == LiquidationEngine.StatsAppended.selector;
    }

    function _decode(Vm.Log memory l) private pure returns (Stat memory s) {
        s.positionId = uint256(l.topics[1]);
        s.positionOwner = address(uint160(uint256(l.topics[2])));
        (s.outcome, s.debtRepaid) = abi.decode(l.data, (uint256, uint256));
    }
}
