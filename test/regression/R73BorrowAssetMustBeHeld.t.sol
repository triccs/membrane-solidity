// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {AutonomousCollateralWiringFixture} from "../AutonomousCollateralWiring.t.sol";

/// @title  R73_BorrowAssetMustBeHeld
/// @notice INSTANCE REGRESSION for board defect R73 (Q82 sweep, 2026-11-13).
///
///         The defect: `Cdp.increaseDebt(positionId, borrowAsset, amount)` took
///         the borrow asset from the caller and never checked that the position
///         holds it. The onboarding-window borrow cap
///         (`Collateral.requireBorrowAllowed`) and the per-asset debt ledger
///         (`totalBorrowedAgainstAsset`, `supplyCaps[].debt_total`) followed
///         that name. `Cdp.repay(..., borrowAsset)` then subtracted from
///         whatever ledger the caller named, so a repayment could leave debt
///         on a ledger for ever.
///
///         The fix (Cdp.sol `_increaseDebt` STEP 2 and `repay` STEP 4):
///           1. a borrow reverts `BorrowAssetNotHeld` unless the position
///              holds a non-zero amount of the named asset;
///           2. a repayment reduces the ledger of the position's STORED borrow
///              asset, the same key every liquidation path already uses. The
///              caller's name is not read.
///
///         This file started as the Q82 probe
///         (`test_Q82_BorrowCapChecksCallerNamedAsset`, board inbox patch).
///         The probe's R57/R70 half is covered by
///         `test/regression/R57DiscoSlotSetsLtv.t.sol`.
///
///         Real Cdp, Collateral, LtvDisco, Transmuter, Debt (the
///         `AutonomousCollateralWiringFixture`). The only double is the price
///         source. Every assertion is a ledger or token-balance delta.
///
///         NOT CLOSED HERE (reported on the board, needs an owner decision):
///         a position that holds asset A and one wei of asset B may still
///         name B. The cap of A is then not applied. Closing that needs the
///         debt to be attributed by collateral value, as Rust does.
contract R73BorrowAssetMustBeHeldTest is AutonomousCollateralWiringFixture {
    MembraneToken internal bAsset;
    bytes32 internal bDenom;

    function setUp() public override {
        super.setUp();
        // A second autonomous asset B. A (`newDenom`) and B are both inside
        // their onboarding window.
        bAsset = new MembraneToken("B Asset", "BBB", OWNER);
        bDenom = bytes32(uint256(uint160(address(bAsset))));
        oracle.setPrice(bDenom, 1e18);
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(bDenom);
        assertTrue(collateral.isAssetInOnboarding(newDenom), "A in window");
        assertTrue(collateral.isAssetInOnboarding(bDenom), "B in window");
    }

    /// @dev N10 direction: the attacker wants `totalBorrowedAgainstAsset[A]`
    ///      to stay LOW (so the cap of A never binds) and is content to push
    ///      `[B]` UP. Both ledgers and the minted CDT are asserted unchanged.
    function test_R73_BorrowNamingAnAssetThePositionDoesNotHold_Reverts() public {
        // Alice deposits only A. A has no tranche stake: its cap is zero.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));

        // Control: naming A is stopped by the cap of A.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, newDenom, 10e18);

        // Anyone seeds the junior tranche of B. The position holds zero B.
        _seedJuniorTranche(bDenom, 100e18);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 supplyBefore = cdt.totalSupply();

        // The same borrow against the same A collateral, naming B.
        vm.prank(ALICE);
        // By signature, so this file also compiles against the pre-fix Cdp.
        vm.expectRevert(abi.encodeWithSignature("BorrowAssetNotHeld(uint256,bytes32)", pid, bDenom));
        cdp.increaseDebt(pid, bDenom, 10e18);

        assertEq(cdt.balanceOf(ALICE), cdtBefore, "no CDT reached the borrower");
        assertEq(cdt.totalSupply(), supplyBefore, "no CDT was minted");
        assertEq(cdp.positionDebt(pid), 0, "no debt on the position");
        assertEq(cdp.totalBorrowedAgainstAsset(bDenom), 0, "ledger of B untouched");
        assertEq(cdp.totalBorrowedAgainstAsset(newDenom), 0, "ledger of A untouched");
    }

    /// @dev Positive control: the check must not stop an ordinary borrow.
    function test_R73_BorrowNamingAHeldAsset_StillMints() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));
        _seedJuniorTranche(newDenom, 100e18);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, newDenom, 10e18);

        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 10e18, "borrower received the CDT");
        assertEq(cdp.totalBorrowedAgainstAsset(newDenom), 10e18, "ledger of A carries the debt");
    }

    /// @dev N10 direction: a ledger that never falls keeps the cap of A
    ///      consumed for ever (grief), and a ledger that falls for an asset
    ///      the debt was never on frees cap that is still in use (bypass).
    ///      Both sides are asserted.
    function test_R73_RepayNamingAnotherAsset_ReducesThePositionsOwnLedger() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));
        _seedJuniorTranche(newDenom, 100e18);
        _seedJuniorTranche(bDenom, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, newDenom, 10e18);

        // Another borrower puts real debt on the ledger of B.
        address carol = address(0xCA201);
        vm.startPrank(OWNER);
        bAsset.grantRole(bAsset.MINTER_ROLE(), OWNER);
        bAsset.mint(carol, 100e18);
        vm.stopPrank();
        vm.startPrank(carol);
        bAsset.approve(address(cdp), type(uint256).max);
        uint256 carolPid = cdp.deposit(0, carol, _funds(bDenom, 100e18));
        cdp.increaseDebt(carolPid, bDenom, 10e18);
        vm.stopPrank();

        assertEq(cdp.totalBorrowedAgainstAsset(newDenom), 10e18, "A before");
        assertEq(cdp.totalBorrowedAgainstAsset(bDenom), 10e18, "B before");

        // Alice repays in full and names B.
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.startPrank(ALICE);
        cdt.approve(address(cdp), type(uint256).max);
        cdp.repay(pid, ALICE, 10e18, bDenom);
        vm.stopPrank();

        assertEq(cdtBefore - cdt.balanceOf(ALICE), 10e18, "Alice paid the principal");
        assertEq(cdp.positionDebt(pid), 0, "Alice's debt is repaid");
        assertEq(cdp.totalBorrowedAgainstAsset(newDenom), 0, "no phantom debt stays on A");
        assertEq(cdp.totalBorrowedAgainstAsset(bDenom), 10e18, "Carol's debt on B is still counted");
    }
}
