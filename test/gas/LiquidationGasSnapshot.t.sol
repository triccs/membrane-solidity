// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/console2.sol";
import {Q68E2EFixture} from "./Q68Fixture.sol";
import {LiquidationGasSnapshot as Snap} from "./LiquidationGasSnapshot.sol";

/// @title  Whole-liquidation gas, MEASURED (Q68; owner ruling 2026-11-12:
///         "We need to be fully measuring whole liquidation gas all the time.
///         ... You cannot have liquidations stall.")
/// @notice Every scenario runs `Cdp.liquidate` through the REAL
///         LiquidationEngine, Cdp, LiqQueue, LqProfileRegistry,
///         LiquidationEscrow and Transmuter (no stand-ins; the oracle, the
///         disco and the off sell wall are the only stubs). Each call must be
///         under the per-call line, and within 1 % of the committed snapshot
///         (`LiquidationGasSnapshot.sol`), so a later change that raises
///         liquidation gas fails the build.
contract LiquidationGasSnapshotTest is Q68E2EFixture {
    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
    }

    function _check(string memory name, uint256 gasUsed, uint256 snap) internal pure {
        console2.log(string.concat("GASSNAP|", name, "|", vm.toString(gasUsed)));
        assertLe(gasUsed, Snap.LINE, string.concat(name, ": one call over the per-call line"));
        assertLe(
            gasUsed,
            snap + snap * Snap.TOLERANCE_BPS / 10_000,
            string.concat(name, ": liquidation gas rose above the committed snapshot")
        );
    }

    /// Typical: bids at 1, 2, 3, 5, 8 %, VIRT legs at 2 and 5 %, a PHY leg at
    /// 3 %; a 179.9k CDT liquidation drains 1 and 2 % and part of 3 %.
    function test_snapshot_typical() public {
        _deployAll();
        _setupS1();
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (uint256 g, uint256 r) = _liq(pid);
        assertApproxEqRel(r, 179_920e18, 1e16);
        assertFalse(engine.hasArmedTimer(ALICE, pid), "typical must finish in one call");
        _check("typical", g, Snap.TYPICAL);
    }

    /// Multi-slot: 12 escrowed slots (0 .. 1.1 % and 2 %), 15k CDT each.
    function test_snapshot_multiSlot() public {
        _deployAll();
        for (uint256 p = 0; p < 12; ++p) _escrowBid(p, 15_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (uint256 g, uint256 r) = _liq(pid);
        assertApproxEqRel(r, 179_920e18, 1e16);
        assertFalse(engine.hasArmedTimer(ALICE, pid), "multi-slot must finish in one call");
        _check("multi_slot", g, Snap.MULTI_SLOT);
    }

    /// Both shared-principal bid kinds: three Transmuter depositors (VIRT) and
    /// three direct depositors (PHY), each with ONE principal laddered over
    /// four slots (1 .. 4 %). The fill sweeps the ladders.
    function test_snapshot_sharedPrincipal() public {
        _deployAll();
        for (uint256 j = 0; j < 3; ++j) {
            _virtLeg(_slot(100), 30_000e18, 4);
            _phyLeg(_slot(100), 30_000e18, 4);
        }
        _escrowBid(_slot(500), 900_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (uint256 g, uint256 r) = _liq(pid);
        assertGt(r, 150_000e18);
        _check("shared_principal", g, Snap.SHARED_PRINCIPAL);
    }

    /// Small full close: a 3,000 CDT debt with the 2,000 CDT minimum set. The
    /// partial target would leave less than the minimum, so the call repays all.
    function test_snapshot_smallFullClose() public {
        _deployAll();
        vm.prank(OWNER);
        engine.setLiqDebtMinimum(2_000e18);
        _escrowBid(_slot(100), 50_000e18);
        uint256 pid = _openUnderwater(4_445e18, 3_000e18, 93e16);
        (uint256 g, uint256 r) = _liq(pid);
        assertApproxEqRel(r, 3_000e18, 1e15, "the whole debt is repaid");
        _check("small_full_close", g, Snap.SMALL_FULL_CLOSE);
    }

    /// Underwater close: price 0.60 puts the position above 100 % LTV. The
    /// target is the whole debt, every unit of collateral is seized, and the
    /// shortfall is booked as bad debt.
    function test_snapshot_underwaterClose() public {
        _deployAll();
        _escrowBid(_slot(100), 900_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 60e16);
        (uint256 g, uint256 r) = _liq(pid);
        assertGt(r, 500_000e18);
        assertFalse(engine.hasArmedTimer(ALICE, pid), "an underwater close must finish in one call");
        _check("underwater_close", g, Snap.UNDERWATER_CLOSE);
    }

    /// Adversarial R55: every slot of the grid holds one escrowed bid, one VIRT
    /// leg and one PHY leg at the minimum bid. The largest call of the sequence.
    function test_snapshot_R55() public {
        _deployAll();
        _setupR55();
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (uint256 calls, uint256 maxGas,,) = _liqToEnd(pid, 80);
        assertFalse(engine.hasArmedTimer(ALICE, pid), "R55 must finish");
        console2.log("GASSNAP|r55_calls|", calls);
        _check("r55_worst_call", maxGas, Snap.R55_WORST_CALL);
    }
}
