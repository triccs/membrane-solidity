// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";

/// @notice retrievableCdt semantics + repayUserDebt recall path, including
///         the USDC-vault Transmuter conversion (real Transmuter) and the
///         150k/500k gas-envelope pins against a gas-maximal venue.
contract DeploymentVaultRecallTest is DVFixture {
    // -----------------------------------------------------------------
    // retrievableCdt — CDT vault
    // -----------------------------------------------------------------

    function test_retrievable_cdtVault_minOfClaimAndLiquidity() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        // Full claim is liquid (idle + venue).
        assertApproxEqAbs(vaultCdt.retrievableCdt(ALICE), 100_000e18, 2e18);
        // Venue pauses: only the idle buffer remains.
        venueCdt.setPaused(true);
        assertApproxEqAbs(vaultCdt.retrievableCdt(ALICE), vaultCdt.idleLedger(), 1);
    }

    function test_retrievable_neverExceedsUserClaim() public {
        _deposit(vaultCdt, ALICE, 1_000e18);
        _deposit(vaultCdt, BOB, 99_000e18);
        // ALICE's retrievable is capped at HER claim even though the pool
        // holds far more liquidity.
        assertApproxEqAbs(vaultCdt.retrievableCdt(ALICE), 1_000e18, 1e18);
    }

    // -----------------------------------------------------------------
    // retrievableCdt — USDC vault (Transmuter-capped)
    // -----------------------------------------------------------------

    function test_retrievable_usdcVault_capsAtTransmuterLiquidity() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        // No CDT in the Transmuter yet → nothing convertible.
        assertEq(vaultUsdc.retrievableCdt(ALICE), 0);
        // Seed 30k CDT of tranche capital (swap inventory post-P-19). The
        // USDC LP floor also gates: it needs cumulative paired deposits,
        // which the vault's own conversions haven't made yet — so seed a
        // paired LP deposit too.
        _seedTransmuterCdt(30_000e18);
        _seedTransmuterPaired(50_000e18);
        uint256 r = vaultUsdc.retrievableCdt(ALICE);
        // Capped at transmuter instant CDT (30k), net of the MAX_USAGE_FEE
        // haircut on the converted leg — never above it, never zero.
        assertGt(r, 0);
        assertLe(r, 30_000e18);
    }

    function test_retrievable_usdcVault_respectsLpFloor() public {
        _deposit(vaultUsdc, ALICE, 100_000e18);
        _seedTransmuterCdt(200_000e18); // plenty of CDT
        _seedTransmuterPaired(10_000e18); // but tiny LP floor room
        uint256 r = vaultUsdc.retrievableCdt(ALICE);
        // Convertible USDC is LP-floor-bound (≈10k) minus fee haircut.
        assertLe(r, 10_000e18);
        assertGt(r, 8_000e18);
    }

    function _seedTransmuterPaired(uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = amount;
        vm.startPrank(BOB);
        usdc.approve(address(transmuter), amount);
        transmuter.enterVault(BOB, 0, amount, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // repayUserDebt — auth + happy paths
    // -----------------------------------------------------------------

    function test_repay_onlyLiquidationEngine() public {
        vm.prank(ALICE);
        vm.expectRevert(DeploymentVaultBase.NotLiquidationEngine.selector);
        vaultCdt.repayUserDebt(ALICE, 1e18);
    }

    function test_repay_cdtVault_fullRecall_deliversToLE() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        uint256 preLE = cdt.balanceOf(LE);
        uint256 r = vaultCdt.retrievableCdt(ALICE);
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, 60_000e18);
        // Balance-delta on the LE side is the canonical measure.
        assertEq(cdt.balanceOf(LE) - preLE, sent);
        assertGt(sent, 59_000e18);
        assertLe(sent, r);
        // ALICE's shares shrank for exactly the value delivered.
        assertApproxEqRel(
            vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE)), 100_000e18 - sent, 1e15
        );
    }

    function test_repay_cappedAtUserClaim_neverTouchesOthers() public {
        _deposit(vaultCdt, ALICE, 10_000e18);
        _deposit(vaultCdt, BOB, 90_000e18);
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, type(uint128).max);
        assertLe(sent, 10_001e18, "recall breached ALICE's claim");
        // BOB's claim is untouched.
        assertApproxEqRel(vaultCdt.convertToAssets(vaultCdt.balanceOf(BOB)), 90_000e18, 1e15);
    }

    struct RecallConversionBefore {
        uint256 leCdt;
        uint256 tmCdt;
        uint256 tmPaired;
        uint256 vaultCdt;
        uint256 vaultPaired;
        uint256 venuePaired;
        uint256 idle;
        uint256 assets;
        uint256 feePot;
        uint256 swapped;
        uint256 principal;
    }

    function test_repay_usdcVault_convertsThroughTransmuter() public {
        _seedTransmuterCdt(200_000e18);
        _seedTransmuterPaired(200_000e18);
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 r = vaultUsdc.retrievableCdt(ALICE);
        assertGt(r, 0);
        assertEq(vaultUsdc.cdtBufferLedger(), 0, "fixture has no preconverted CDT buffer");
        {
            // The quote uses the existing conservative 5% MAX_USAGE_FEE,
            // independently of the five-basis-point fee on the actual swap.
            uint256 liquid = vaultUsdc.idleLedger() + venueUsdc.maxWithdraw(address(vaultUsdc));
            uint256 room = transmuter.cumulativePairedDeposited() - transmuter.cumulativePairedSwappedIn();
            uint256 convertible = liquid < room ? liquid : room;
            uint256 quote = convertible - convertible / 20;
            uint256 available = cdt.balanceOf(address(transmuter)) - transmuter.seniorRefillEscrow();
            if (quote > available) quote = available;
            uint256 claim = vaultUsdc.convertToAssets(vaultUsdc.balanceOf(ALICE));
            if (quote > claim) quote = claim;
            assertEq(r, quote, "request follows conservative quote capped by user claim");
            assertGe(liquid, r, "healthy venue can supply the full native request");
        }
        RecallConversionBefore memory pre = RecallConversionBefore({
            leCdt: cdt.balanceOf(LE), tmCdt: cdt.balanceOf(address(transmuter)),
            tmPaired: usdc.balanceOf(address(transmuter)), vaultCdt: cdt.balanceOf(address(vaultUsdc)),
            vaultPaired: usdc.balanceOf(address(vaultUsdc)), venuePaired: usdc.balanceOf(address(venueUsdc)),
            idle: vaultUsdc.idleLedger(), assets: vaultUsdc.totalAssets(),
            feePot: transmuter.pendingPairedRevenue(), swapped: transmuter.cumulativePairedSwappedIn(),
            principal: vaultUsdc.depositPrincipal(ALICE)
        });
        // This implementation gathers the request itself, without grossing up
        // for fees. With no CDT buffer, all gathered native units are swapped.
        uint256 expectedFee = r / 2000;
        uint256 expectedOutput = r - expectedFee; // paired token has 18 decimals
        vm.prank(LE);
        uint256 sent = vaultUsdc.repayUserDebt(ALICE, r);
        assertEq(cdt.balanceOf(LE) - pre.leCdt, sent);
        assertEq(sent, expectedOutput, "LE receives the full actual swap output");
        assertEq(pre.tmCdt - cdt.balanceOf(address(transmuter)), expectedOutput);
        assertEq(usdc.balanceOf(address(transmuter)) - pre.tmPaired, r, "actual native pull");
        assertEq(transmuter.pendingPairedRevenue() - pre.feePot, expectedFee, "native five-basis-point fee");
        assertEq(transmuter.undistributedFees(), 0);
        assertEq(transmuter.cumulativePairedSwappedIn() - pre.swapped, expectedOutput, "net native floor consumption");
        uint256 venueDelivered = pre.venuePaired - usdc.balanceOf(address(venueUsdc));
        assertEq(pre.vaultPaired + venueDelivered - usdc.balanceOf(address(vaultUsdc)), r, "vault paid actual gathered native amount");
        assertEq(vaultUsdc.idleLedger(), pre.idle + venueDelivered - r);
        assertEq(cdt.balanceOf(address(vaultUsdc)), pre.vaultCdt, "no excess CDT retained by this implementation");
        assertEq(vaultUsdc.cdtBufferLedger(), 0, "recall does not create a CDT buffer");
        assertEq(vaultUsdc.totalAssets(), pre.assets - r, "fee is included in consumed position value");
        assertEq(vaultUsdc.depositPrincipal(ALICE), pre.principal - r, "principal decreases by gross value spent");
        // Preserve the original liveness protection alongside the exact checks.
        assertGt(sent, (r * 9) / 10);
        // No DEX involved. DVFixture uses an EOA-pranked LE/CDP and a
        // MockCollateral gate; this pins real DV/TM conversion, not liquidation.
    }

    function test_repay_zeroRetrievable_returnsZeroNotRevert() public {
        // USDC vault with zero Transmuter liquidity: retrievable == 0 and
        // the LE (which only calls after retrievable > 0) would skip. If
        // called anyway, the vault returns 0 WITHOUT reverting.
        _deposit(vaultUsdc, ALICE, 1_000e18);
        vm.prank(LE);
        uint256 sent = vaultUsdc.repayUserDebt(ALICE, 1_000e18);
        assertEq(sent, 0);
    }

    function test_repay_venueBricked_servesBufferOnly() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        uint256 idle = vaultCdt.idleLedger();
        venueCdt.setPaused(true); // maxWithdraw → 0, withdraw reverts
        uint256 r = vaultCdt.retrievableCdt(ALICE);
        assertApproxEqAbs(r, idle, 1);
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, 100_000e18);
        assertApproxEqAbs(sent, idle, 1);
    }

    function test_repay_retrievableConsistentWithDelivery() public {
        // The same-tx guarantee the LE relies on: what retrievableCdt
        // reports is deliverable in the same transaction.
        _deposit(vaultCdt, ALICE, 50_000e18);
        uint256 r = vaultCdt.retrievableCdt(ALICE);
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, r);
        assertGe(sent + 2, r, "reported retrievable was not deliverable");
    }

    function test_repay_recordsProbeFailureOnVenueWithdrawFailure() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        // Venue accepts views but the withdraw delivers zero (silent brick):
        venueCdt.setDeliverBps(0);
        vm.prank(LE);
        vaultCdt.repayUserDebt(ALICE, 100_000e18);
        // Silent-underdelivery is visible to the health probe via poke.
        // (Direct failure recording happens on revert; zero-delivery is
        // caught by the maxWithdraw==0-while-position>0 probe once the
        // venue's book runs dry — here we just assert no ledger corruption.)
        assertLe(
            vaultCdt.idleLedger() + vaultCdt.cdtBufferLedger(),
            cdt.balanceOf(address(vaultCdt))
        );
    }

    // -----------------------------------------------------------------
    // Gas pins — the 150k / 500k envelopes (§11.8.2 / §11.8.3)
    // -----------------------------------------------------------------

    function test_Gas_RetrievableCdt_WorstCase() public {
        _seedTransmuterCdt(200_000e18);
        _seedTransmuterPaired(200_000e18);
        _deposit(vaultUsdc, ALICE, 100_000e18);
        venueUsdc.setGasGriefViews(true); // worst case: griefing venue views
        uint256 g0 = gasleft();
        vaultUsdc.retrievableCdt(ALICE);
        uint256 used = g0 - gasleft();
        assertLt(used, 150_000, "retrievableCdt exceeds Cdp.VENUE_VIEW_GAS_LIMIT");
    }

    function test_Gas_RepayUserDebt_WorstCase() public {
        // Gas pin is production-codegen-specific: `forge coverage --ir-minimum`
        // (optimizer off + instrumentation) measures ~510k against the 500k
        // Cdp.VENUE_CALL_GAS_LIMIT pin. Skip under the coverage run (COVERAGE
        // exported by scripts/coverage.sh + the foundry.yml coverage step);
        // the pin stays enforced in the plain `forge test` job.
        if (vm.envOr("COVERAGE", false)) return;
        _seedTransmuterCdt(200_000e18);
        _seedTransmuterPaired(200_000e18);
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 r = vaultUsdc.retrievableCdt(ALICE);
        vm.prank(LE);
        uint256 g0 = gasleft();
        vaultUsdc.repayUserDebt(ALICE, r);
        uint256 used = g0 - gasleft();
        assertLt(used, 500_000, "repayUserDebt exceeds Cdp.VENUE_CALL_GAS_LIMIT");
    }

    // -----------------------------------------------------------------
    // Read-only reentrancy: retrievableCdt returns 0 while entered
    // -----------------------------------------------------------------

    function test_retrievable_returnsZeroWhileEntered() public {
        _deposit(vaultCdt, ALICE, 10_000e18);
        // The venue re-enters retrievableCdt during a withdraw; the probe
        // must see 0 (the LE's skip path), not a mid-flight value.
        venueCdt.setReenter(
            MockExternalVenue.ReenterOn.Withdraw,
            address(vaultCdt),
            abi.encodeWithSelector(vaultCdt.retrievableCdt.selector, ALICE)
        );
        vm.prank(ALICE);
        vaultCdt.withdraw(9_000e18, ALICE, ALICE);
        assertFalse(venueCdt.lastReentryReverted(), "view reentry should not revert");
        assertEq(abi.decode(venueCdt.lastReentryReturn(), (uint256)), 0);
    }
}
