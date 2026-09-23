// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CdpTest} from "../Cdp.t.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";

/// @title  Cdp gas — the LTV-glide crank's cost on the position paths
/// @notice MEASUREMENT ONLY. No assertions on absolute gas, deliberately: a
///         ceiling here would rot on the next unrelated change and would get
///         bumped rather than read. The numbers are printed so a reviewer can
///         diff this branch against master.
///
/// @dev    THIS FILE MUST COMPILE ON MASTER UNCHANGED. It touches nothing the
///         glide added — no `pokeLtv`, no `targetMaxLTV`, no `ltvGlideOf` —
///         so the same file can be dropped into a master worktree and run to
///         produce the baseline. It inherits `CdpTest`, whose fixture this
///         branch does not modify.
///
///         SCOPE, stated so the numbers are not over-read: `Cdp.t.sol` wires
///         a MOCK LiquidationEngine, so `liquidate` here measures the CDP-side
///         path (accrue, refresh, solvency gate, settlement bookkeeping) and
///         NOT a real engine cascade. That is the right scope for this change
///         — everything the glide added lives on the CDP side — but it is not
///         a per-liquidation production figure.
contract CdpLtvGlideGasTest is CdpTest {
    function _position() internal returns (uint256 pid) {
        pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 45e18);
    }

    function _armEngineAndSinks() internal {
        mEngine.arm(ATOM, 100);
        mReserve.setCapacity(40);
        mDisco.setCapacity(20);
        mJunior.setCapacity(20);
        mSenior.setCapacity(15);
    }

    function test_gas_Liquidate_SingleCollateral() public {
        uint256 pid = _position();
        mockOracle.setPrice(ATOM, 4e17);
        _armEngineAndSinks();

        vm.prank(LIQ);
        uint256 before = gasleft();
        cdp.liquidate(pid, ALICE);
        uint256 used = before - gasleft();
        emit log_named_uint("GAS liquidate(single collateral)", used);
    }

    function test_gas_Repay_Partial() public {
        uint256 pid = _position();

        vm.prank(ALICE);
        uint256 before = gasleft();
        cdp.repay(pid, ALICE, 5e18, ATOM);
        uint256 used = before - gasleft();
        emit log_named_uint("GAS repay(partial)", used);
    }

    function test_gas_IncreaseDebt() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18); // warm the path

        vm.prank(ALICE);
        uint256 before = gasleft();
        cdp.increaseDebt(pid, ATOM, 10e18);
        uint256 used = before - gasleft();
        emit log_named_uint("GAS increaseDebt(second)", used);
    }

    function test_gas_Deposit_ExistingPosition() public {
        uint256 pid = _position();

        vm.prank(ALICE);
        uint256 before = gasleft();
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e18));
        uint256 used = before - gasleft();
        emit log_named_uint("GAS deposit(existing position)", used);
    }

    function test_gas_ClosePosition_Partial() public {
        uint256 pid = _position();

        vm.prank(ALICE);
        uint256 before = gasleft();
        cdp.closePosition(pid, 1e17, ATOM);
        uint256 used = before - gasleft();
        emit log_named_uint("GAS closePosition(10%)", used);
    }
}
