// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {CdpFixedRate} from "../contracts/lib/CdpFixedRate.sol";

/// @title  RealRevenuePathWiring
/// @notice The structural gap this file closes: NOTHING in the suite wired the
///         real revenue organs to each other. `script/DeployFullSystem.s.sol`
///         is the wiring source of truth and no test instantiates it; four
///         files name it only in comments (RedemptionEngineIntegration.t.sol:21,
///         W6Stage3LqVirtualBid.t.sol:128, CdpAvoidanceRateIntegration.t.sol:14,
///         RevenueFlow.t.sol:136). Every RevDist test uses `MockTransmuter` /
///         `RevertingTransmuter` / `HandlerTransmuter`; every Transmuter test
///         uses `MockCollateral`.
///
///         Every assertion below is a BALANCE or STATE delta. No test here
///         passes on a return value or an event alone — that is precisely the
///         failure mode that let three production defects through a
///         95%-line / 90%-branch gate.
contract RealRevenuePathWiringTest is RealWiringFixture {
    // =================================================================
    // SC-1 — the defect this file PINS (do not "fix" the test; fix the
    //        contract, then flip the marked assertions).
    //
    // `RevenueDistributor._creditTrancheRevenue` (RevenueDistributor.sol:1089
    // and :1098) calls `creditJuniorRevenue(bytes32,uint256)` /
    // `creditSeniorRevenue(bytes32,uint256)`. The real `Transmuter` implements
    // NEITHER. Its actual tranche-credit entrypoint is
    // `addRevenue(bytes32 asset, bool junior, uint256 amount)`
    // (Transmuter.sol:2212).
    //
    // Consequence in production: both calls hit the Transmuter's missing
    // function, revert, are swallowed by the try/catch, and 80% of every
    // distribution (junior 64% + senior 16%) is parked in
    // `heldTransmuterJuniorFor` / `heldTransmuterSeniorFor` forever — the
    // permissionless `flushHeld` crank retries the SAME broken selector, so
    // it can never drain.
    //
    // Why the suite never saw it: `MockTransmuter`
    // (test/RevenueDistributor.t.sol:77,86) DOES implement those two methods,
    // so in every existing test the credit "succeeds".
    //
    // WHEN THE FIX LANDS (RevDist calls `addRevenue`), flip the constant
    // below to `true`. Each pinned test reads it and asserts the CORRECT
    // post-fix behaviour instead: Transmuter tranche `total_staked` rises by
    // the credited amount, the Transmuter's CDT balance rises, and the held
    // ledger stays at zero.
    // =================================================================
    bool internal constant SC1_FIXED = false;

    bytes32 internal constant CDT_ASSET = bytes32("CDT"); // RevenueDistributor.BASKET_REVENUE_ASSET

    // -----------------------------------------------------------------
    // Shared driver: real borrow -> real interest accrual -> real pull.
    // -----------------------------------------------------------------

    /// @dev One `skip()` only. via_ir constant-folds `block.timestamp` across
    ///      repeated `vm.warp`, so a second time advance in the same test body
    ///      silently no-ops (this repo has been burned by that before).
    function _accrueRealRevenue() internal returns (uint256 epoch) {
        _openBorrow(ALICE, 100e18, 100_000e18); // 100 WETH @ $2000 backs 100k CDT
        skip(DISPERSAL_WINDOW + 1 days); // clears the 7d dispersal window AND accrues interest
        cdp.accrueGlobal(); // real Cdp -> real Debt.accrueInterest
        epoch = revdist.epochRevenueAccumulation(CDT_ASSET);
    }

    // =================================================================
    // SEAM 0 — real Cdp -> real Debt -> real RevenueDistributor
    //          (the interest-revenue PULL chain; RDP-15's regression)
    // =================================================================

    function test_Seam0_RealDebtBasketPull_MintsCdtIntoRevDist() public {
        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();

        // Pre-state: interest is BOOKED on the real Debt basket but NOT yet
        // minted (Debt.sol:186 — pending_revenue is notional).
        (, uint256 pendingBefore,,,,) = debt.basket();
        assertGt(pendingBefore, 0, "real Debt accrued real interest");
        assertEq(cdt.balanceOf(address(revdist)), 0, "no CDT in RevDist before the pull");
        assertEq(revdist.epochRevenueAccumulation(CDT_ASSET), 0, "epoch empty before the pull");

        uint256 supplyBefore = cdt.totalSupply();

        // `distribute` auto-pulls: RevDist -> Cdp.debtContract() -> Debt.takeRevenue().
        revdist.distribute(CDT_ASSET);

        // BALANCE delta, not a return value: the real Debt organ MINTED the
        // pending revenue as real CDT.
        assertEq(cdt.totalSupply(), supplyBefore + pendingBefore, "CDT minted for the drained revenue");
        (, uint256 pendingAfter,,,,) = debt.basket();
        assertEq(pendingAfter, 0, "Debt basket pending_revenue drained");
        // And the attribution ledger moved by the same amount.
        assertEq(
            revdist.perAssetRevenueAttribution(CDT_ASSET),
            pendingBefore,
            "RevDist attributed exactly what Debt drained"
        );
    }

    // =================================================================
    // SEAM 1 — real RevenueDistributor -> real Transmuter (tranche credit).
    //          ~80% of protocol revenue. PINS THE SC-1 DEFECT.
    // =================================================================

    function test_Seam1_TrancheCredit_RealTransmuter_PinsSC1() public {
        // Live tranches so a credit would be observable (a credit into a
        // zero-supply tranche is indistinguishable from a no-op).
        _seedTranche(BOB, WETH, /*junior=*/ true, 10_000e18);
        _seedTranche(BOB, WETH, /*junior=*/ false, 10_000e18);

        uint256 jStakedBefore = _trancheStaked(WETH, true);
        uint256 sStakedBefore = _trancheStaked(WETH, false);
        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));

        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();

        (, uint256 gross,,,,) = debt.basket();
        assertGt(gross, 0, "there is revenue to distribute");

        revdist.distribute(CDT_ASSET);

        // Expected split, recomputed exactly as RevenueDistributor STEP D-2.5/D-3.
        (uint256 founderPortion, uint256 net) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        uint256 juniorPortion = (net * JUNIOR_RATIO) / 1e18;
        uint256 seniorPortion = net - discoPortion - juniorPortion; // reserve_ratio == 0
        assertGt(juniorPortion, 0, "junior portion is non-trivial");
        assertGt(seniorPortion, 0, "senior portion is non-trivial");
        founderPortion; // referenced by the founder test below

        if (!SC1_FIXED) {
            // ---- TODAY'S (BROKEN) BEHAVIOUR — SC-1 ----
            // No value reached the Transmuter's tranches. `MockTransmuter`
            // would have shown +juniorPortion / +seniorPortion here.
            assertEq(_trancheStaked(WETH, true), jStakedBefore, "SC-1: junior total_staked did NOT move");
            assertEq(_trancheStaked(WETH, false), sStakedBefore, "SC-1: senior total_staked did NOT move");
            assertEq(
                cdt.balanceOf(address(transmuter)),
                tmCdtBefore,
                "SC-1: no CDT physically reached the real Transmuter"
            );
            // The value is parked in the held ledger instead.
            assertEq(
                revdist.heldTransmuterJuniorFor(CDT_ASSET),
                juniorPortion,
                "SC-1: junior revenue parked in heldTransmuterJuniorFor"
            );
            assertEq(
                revdist.heldTransmuterSeniorFor(CDT_ASSET),
                seniorPortion,
                "SC-1: senior revenue parked in heldTransmuterSeniorFor"
            );
            // ...and the CDT is physically stuck in the RevenueDistributor.
            assertEq(
                cdt.balanceOf(address(revdist)),
                juniorPortion + seniorPortion,
                "SC-1: 80% of revenue is stranded in the RevenueDistributor"
            );
        } else {
            // ---- POST-FIX EXPECTATION (flip SC1_FIXED to reach this) ----
            assertEq(
                _trancheStaked(WETH, true), jStakedBefore + juniorPortion, "junior total_staked credited"
            );
            assertEq(
                _trancheStaked(WETH, false), sStakedBefore + seniorPortion, "senior total_staked credited"
            );
            assertEq(
                cdt.balanceOf(address(transmuter)),
                tmCdtBefore + juniorPortion + seniorPortion,
                "CDT physically moved to the Transmuter"
            );
            assertEq(revdist.heldTransmuterJuniorFor(CDT_ASSET), 0, "nothing held");
            assertEq(revdist.heldTransmuterSeniorFor(CDT_ASSET), 0, "nothing held");
            assertEq(cdt.balanceOf(address(revdist)), 0, "RevDist fully drained");
        }
    }

    /// @notice `flushHeld` (RevenueDistributor.sol:1214) is the permissionless
    ///         retry crank. It re-issues the SAME missing selector, so under
    ///         SC-1 it can never drain — proving the stranded value is
    ///         PERMANENTLY stuck, not merely deferred.
    function test_Seam1_FlushHeld_CannotDrain_PinsSC1() public {
        _seedTranche(BOB, WETH, true, 10_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);
        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();
        revdist.distribute(CDT_ASSET);

        uint256 heldJ = revdist.heldTransmuterJuniorFor(CDT_ASSET);
        uint256 heldS = revdist.heldTransmuterSeniorFor(CDT_ASSET);
        uint256 revdistBefore = cdt.balanceOf(address(revdist));
        uint256 tmBefore = cdt.balanceOf(address(transmuter));

        // Permissionless — anyone may crank it.
        vm.prank(BOB);
        uint256 flushed = revdist.flushHeld(CDT_ASSET);

        if (!SC1_FIXED) {
            assertGt(heldJ + heldS, 0, "SC-1: there IS held revenue to retry");
            assertEq(flushed, 0, "SC-1: the crank flushes nothing");
            assertEq(revdist.heldTransmuterJuniorFor(CDT_ASSET), heldJ, "SC-1: junior still held after crank");
            assertEq(revdist.heldTransmuterSeniorFor(CDT_ASSET), heldS, "SC-1: senior still held after crank");
            assertEq(cdt.balanceOf(address(revdist)), revdistBefore, "SC-1: no CDT left the RevDist");
            assertEq(cdt.balanceOf(address(transmuter)), tmBefore, "SC-1: no CDT reached the Transmuter");
        } else {
            assertEq(heldJ + heldS, 0, "post-fix: nothing should have been held in the first place");
            assertEq(flushed, 0, "post-fix: crank is a no-op because nothing was held");
        }
    }

    /// @notice Positive control for SC-1: the Transmuter's REAL tranche-credit
    ///         entrypoint (`addRevenue`, Transmuter.sol:2212) works perfectly.
    ///         The defect is purely that the RevenueDistributor calls a
    ///         function name the Transmuter does not expose — so the fix is a
    ///         one-line call-site change, and this test is the proof that the
    ///         target entrypoint moves both balance and accounting.
    function test_Seam1_TransmuterAddRevenue_IsTheWorkingEntrypoint() public {
        _seedTranche(BOB, WETH, true, 10_000e18);
        uint256 stakedBefore = _trancheStaked(WETH, true);
        uint256 supplyBefore = _trancheSupply(WETH, true);
        uint256 tmBefore = cdt.balanceOf(address(transmuter));

        uint256 credit = 500e18;
        vm.prank(OWNER);
        cdt.mint(ALICE, credit);
        vm.startPrank(ALICE);
        cdt.approve(address(transmuter), credit);
        transmuter.addRevenue(WETH, /*junior=*/ true, credit);
        vm.stopPrank();

        assertEq(cdt.balanceOf(address(transmuter)), tmBefore + credit, "CDT physically moved in");
        assertEq(_trancheStaked(WETH, true), stakedBefore + credit, "total_staked credited");
        assertEq(_trancheSupply(WETH, true), supplyBefore, "vault_token_supply unchanged (rate rises)");
    }

    /// @notice Real RevDist -> real Transmuter for the paths that DO work
    ///         today: `refillSeniorClaim` (RevenueDistributor.sol:743) and
    ///         `refillLargestFirst` (:638). Both are real function selectors on
    ///         the real Transmuter, so real CDT crosses the seam.
    function test_Seam1_SeniorHaircutRefill_RealTransmuter_MovesCdt() public {
        _seedTranche(BOB, WETH, true, 1_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);

        // Open a real haircut hole on the real Transmuter. `assignBadDebt` is
        // `onlyCdp` and the CDP only reaches it through a full liquidation
        // cascade; we prank the REAL CDP address so the Transmuter's own
        // hole-accounting runs for real (the CDP-side cascade is already
        // covered by test/LiquidationWiring.t.sol).
        vm.prank(address(cdp));
        transmuter.assignBadDebt(WETH, 20_000e18);
        uint256 holeBefore = transmuter.totalOutstandingHole();
        assertGt(holeBefore, 0, "real Transmuter opened a real haircut hole");

        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 escrowBefore = transmuter.seniorRefillEscrow();

        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();
        (, uint256 gross,,,,) = debt.basket();

        revdist.distribute(CDT_ASSET);

        // With a hole open, STEP D-2.2 routes 100% of the epoch to
        // `refillLargestFirst` BEFORE the founder skim and before the split.
        uint256 consumed = gross > holeBefore ? holeBefore : gross;
        assertGt(consumed, 0, "recap consumed something");

        // BALANCE delta across the real seam.
        assertEq(
            cdt.balanceOf(address(transmuter)),
            tmCdtBefore + consumed,
            "real CDT crossed RevDist -> Transmuter on the recap path"
        );
        // INTERNAL ACCOUNTING delta on both sides.
        assertEq(transmuter.seniorRefillEscrow(), escrowBefore + consumed, "Transmuter escrow credited");
        assertEq(transmuter.totalOutstandingHole(), holeBefore - consumed, "Transmuter hole shrank");
        assertEq(revdist.seniorHaircutHeldFor(CDT_ASSET), consumed, "RevDist recap counter matches");
        // Allowance hygiene (M1-RD-1): nothing left dangling.
        assertEq(cdt.allowance(address(revdist), address(transmuter)), 0, "no residual allowance");
    }

    // =================================================================
    // SEAM: real RevenueDistributor -> real LtvDisco (disco excess yield)
    //       Previously only ever exercised against `MockDisco`.
    // =================================================================

    function test_Seam_DiscoExcessYield_RealLtvDisco_MovesCdtAndLedger() public {
        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();
        (, uint256 gross,,,,) = debt.basket();

        uint256 discoCdtBefore = cdt.balanceOf(address(disco));
        assertEq(disco.excessYieldOf(CDT_ASSET), 0, "disco ledger empty");

        revdist.distribute(CDT_ASSET);

        (, uint256 net) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        assertGt(discoPortion, 0, "non-trivial disco portion");

        // Balance AND internal accounting, both sides.
        assertEq(cdt.balanceOf(address(disco)), discoCdtBefore + discoPortion, "real CDT reached LtvDisco");
        assertEq(disco.excessYieldOf(CDT_ASSET), discoPortion, "LtvDisco excessYield ledger credited");
        assertEq(disco.revenuePoolOf(CDT_ASSET), discoPortion, "LtvDisco revenuePool credited");
        assertEq(revdist.heldDiscoFor(CDT_ASSET), 0, "nothing held for disco -- the seam works");
        assertEq(cdt.allowance(address(revdist), address(disco)), 0, "no residual allowance");
    }

    // =================================================================
    // SEAM: real RevenueDistributor -> real FounderRevenue vault (push).
    // =================================================================

    function test_Seam_FounderSkim_RealVault_ReceivesCdt() public {
        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();
        (, uint256 gross,,,,) = debt.basket();

        uint256 before = cdt.balanceOf(address(founderRevenue));
        revdist.distribute(CDT_ASSET);
        (uint256 founderPortion,) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);

        assertGt(founderPortion, 0, "founder skim active");
        assertEq(
            cdt.balanceOf(address(founderRevenue)), before + founderPortion, "real CDT pushed to the vault"
        );
    }

    // =================================================================
    // SEAM 3 — real Transmuter -> real Collateral.
    //          Every Transmuter test uses `MockCollateral`
    //          (test/Transmuter.t.sol:16, invariants/TransmuterInvariants.t.sol:13,
    //          TransmuterDrawTracker.t.sol:13), which fails OPEN: it returns
    //          `true` for every denom. The real gate is
    //          `Collateral.isValidCollateral` == `assetExists[asset]`.
    // =================================================================

    function test_Seam3_RealCollateralGate_RejectsGhostAsset_AddRevenue() public {
        vm.prank(OWNER);
        cdt.mint(ALICE, 100e18);
        vm.startPrank(ALICE);
        cdt.approve(address(transmuter), 100e18);
        // MockCollateral would have let this through and minted a ghost tranche.
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, GHOST));
        transmuter.addRevenue(GHOST, true, 100e18);
        vm.stopPrank();

        // Nothing moved — balance AND accounting.
        assertEq(cdt.balanceOf(address(transmuter)), 0, "no CDT entered the Transmuter");
        assertEq(_trancheStaked(GHOST, true), 0, "no ghost tranche created");
        assertEq(transmuter.totalTrancheStaked(), 0, "global tranche total untouched");
    }

    function test_Seam3_RealCollateralGate_AcceptsOnboardedAsset() public {
        assertTrue(collateral.isValidCollateral(WETH), "WETH is genesis collateral");
        assertFalse(collateral.isValidCollateral(GHOST), "GHOST was never onboarded");
        _seedTranche(BOB, WETH, true, 1_000e18);
        assertEq(_trancheStaked(WETH, true), 1_000e18, "real collateral passes the real gate");
        assertEq(cdt.balanceOf(address(transmuter)), 1_000e18, "CDT physically escrowed");
    }

    // =================================================================
    // SEAM 4 — real Cdp peg-debt -> real Transmuter.transmute.
    //          test/Stream3/CdpFixedRateIntegration.t.sol:120 uses
    //          `MockTransmuterPegSwap`, which MINTS USDC on demand. The real
    //          Transmuter must hold real paired inventory
    //          (Transmuter.sol:1753 `InsufficientPairedBalance`).
    // =================================================================

    function test_Seam4_PegDebt_RealCdpToRealTransmuter_SwapsCdtForPairedAsset() public {
        // Real LP inventory: BOB deposits USDC into the senior WETH tranche.
        _seedPairedInventory(BOB, WETH, 200_000e18);
        assertEq(usdc.balanceOf(address(transmuter)), 200_000e18, "real paired inventory seeded");

        uint256 borrow = 50_000e18;
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 100e18));
        vm.stopPrank();

        uint256 aliceUsdcBefore = usdc.balanceOf(ALICE);
        uint256 aliceCdtBefore = cdt.balanceOf(ALICE);
        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 tmUsdcBefore = usdc.balanceOf(address(transmuter));

        CdpFixedRate.DebtSplit memory split;
        split.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;

        vm.prank(ALICE);
        cdp.increaseDebt(pid, WETH, borrow, /*pegDebt=*/ true, split);

        // The CDP minted CDT to ITSELF and swapped it through the REAL
        // Transmuter; the borrower is paid in the paired asset.
        assertEq(usdc.balanceOf(ALICE), aliceUsdcBefore + borrow, "borrower received real paired asset");
        assertEq(cdt.balanceOf(ALICE), aliceCdtBefore, "borrower received NO CDT on the peg path");
        assertEq(cdt.balanceOf(address(cdp)), 0, "CDP retains no CDT -- all of it crossed the seam");
        // Transmuter inventory accounting moved on BOTH sides of the swap.
        assertEq(cdt.balanceOf(address(transmuter)), tmCdtBefore + borrow, "Transmuter absorbed the CDT");
        assertEq(usdc.balanceOf(address(transmuter)), tmUsdcBefore - borrow, "Transmuter paid out paired");
        // The CDP path is fee-exempt (Transmuter.sol:1706 `msg.sender == cdp_contract`),
        // so it is exactly 1:1 — no silent haircut on the borrower.
        assertEq(cdp.positionDebt(pid), borrow, "position debt booked at face value");
    }

    // =================================================================
    // Conservation — the whole-system property the mocks could never assert.
    // =================================================================

    function test_Distribution_ConservesEveryMintedWei_AcrossRealOrgans() public {
        _seedTranche(BOB, WETH, true, 10_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);
        _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days);
        cdp.accrueGlobal();
        (, uint256 gross,,,,) = debt.basket();

        uint256 discoBefore = cdt.balanceOf(address(disco));
        uint256 founderBefore = cdt.balanceOf(address(founderRevenue));
        uint256 tmBefore = cdt.balanceOf(address(transmuter));
        uint256 rdBefore = cdt.balanceOf(address(revdist));

        revdist.distribute(CDT_ASSET);

        uint256 landed = (cdt.balanceOf(address(disco)) - discoBefore)
            + (cdt.balanceOf(address(founderRevenue)) - founderBefore)
            + (cdt.balanceOf(address(transmuter)) - tmBefore)
            + (cdt.balanceOf(address(revdist)) - rdBefore);

        // Every wei the real Debt organ minted is accounted for somewhere real.
        assertEq(landed, gross, "no revenue evaporated between real organs");

        // ...but under SC-1 a large slice of it "landed" by not moving at all.
        uint256 stuck = cdt.balanceOf(address(revdist)) - rdBefore;
        if (!SC1_FIXED) {
            assertEq(
                stuck,
                revdist.heldTransmuterJuniorFor(CDT_ASSET) + revdist.heldTransmuterSeniorFor(CDT_ASSET),
                "SC-1: the stuck CDT is exactly the held tranche ledger"
            );
            assertApproxEqAbs(
                stuck * 1e18 / gross, 792e15, 2e15, "SC-1: ~79.2% of gross revenue is stranded"
            );
        } else {
            assertEq(stuck, 0, "post-fix: nothing strands in the RevenueDistributor");
        }
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    /// @dev Mirrors `MembraneMath.feeSplit` (floor the fee, exact complement).
    function _feeSplit(uint256 ratio, uint256 amount) internal pure returns (uint256 fee, uint256 rest) {
        fee = (amount * ratio) / 1e18;
        rest = amount - fee;
    }
}
