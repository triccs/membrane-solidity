// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CarryE1RealCdpExitGapTest} from "../CarryE1RealCdpExitGap.t.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorRateIndex} from "../../contracts/CuratorRateIndex.sol";
import {CuratorCarryLedger} from "../../contracts/vaults/CuratorCarryLedger.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

/// @notice Modern R15: curator-controlled NAV and borrower capital exits must
///         not shrink the authenticated observed-rate exposure denominator.
/// @dev The inherited fixture makes a real CDP draw through the real allocator
///      and Transmuter. Only the external yield venue is a test double.
///      Run with --match-test test_R15 to exclude inherited E1 characterizations.
contract R15ObservedExposureTest is CarryE1RealCdpExitGapTest {
    uint256 internal constant R15_CAP = 1e17;
    uint256 internal constant R15_YIELD = 1e17;
    uint256 internal constant R15_REALIZATION = 25e18;
    uint256 internal constant R15_SEED = 1e6;

    struct Published {
        uint256 cap;
        uint256 rawRate;
        uint256 rate;
        uint64 asOf;
        uint64 windowStart;
        uint256 funded;
        uint256 exposureSeconds;
    }

    MockExternalVenue internal r15Venue;
    DeploymentVault4626 internal r15YieldChild;
    DeploymentVault4626 internal r15FlatChild;
    CuratorCarryLedger internal r15Ledger;

    function test_R15_VenueMarkdownCannotInflatePositiveObservedRate() public {
        Published memory before_ = _r15PreparePositiveObservation();
        uint256 timestamp = block.timestamp;
        uint256 assetsBefore = vault.totalAssets();
        uint256 aumBefore = registry.trackedAum(address(vault));
        uint256 bandBefore = registry.bucketOf(address(vault));
        uint256 lotsBefore = r15Ledger.rawObservationLotCount();

        // Change only the curator-chosen venue's reported redemption value.
        // No paid receipt, draw retirement, user exit, or time advance occurs.
        r15Venue.setPreviewLieBps(1);
        assertLt(vault.totalAssets(), assetsBefore / 2, "markdown stimulus changed vault NAV");
        _r15Refresh();
        Published memory after_ = _r15Published();

        assertEq(block.timestamp, timestamp, "no rate-window aging control");
        assertEq(registry.trackedAum(address(vault)), aumBefore, "NAV cannot rewrite tracked inflow");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "real draw remains exposed");
        assertEq(r15Ledger.rawObservationLotCount(), lotsBefore, "mark generated no receipt");
        _r15AssertUnchangedPublication(before_, after_);
        assertEq(registry.bucketOf(address(vault)), bandBefore, "mark cannot buy a higher rung");
        assertEq(registry.totalPayments(address(vault)), 0, "no wallet-payment stimulus");
    }

    function test_R15_PartialExitCannotShrinkPositiveObservedRateDenominator() public {
        Published memory before_ = _r15PreparePositiveObservation();
        uint256 timestamp = block.timestamp;
        uint256 sharesBefore = vault.balanceOf(ALICE);
        uint256 aumBefore = registry.trackedAum(address(vault));
        uint256 principalBefore = allocator.principalOf(ALICE, address(vault));
        uint256 pairedBefore = usdc.balanceOf(ALICE);
        uint256 lotsBefore = r15Ledger.rawObservationLotCount();
        uint256 flatSharesBefore = r15FlatChild.balanceOf(address(vault));
        uint256 yieldSharesBefore = r15YieldChild.balanceOf(address(vault));

        // The first withdrawal venue holds recovered principal at par. Its
        // real payout authenticates an exit, without realizing another gain.
        vm.prank(ALICE);
        vault.withdraw(10e18, ALICE, ALICE);
        assertEq(usdc.balanceOf(ALICE) - pairedBefore, 10e18, "actual exit paid");
        assertLt(vault.balanceOf(ALICE), sharesBefore, "exit burned borrower shares");
        assertLt(registry.trackedAum(address(vault)), aumBefore, "capital really exited");
        assertLt(allocator.principalOf(ALICE, address(vault)), principalBefore, "principal really exited");
        assertLt(r15FlatChild.balanceOf(address(vault)), flatSharesBefore, "exit burned flat venue claims");
        assertEq(r15YieldChild.balanceOf(address(vault)), yieldSharesBefore, "exit touched no yield venue");
        assertEq(r15Ledger.rawObservationLotCount(), lotsBefore, "principal exit fabricated no yield");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "ordinary exit retains live debt exposure");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "Registry follows real exposure");

        _r15Refresh();
        assertEq(block.timestamp, timestamp, "no rate-window aging control");
        _r15AssertUnchangedPublication(before_, _r15Published());
        assertEq(registry.totalPayments(address(vault)), 0, "no wallet-payment stimulus");
    }

    /// @notice Preserve the historical full-exit/AUM-zero boundary while the
    ///         real CDP debt and Transmuter exposure remain live (E1 gap).
    function test_R15_FullExitCannotZeroPositiveObservedRateDenominator() public {
        Published memory before_ = _r15PreparePositiveObservation(true);
        uint256 timestamp = block.timestamp;
        uint256 shares = vault.balanceOf(ALICE);
        uint256 expectedPaid = vault.previewRedeem(shares);
        uint256 pairedBefore = usdc.balanceOf(ALICE);
        uint256 lotsBefore = r15Ledger.rawObservationLotCount();
        uint256 flatValueBefore = r15FlatChild.convertToAssets(r15FlatChild.balanceOf(address(vault)));
        uint256 cvPairedBefore = usdc.balanceOf(address(vault));
        uint256 cvIdleBefore = vault.idleLedger();
        assertEq(vault.curatorFeeWad(), 0, "fixture declares no curator fee");
        assertEq(vault.owedProtocol(), 0, "no recognized protocol liability before exit");
        assertEq(vault.owedCurator(), 0, "no unfunded curator liability before exit");
        assertEq(vault.feeBufferLedger(), 0, "no funded fee reserve before exit");
        assertGt(expectedPaid, BORROW, "full exit includes authenticated recovered gain");
        assertEq(
            r15YieldChild.convertToAssets(r15YieldChild.balanceOf(address(vault))),
            0,
            "all remaining redeemable capital moved to flat child"
        );

        vm.prank(ALICE);
        uint256 paid = vault.redeem(shares, ALICE, ALICE);
        assertEq(paid, expectedPaid, "full exit honors exact share conversion");
        assertEq(usdc.balanceOf(ALICE) - pairedBefore, paid, "full exit physically paid");
        // Final-supply redeem retires all children before its terminal quote.
        // Virtual-share rounding residue therefore remains in the CV itself.
        assertEq(r15FlatChild.balanceOf(address(vault)), 0, "full exit retires flat child shares");
        assertEq(r15YieldChild.balanceOf(address(vault)), 0, "full exit retires worthless yield child shares");
        (,, uint256 flatBasisAfter) = r15Ledger.venueState(address(r15FlatChild));
        (,, uint256 yieldBasisAfter) = r15Ledger.venueState(address(r15YieldChild));
        assertEq(flatBasisAfter, 0, "full exit retires flat venue principal");
        assertEq(yieldBasisAfter, 0, "full exit retires yield venue principal");
        assertEq(
            usdc.balanceOf(address(vault)),
            cvPairedBefore + flatValueBefore - paid,
            "physical CV residue equals retired child backing less exact payout"
        );
        assertEq(
            vault.idleLedger(), cvIdleBefore + flatValueBefore - paid, "virtual-share residue remains in CV idle ledger"
        );
        assertEq(vault.owedProtocol(), 0, "exit creates no protocol liability");
        assertEq(vault.owedCurator(), 0, "exit creates no unfunded curator liability");
        assertEq(vault.feeBufferLedger(), 0, "exit creates no funded fee reserve");
        assertEq(vault.balanceOf(ALICE), 0, "full exit burns all borrower shares");
        assertEq(allocator.shareOf(ALICE, address(vault)), 0, "full exit clears allocator shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), 0, "full exit clears principal");
        assertEq(registry.trackedAum(address(vault)), 0, "historical zero-AUM boundary reached");
        assertEq(r15Ledger.rawObservationLotCount(), lotsBefore, "full principal exit fabricates no yield");
        // Current E1 characterization: an ordinary exit does not repay the
        // still-live CDP draw. This assertion does not endorse that gap.
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "live debt exposure survives ordinary exit");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "zero capital does not zero live exposure");

        _r15Refresh();
        assertEq(block.timestamp, timestamp, "no rate-window aging control");
        _r15AssertUnchangedPublication(before_, _r15Published());
        assertEq(registry.totalPayments(address(vault)), 0, "no wallet-payment stimulus");
    }

    function _r15PreparePositiveObservation() internal returns (Published memory p) {
        return _r15PreparePositiveObservation(false);
    }

    function _r15PreparePositiveObservation(bool realizeAll) internal returns (Published memory p) {
        assertEq(usdc.decimals(), 18, "fixture native paired units are WAD");
        assertEq(vault.withdrawQueueLength(), 0, "E1 setup has no existing venue");
        DeploymentVaultFactory dvFactory = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(usdc), address(transmuter), address(engine), address(cdp), address(0x50AA)
        );
        DeploymentVault4626 implementation = new DeploymentVault4626();
        vm.startPrank(OWNER);
        dvFactory.registerImplementation(bytes32("r15-4626"), address(implementation));
        usdc.mint(OWNER, 2 * R15_SEED);
        usdc.approve(address(dvFactory), 2 * R15_SEED);
        vm.stopPrank();
        r15Venue = new MockExternalVenue(IERC20(address(usdc)));
        MockExternalVenue flatVenue = new MockExternalVenue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        r15YieldChild = DeploymentVault4626(
            dvFactory.createVault(
                bytes32("r15-4626"), address(usdc), "R15 yield", "r15y", abi.encode(address(r15Venue)), R15_SEED
            )
        );
        r15FlatChild = DeploymentVault4626(
            dvFactory.createVault(
                bytes32("r15-4626"), address(usdc), "R15 flat", "r15f", abi.encode(address(flatVenue)), R15_SEED
            )
        );
        vm.stopPrank();
        assertEq(r15YieldChild.owner(), address(0), "real child owner renounced");
        assertTrue(dvFactory.isFactoryVault(address(r15YieldChild)), "real child provenance");

        vm.startPrank(CURATOR);
        vault.submitCap(address(r15YieldChild), BORROW * 2);
        vault.submitCap(address(r15FlatChild), BORROW * 2);
        vault.declareProtocolRate(R15_CAP);
        vm.stopPrank();
        vm.warp(block.timestamp + 7 days);
        vault.acceptCap(address(r15YieldChild));
        vault.acceptCap(address(r15FlatChild));
        assertEq(vault.withdrawQueueLength(), 2, "exactly the two real children admitted");
        assertEq(vault.withdrawQueue(0), address(r15YieldChild), "yield child appended first");
        assertEq(vault.withdrawQueue(1), address(r15FlatChild), "flat child appended second");
        registry.applyPendingRate(address(vault));
        assertEq(registry.declaredRate(address(vault)), R15_CAP, "noticed cap active before draw");
        address[] memory queue = new address[](1);
        queue[0] = address(r15YieldChild);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);
        uint256[] memory order = new uint256[](2);
        order[0] = 1;
        order[1] = 0;
        vm.prank(CURATOR);
        vault.updateWithdrawQueue(order);

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));
        assertEq(cdp.positionDebt(pid), BORROW, "real debt booked");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "real draw exposure");
        assertEq(registry.trackedAum(address(vault)), BORROW, "real tracked capital");
        assertEq(vault.idleLedger(), 0, "real paired draw supplied");
        r15Ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));
        assertEq(r15Ledger.rawObservationLotCount(), 0, "no synthetic observed lots");
        vm.warp(block.timestamp + 14 days);
        vm.prank(OWNER);
        usdc.mint(address(r15Venue), R15_YIELD);
        r15Venue.accrueYield(R15_YIELD);

        // Authenticate either the original partial realization or all
        // redeemable source capital. Full mode resupplies the measured idle
        // payout, so wrapper rounding cannot make reallocation non-net-zero.
        CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
        moves[0] = CuratorVault.Reallocation(
            address(r15YieldChild),
            realizeAll ? 0 : r15YieldChild.convertToAssets(r15YieldChild.balanceOf(address(vault))) - R15_REALIZATION
        );
        moves[1] = CuratorVault.Reallocation(address(r15FlatChild), realizeAll ? type(uint256).max : R15_REALIZATION);
        uint256 flatBackingBefore = usdc.balanceOf(address(flatVenue)) + usdc.balanceOf(address(r15FlatChild));
        vm.prank(CURATOR);
        vault.reallocate(moves);
        uint256 recovered =
            usdc.balanceOf(address(flatVenue)) + usdc.balanceOf(address(r15FlatChild)) - flatBackingBefore;
        if (realizeAll) {
            assertGt(recovered, BORROW, "all principal plus actual recovered gain resupplied");
            assertEq(
                r15YieldChild.convertToAssets(r15YieldChild.balanceOf(address(vault))),
                0,
                "yield child retains no redeemable capital"
            );
        } else {
            assertEq(recovered, R15_REALIZATION, "real recovered payout resupplied including child idle buffer");
        }
        assertEq(r15Ledger.rawObservationLotCount(), 1, "one authenticated realized-gain receipt");
        assertGt(r15Ledger.rawObservationLotAt(0).amountNative, 0, "nonzero realized yield");
        _r15Refresh();
        p = _r15Published();
        assertEq(p.exposureSeconds, BORROW * 14 days, "real draw-time denominator");
        assertGt(p.funded, 0, "nonzero authenticated performance");
        assertGt(p.rate, 1e15, "positive rate occupies nonzero band");
        assertLt(p.rate, R15_CAP, "obligation cap does not mask denominator changes");
        assertEq(p.cap, R15_CAP, "published cap is active declaration");
        assertEq(p.rawRate, p.rate, "raw observed rate remains uncapped");
        assertEq(
            p.rate,
            Math.mulDiv(p.funded, 365 days * 1e18, p.exposureSeconds),
            "rate uses authenticated receipts over exposure-time"
        );
        assertEq(registry.ordinaryRate(address(vault)), p.rate, "published ordinary authority");
        assertEq(registry.phiRankRate(address(vault)), 0, "no phi override");
        CuratorRateIndex index = CuratorRateIndex(registry.rateIndex());
        assertLt(registry.bucketOf(address(vault)), index.MAX_BAND_INDEX(), "not saturated at top band");
        assertEq(registry.effectiveRate(address(vault)), p.rate, "effective rank is observed performance");
    }

    function _r15Refresh() internal {
        bool done = registry.beginRateRefresh(address(vault));
        for (uint256 i; !done && i < 4; ++i) {
            (done,) = registry.continueRateRefresh(address(vault), 32);
        }
        assertTrue(done, "bounded refresh published completely");
    }

    function _r15Published() internal view returns (Published memory p) {
        (,, p.cap, p.rawRate, p.rate,, p.asOf, p.windowStart, p.funded, p.exposureSeconds) =
            CuratorRateIndex(registry.rateIndex()).publishedRateState(address(vault));
    }

    function _r15AssertUnchangedPublication(Published memory before_, Published memory after_) internal view {
        assertEq(after_.asOf, before_.asOf, "same measurement instant");
        assertEq(after_.windowStart, before_.windowStart, "same observation window");
        assertEq(after_.funded, before_.funded, "no fabricated funded performance");
        assertEq(after_.exposureSeconds, before_.exposureSeconds, "denominator independent of NAV and exited capital");
        assertEq(after_.rawRate, before_.rawRate, "no raw-rate inflation");
        assertEq(after_.rate, before_.rate, "no capped-rate masking");
        assertEq(registry.ordinaryRate(address(vault)), before_.rate, "ordinary rate stable");
        assertEq(registry.phiRankRate(address(vault)), 0, "no phi override");
    }
}
