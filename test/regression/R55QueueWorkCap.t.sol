// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Q68E2EFixture} from "../gas/Q68Fixture.sol";

/// @title  R55_QueueWorkCap
/// @notice R55 (membrane-board, 2026-11-10): one liquidation could be made to
///         cost more gas than the EIP-7825 per-transaction cap (16,777,216).
///         Every premium slot held one escrowed bid, one VIRT leg and one PHY
///         leg at the minimum bid (about 600 CDT of recoverable capital), with
///         the real depth behind them. As built, `Cdp.liquidate` then walked
///         and filled every slot in ONE call: 18,279,512 gas on `ef15d94`.
///         The port now spends a work budget per call and resumes on the next
///         call. This test must stay green: every call under 8,000,000 gas,
///         and the liquidation still finishes.
///         Real Cdp -> LiquidationEngine -> LiqQueue -> registry -> Transmuter.
contract R55QueueWorkCapTest is Q68E2EFixture {
    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
    }

    function test_R55_everyCallUnderTheLine_andTheLiquidationFinishes() public {
        _deployAll();
        _setupR55();
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        uint256 debt0 = cdp.positionDebt(pid);
        (uint256 calls, uint256 maxGas, uint256 repaid,) = _liqToEnd(pid, 80);
        assertLe(maxGas, 8_000_000, "R55: one liquidation call over the 8M line");
        assertFalse(engine.hasArmedTimer(ALICE, pid), "R55: the liquidation did not finish");
        assertGt(calls, 1, "the fill is larger than one call's budget");
        // The as-built target on this position is 179,920 CDT.
        assertGe(repaid, 179_000e18, "R55: repaid less than the target");
        assertEq(debt0 - cdp.positionDebt(pid), repaid);
    }
}
