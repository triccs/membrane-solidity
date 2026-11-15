// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {UpgradeDelay} from "../../contracts/lib/UpgradeDelay.sol";
import {IDeploymentVault} from "../../contracts/interfaces/IDeploymentVault.sol";
import {VaultLens} from "../../contracts/lens/VaultLens.sol";

/// @notice Core 4626 semantics: non-transferable shares, ledger/donation
///         inertness, buffer deploy + refill-on-withdraw, rate assurance,
///         yield history, divest layers, pause semantics, upgrade delay.
contract DeploymentVaultCoreTest is DVFixture {
    // -----------------------------------------------------------------
    // Shares: non-transferable, self-only receiver
    // -----------------------------------------------------------------

    function test_shares_nonTransferable() public {
        _deposit(vaultUsdc, ALICE, 100e18);
        vm.startPrank(ALICE);
        vm.expectRevert(DeploymentVaultBase.SharesNotTransferable.selector);
        vaultUsdc.transfer(BOB, 1);
        vm.expectRevert(DeploymentVaultBase.SharesNotTransferable.selector);
        vaultUsdc.approve(BOB, 1);
        vm.expectRevert(DeploymentVaultBase.SharesNotTransferable.selector);
        vaultUsdc.transferFrom(ALICE, BOB, 1);
        vm.stopPrank();
    }

    function test_deposit_receiverMustBeSender() public {
        vm.startPrank(ALICE);
        usdc.approve(address(vaultUsdc), 100e18);
        vm.expectRevert(DeploymentVaultBase.ReceiverMustBeSender.selector);
        vaultUsdc.deposit(100e18, BOB);
        vm.stopPrank();
    }

    function test_withdraw_ownerMustBeSender() public {
        _deposit(vaultUsdc, ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert(DeploymentVaultBase.ReceiverMustBeSender.selector);
        vaultUsdc.withdraw(1e18, BOB, ALICE);
    }

    // -----------------------------------------------------------------
    // Ledgers + buffer routing
    // -----------------------------------------------------------------

    function test_deposit_routesBufferFirstThenVenue() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        // 5% buffer target stays idle; excess deployed to the venue.
        uint256 ta = vaultUsdc.totalAssets();
        uint256 target = (ta * vaultUsdc.bufferBps()) / 10_000;
        assertApproxEqAbs(vaultUsdc.idleLedger(), target, 1e18);
        assertGt(venueUsdc.shareBal(address(vaultUsdc)), 0);
    }

    function test_donation_isInertToRateAndLedgers() public {
        _deposit(vaultUsdc, ALICE, 100e18);
        uint256 rateBefore = vaultUsdc.convertToAssets(1e18);
        uint256 idleBefore = vaultUsdc.idleLedger();
        // Donate straight to the vault.
        vm.prank(BOB);
        usdc.transfer(address(vaultUsdc), 50_000e18);
        assertEq(vaultUsdc.convertToAssets(1e18), rateBefore, "donation moved the rate");
        assertEq(vaultUsdc.idleLedger(), idleBefore, "donation entered the ledger");
    }

    function test_withdraw_paysAndRefillsBuffer() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 before = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultUsdc.withdraw(50_000e18, ALICE, ALICE);
        assertEq(usdc.balanceOf(ALICE) - before, 50_000e18);
        // Buffer refilled back toward target from the venue.
        uint256 target = (vaultUsdc.totalAssets() * vaultUsdc.bufferBps()) / 10_000;
        assertApproxEqAbs(vaultUsdc.idleLedger(), target, 2e18);
    }

    /// @notice REGRESSION (H11): a withdraw/redeem beyond the vault's REAL
    ///         liquidity (idle + CDT buffer + venue-liquid) must revert, not
    ///         burn the full shares for a silent partial payout. Pre-fix the
    ///         victim forfeited the undelivered shortfall to the pool, and it
    ///         was front-runnable (drain liquidity ahead of the victim).
    function test_withdraw_H11_RevertsBeyondRealLiquidity() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        venueUsdc.setPaused(true); // venue illiquid — only the idle buffer is withdrawable
        uint256 maxA = vaultUsdc.maxWithdraw(ALICE);
        assertLt(maxA, 100_000e18, "venue paused: maxWithdraw below full claim");

        // A request beyond real liquidity reverts (OZ ERC4626ExceededMaxWithdraw).
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                bytes4(keccak256("ERC4626ExceededMaxWithdraw(address,uint256,uint256)")),
                ALICE, maxA + 1e18, maxA
            )
        );
        vaultUsdc.withdraw(maxA + 1e18, ALICE, ALICE);

        // At the liquidity boundary it still succeeds, fully backed.
        uint256 balBefore = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultUsdc.withdraw(maxA, ALICE, ALICE);
        assertEq(usdc.balanceOf(ALICE) - balBefore, maxA, "boundary withdraw pays in full");
    }

    function test_yieldAccruesToRate_lossSocializes() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 rate0 = vaultUsdc.convertToAssets(1e18);
        // Venue yield: fund + book it.
        vm.prank(OWNER);
        usdc.mint(address(venueUsdc), 10_000e18);
        venueUsdc.accrueYield(10_000e18);
        assertGt(vaultUsdc.convertToAssets(1e18), rate0, "yield should raise the rate");
        // Venue loss.
        venueUsdc.rug(BOB, 30_000e18);
        assertLt(vaultUsdc.convertToAssets(1e18), rate0, "loss should socialize");
    }

    // -----------------------------------------------------------------
    // maxWithdraw reflects real liquidity
    // -----------------------------------------------------------------

    function test_maxWithdraw_reflectsVenueLiquidity() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 liquidBefore = vaultUsdc.maxWithdraw(ALICE);
        assertApproxEqAbs(liquidBefore, 100_000e18, 2e18);
        venueUsdc.setPaused(true);
        // Only the idle buffer remains withdrawable.
        assertApproxEqAbs(vaultUsdc.maxWithdraw(ALICE), vaultUsdc.idleLedger(), 1);
    }

    function test_gasGriefingVenue_viewsDegradeConservatively() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        venueUsdc.setGasGriefViews(true);
        // Views must not revert; venue counts as illiquid, totalAssets
        // degrades to the cached venue valuation.
        assertApproxEqAbs(vaultUsdc.maxWithdraw(ALICE), vaultUsdc.idleLedger(), 1);
        assertGt(vaultUsdc.totalAssets(), 0);
        // retrievableCdt must not revert; with no Transmuter CDT seeded and
        // no CDT buffer it correctly reports 0 (never a ban-triggering revert).
        assertEq(vaultUsdc.retrievableCdt(ALICE), 0);
    }

    // -----------------------------------------------------------------
    // Yield history
    // -----------------------------------------------------------------

    function test_crankRealizedAPR_ringAndMerge() public {
        uint256 start = block.timestamp;
        _deposit(vaultUsdc, ALICE, 100_000e18);
        vaultUsdc.crankRealizedAPR();
        uint256 c0 = vaultUsdc.checkpointCount();
        // Same rate one hour later: merges, no new slot.
        vm.warp(start + 1 hours);
        vaultUsdc.crankRealizedAPR();
        assertEq(vaultUsdc.checkpointCount(), c0, "same-rate crank must merge");
        // Yield then crank: new slot.
        vm.prank(OWNER);
        usdc.mint(address(venueUsdc), 5_000e18);
        venueUsdc.accrueYield(5_000e18);
        vm.warp(start + 2 hours);
        vaultUsdc.crankRealizedAPR();
        assertEq(vaultUsdc.checkpointCount(), c0 + 1);
        (uint256 apr, bool negative) = new VaultLens().realizedApr(address(vaultUsdc), 7 days);
        assertGt(apr, 0);
        assertFalse(negative);
    }

    function test_crankRealizedAPR_rateLimited() public {
        _deposit(vaultUsdc, ALICE, 100e18);
        vaultUsdc.crankRealizedAPR();
        vm.prank(OWNER);
        usdc.mint(address(venueUsdc), 5e18);
        venueUsdc.accrueYield(5e18);
        vm.expectRevert(
            abi.encodeWithSelector(DeploymentVaultBase.CheckpointTooSoon.selector, 0)
        );
        vaultUsdc.crankRealizedAPR();
    }

    function test_realizedApr_negativeOnLoss() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        vaultUsdc.crankRealizedAPR();
        venueUsdc.rug(BOB, 20_000e18);
        vm.warp(block.timestamp + 1 days);
        (uint256 apr, bool negative) = new VaultLens().realizedApr(address(vaultUsdc), 7 days);
        assertGt(apr, 0);
        assertTrue(negative);
    }

    // -----------------------------------------------------------------
    // Divest — owner + trigger-gated permissionless
    // -----------------------------------------------------------------

    function test_ownerDivest_pullsLiquidityAndHaltsDeploys() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        assertFalse(factory.isFactoryVault(address(adminVault)), "mutable fixture admitted");
        _deposit(adminVault, ALICE, 100_000e18);
        vm.prank(CREATOR);
        adminVault.divest();
        assertTrue(adminVault.divested());
        assertEq(venueUsdc.shareBal(address(adminVault)), 0, "venue fully exited");
        // Deposits now revert (VaultDivested) until reinvest.
        vm.startPrank(ALICE);
        usdc.approve(address(adminVault), 1e18);
        vm.expectRevert(DeploymentVaultBase.VaultDivested.selector);
        adminVault.deposit(1e18, ALICE);
        vm.stopPrank();
        // Withdrawals still work.
        vm.prank(ALICE);
        adminVault.withdraw(10_000e18, ALICE, ALICE);
        // Reinvest re-deploys.
        vm.prank(CREATOR);
        adminVault.reinvest();
        assertFalse(adminVault.divested());
    }

    function test_emergencyDivest_requiresSustainedProbeFailure() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        // Healthy venue ⇒ trigger not met.
        vm.expectRevert(DeploymentVaultBase.DivestTriggerNotMet.selector);
        vaultUsdc.emergencyDivest();
        // Venue pauses; anyone pokes the probe.
        venueUsdc.setPaused(true);
        vaultUsdc.pokeVenueProbe();
        assertGt(vaultUsdc.probeFailedSince(), 0);
        // Still inside the window.
        vm.expectRevert(DeploymentVaultBase.DivestTriggerNotMet.selector);
        vaultUsdc.emergencyDivest();
        // After 24h anyone can divest. (Venue still paused: recovers 0 to
        // idle, but deployment halts + state flips — the circuit breaker.)
        vm.warp(block.timestamp + 24 hours + 1);
        vm.prank(BOB);
        vaultUsdc.emergencyDivest();
        assertTrue(vaultUsdc.divested());
    }

    function test_pokeVenueProbe_recoveryClearsClock() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        venueUsdc.setPaused(true);
        vaultUsdc.pokeVenueProbe();
        assertGt(vaultUsdc.probeFailedSince(), 0);
        venueUsdc.setPaused(false);
        vaultUsdc.pokeVenueProbe();
        assertEq(vaultUsdc.probeFailedSince(), 0);
    }

    // -----------------------------------------------------------------
    // Pause: deposits only
    // -----------------------------------------------------------------

    function test_pause_blocksDepositsNeverWithdrawals() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        _deposit(adminVault, ALICE, 1_000e18);
        vm.prank(CREATOR);
        adminVault.setDepositsPaused(true);
        vm.startPrank(ALICE);
        usdc.approve(address(adminVault), 1e18);
        vm.expectRevert(DeploymentVaultBase.DepositsArePaused.selector);
        adminVault.deposit(1e18, ALICE);
        adminVault.withdraw(500e18, ALICE, ALICE); // never pausable
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Buffer config bounds
    // -----------------------------------------------------------------

    function test_setBufferBps_boundsAndAuth() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        vm.prank(ALICE);
        vm.expectRevert();
        adminVault.setBufferBps(1_000, 5_000);

        vm.startPrank(CREATOR);
        vm.expectRevert(
            abi.encodeWithSelector(DeploymentVaultBase.BufferOutOfBounds.selector, 100)
        );
        adminVault.setBufferBps(100, 5_000); // below 2%
        vm.expectRevert(
            abi.encodeWithSelector(DeploymentVaultBase.BufferOutOfBounds.selector, 3_000)
        );
        adminVault.setBufferBps(3_000, 5_000); // above 25%
        adminVault.setBufferBps(1_000, 5_000);
        vm.stopPrank();
        assertEq(adminVault.bufferBps(), 1_000);
    }

    // -----------------------------------------------------------------
    // Upgrade delay + renounce
    // -----------------------------------------------------------------

    function test_upgrade_requiresAnnounceAndDelay() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        DeploymentVault4626 newImpl = new DeploymentVault4626();
        // Unannounced upgrade refused.
        vm.prank(CREATOR);
        vm.expectRevert(UpgradeDelay.UpgradeNotAnnounced.selector);
        adminVault.upgradeToAndCall(address(newImpl), "");
        // Announce, still delayed.
        vm.prank(CREATOR);
        adminVault.announceUpgrade(address(newImpl));
        uint64 executableAt = adminVault.upgradeExecutableAt();
        vm.prank(CREATOR);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeDelay.UpgradeDelayNotElapsed.selector, executableAt)
        );
        adminVault.upgradeToAndCall(address(newImpl), "");
        // After the window it executes.
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(CREATOR);
        adminVault.upgradeToAndCall(address(newImpl), "");
    }

    function test_renounceUpgrade_isPermanent() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        DeploymentVault4626 newImpl = new DeploymentVault4626();
        vm.startPrank(CREATOR);
        adminVault.renounceUpgrade();
        vm.expectRevert(UpgradeDelay.UpgradesDisabled.selector);
        adminVault.announceUpgrade(address(newImpl));
        vm.stopPrank();
    }

    function test_upgrade_onlyOwner() public {
        DeploymentVault4626 adminVault =
            _createMutableVault(address(usdc), address(venueUsdc), "mutable-dvUSDC");
        DeploymentVault4626 newImpl = new DeploymentVault4626();
        vm.prank(ALICE);
        vm.expectRevert();
        adminVault.announceUpgrade(address(newImpl));
    }

    // -----------------------------------------------------------------
    // userDeposit view
    // -----------------------------------------------------------------

    function test_userDeposit_matchesClaim() public {
        uint256 shares = _deposit(vaultUsdc, ALICE, 12_345e18);
        (uint256 s, uint256 v) = new VaultLens().userDeposit(address(vaultUsdc), ALICE);
        assertEq(s, shares);
        assertApproxEqAbs(v, 12_345e18, 1e15);
    }

    // -----------------------------------------------------------------
    // VaultLens (wave-1 lens extraction; docs/LENS-MIGRATION-MAP.md).
    // Parity vs the retired on-vault views was proven in the pre-removal
    // commit; these assert the lens against independent ground truth.
    // -----------------------------------------------------------------

    function test_lens_realizedAprAndUserDeposit() public {
        VaultLens lens = new VaultLens();

        // Empty ring reads (0, false).
        (uint256 la, bool ln) = lens.realizedApr(address(vaultUsdc), 7 days);
        assertEq(la, 0, "empty ring: zero apr");
        assertFalse(ln, "empty ring: not negative");

        // Positive-yield path (mirrors test_crankRealizedAPR_ringAndMerge).
        uint256 start = block.timestamp;
        _deposit(vaultUsdc, ALICE, 100_000e18);
        vaultUsdc.crankRealizedAPR();
        vm.prank(OWNER);
        usdc.mint(address(venueUsdc), 5_000e18);
        venueUsdc.accrueYield(5_000e18);
        vm.warp(start + 2 hours);
        vaultUsdc.crankRealizedAPR();
        (la, ln) = lens.realizedApr(address(vaultUsdc), 7 days);
        assertGt(la, 0, "yield produced an apr");
        assertFalse(ln, "yield reads positive");

        // Loss path (mirrors test_realizedApr_negativeOnLoss).
        venueUsdc.rug(BOB, 20_000e18);
        vm.warp(block.timestamp + 1 days);
        (la, ln) = lens.realizedApr(address(vaultUsdc), 7 days);
        assertGt(la, 0, "loss produced an apr magnitude");
        assertTrue(ln, "loss reads negative");

        // userDeposit == balanceOf + convertToAssets, exactly.
        (uint256 s1, uint256 v1) = lens.userDeposit(address(vaultUsdc), ALICE);
        assertEq(s1, vaultUsdc.balanceOf(ALICE), "shares == balanceOf");
        assertEq(v1, vaultUsdc.convertToAssets(s1), "value == convertToAssets");
    }
}
