// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {FounderRevenue, IFounderSkimSwitch} from "../contracts/FounderRevenue.sol";

/// @title  RealRevenuePathWiring
/// @notice The structural gap this file closes: NOTHING in the suite wired the
///         real revenue organs to each other. `script/DeployFullSystem.s.sol`
///         is the wiring source of truth and no test instantiates it. Every
///         RevDist test used `MockTransmuter` / `RevertingTransmuter`; every
///         Transmuter test used `MockCollateral`.
///
///         Every assertion below is a BALANCE or STATE delta. No test here
///         passes on a return value or an event alone — that is precisely the
///         failure mode that let three production defects through a
///         95%-line / 90%-branch gate.
///
/// REBASE (COLLECT-on-repay): this file was authored against the OLD
/// MINT-on-pull model, where `distribute(bytes32("CDT"))` auto-pulled and
/// `Debt.takeRevenue()` MINTED revenue, and where the RevenueDistributor
/// called the phantom `creditJuniorRevenue`/`creditSeniorRevenue` selectors
/// (the SC-1 defect). ALL THREE are gone:
///   - revenue is COLLECTED from a real `cdp.repay` (interest slice forwarded
///     to the RevenueDistributor, keyed per REAL collateral denom — here
///     `WETH`), never minted;
///   - `distribute(bytes32("CDT"))` is a dead key (reverts `ZeroAmount`);
///   - the RevenueDistributor now calls the REAL
///     `Transmuter.addRevenue(bytes32,bool,uint256)` (SC-1 FIXED), so tranche
///     credits actually land.
/// The two tests that once PINNED the SC-1 broken behaviour are INVERTED here
/// (renamed `..._SC1Fixed`) to assert the fixed behaviour; their old pins are
/// preserved in the comments above each.
contract RealRevenuePathWiringTest is RealWiringFixture {
    // =================================================================
    // SEAM 0 — real Cdp.repay -> real Debt -> real RevenueDistributor
    //          (the interest-revenue COLLECTION chain; RDP-15's class).
    // =================================================================

    /// @notice A real `cdp.repay` collects the interest slice as REAL CDT into
    ///         the RevenueDistributor under the REAL collateral denom, and CDT
    ///         supply falls by EXACTLY the burned principal. Replaces the old
    ///         `test_Seam0_RealDebtBasketPull_MintsCdtIntoRevDist`: the
    ///         pull/mint chain it exercised (Debt.takeRevenue mint +
    ///         distribute(CDT) auto-pull) no longer exists.
    function test_Seam0_RealRepayCollectsCdtIntoRevDist_UnderCollateralDenom() public {
        uint256 pid = _openBorrow(ALICE, 100e18, 100_000e18);
        skip(DISPERSAL_WINDOW + 1 days); // single time advance: accrues interest
        _accrueLast(); // real per-position accrual books interest on Debt.basket

        // Pre-state: interest is BOOKED on the real Debt basket but not yet
        // collected. Nothing is in the RevDist and nothing is keyed yet.
        (, uint256 pendingBefore,,,,,) = debt.basket();
        assertGt(pendingBefore, 0, "real Debt accrued real interest");
        assertEq(cdt.balanceOf(address(revdist)), 0, "no CDT in RevDist before repay");
        assertEq(revdist.epochRevenueAccumulation(WETH), 0, "epoch empty before repay");

        uint256 fullDebt = cdp.positionDebt(pid);
        uint256 supplyBefore = cdt.totalSupply();
        uint256 rdBefore = cdt.balanceOf(address(revdist));

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, WETH);

        uint256 epoch = revdist.epochRevenueAccumulation(WETH);
        assertGt(epoch, 0, "interest slice collected under the real collateral denom");

        // BALANCE delta, not a return value: real repaid CDT physically landed
        // in the RevenueDistributor, keyed under WETH.
        assertEq(cdt.balanceOf(address(revdist)) - rdBefore, epoch, "real repaid CDT arrived in RevDist");
        // Supply fell by EXACTLY the burned principal — interest is MOVED, never
        // minted or burned (the old model MINTED it, so supply used to rise).
        assertEq(supplyBefore - cdt.totalSupply(), fullDebt - epoch, "supply fell by burned principal only");
        // The Debt basket ledger was drawn down by the collection.
        (, uint256 pendingAfter,,,,,) = debt.basket();
        assertLt(pendingAfter, pendingBefore, "Debt basket pending_revenue drawn down by settleRevenue");
        assertEq(revdist.perAssetRevenueAttribution(WETH), epoch, "RevDist attributed exactly what was collected");
    }

    /// @notice TOMBSTONE: the OLD auto-pull path keyed under the canonical
    ///         `bytes32("CDT")` denom is DEAD. `BASKET_REVENUE_ASSET` and the
    ///         STEP D-0 auto-pull are removed, so nothing is ever keyed under
    ///         `bytes32("CDT")` and distributing it reverts `ZeroAmount` and
    ///         moves no supply. Guards against anyone re-keying revenue under
    ///         the canonical denom (the RDP that made 80% of revenue
    ///         undeliverable to the collateral-gated Transmuter tranches).
    function test_Seam0_OldCanonicalCdtKey_IsDead_Tombstone() public {
        uint256 epochWeth = _accrueRealRevenue();
        assertGt(epochWeth, 0, "real revenue exists under the collateral denom, not the CDT key");

        // Nothing keyed under the canonical CDT denom.
        assertEq(revdist.epochRevenueAccumulation(CDT_DENOM), 0, "no revenue keyed under bytes32(\"CDT\")");
        assertEq(revdist.perAssetRevenueAttribution(CDT_DENOM), 0, "no CDT-key attribution");

        uint256 supplyBefore = cdt.totalSupply();
        // No auto-pull conjures a balance for the dead key: distributing it is
        // an empty revert, not a mint.
        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        revdist.distribute(CDT_DENOM);
        assertEq(cdt.totalSupply(), supplyBefore, "distributing the dead CDT key mints/moves nothing");
    }

    // =================================================================
    // SEAM 1 — real RevenueDistributor -> real Transmuter (tranche credit).
    //          ~80% of protocol revenue. Once PINNED THE SC-1 DEFECT.
    // =================================================================

    /// @notice INVERTED (was `test_Seam1_TrancheCredit_RealTransmuter_PinsSC1`).
    ///
    /// SC-1 pin (now gone): `RevenueDistributor._creditTrancheRevenue` called
    /// `creditJuniorRevenue(bytes32,uint256)` / `creditSeniorRevenue` — selectors
    /// the real Transmuter never implemented. The calls reverted, were swallowed
    /// by the try/catch, and 80% of every distribution parked in
    /// `heldTransmuter{Junior,Senior}For` forever. The old test asserted exactly
    /// that: `total_staked` FLAT, `heldTransmuter*For == portion`, ~79.2% stuck.
    ///
    /// SC-1 is FIXED: `_creditTrancheRevenue` now calls the real
    /// `Transmuter.addRevenue(bytes32,bool,uint256)` (RevenueDistributor.sol:1063).
    /// This asserts the FIXED behaviour — the credit LANDS.
    function test_Seam1_TrancheCredit_RealTransmuter_SC1Fixed() public {
        // Live tranches so a credit is observable.
        _seedTranche(BOB, WETH, /*junior=*/ true, 10_000e18);
        _seedTranche(BOB, WETH, /*junior=*/ false, 10_000e18);

        uint256 jStakedBefore = _trancheStaked(WETH, true);
        uint256 sStakedBefore = _trancheStaked(WETH, false);
        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));

        uint256 gross = _accrueRealRevenue();
        assertGt(gross, 0, "there is revenue to distribute");

        // Expected split, recomputed exactly as RevenueDistributor STEP D-2.5/D-3.
        (, uint256 net) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        uint256 juniorPortion = (net * JUNIOR_RATIO) / 1e18;
        uint256 seniorPortion = net - discoPortion - juniorPortion; // reserve_ratio == 0
        assertGt(juniorPortion, 0, "junior portion is non-trivial");
        assertGt(seniorPortion, 0, "senior portion is non-trivial");

        revdist.distribute(WETH);

        // FIXED: real CDT crossed the seam and both tranche ledgers moved.
        assertEq(_trancheStaked(WETH, true), jStakedBefore + juniorPortion, "junior total_staked credited");
        assertEq(_trancheStaked(WETH, false), sStakedBefore + seniorPortion, "senior total_staked credited");
        assertEq(
            cdt.balanceOf(address(transmuter)),
            tmCdtBefore + juniorPortion + seniorPortion,
            "CDT physically moved to the real Transmuter"
        );
        // Nothing parked in the SC-1 held ledgers.
        // (Liveness verified 2026-08-09: asserting the OLD pin here — held ==
        // portion — fails with "0 != 138871232876712328766" against the fixed
        // contracts, so this inversion is live, not vacuous.)
        assertEq(revdist.heldTransmuterJuniorFor(WETH), 0, "nothing parked in heldTransmuterJuniorFor");
        assertEq(revdist.heldTransmuterSeniorFor(WETH), 0, "nothing parked in heldTransmuterSeniorFor");
    }

    /// @notice INVERTED (was `test_Seam1_FlushHeld_CannotDrain_PinsSC1`).
    ///
    /// The old pin: under SC-1 the permissionless `flushHeld` crank re-issued
    /// the SAME missing selector, so it could NEVER drain — proving the stranded
    /// value was permanently stuck. It asserted `flushed == 0` and the held
    /// ledgers unchanged after the crank.
    ///
    /// SC-1 is FIXED, so held revenue CAN be delivered. This asserts the flip:
    /// after a temporarily-UNWIRED-then-WIRED Transmuter parks tranche revenue,
    /// a `flushHeld` DELIVERS the held CDT to the REAL Transmuter (balance +
    /// tranche-state deltas on the real organ).
    ///
    /// Mechanism (every organ real): a fresh RevenueDistributor `rd2` starts
    /// with its Transmuter UNSET, so `distribute` parks the (junior-only) split
    /// in `heldTransmuterJuniorFor`. It is then wired to the fixture's REAL
    /// Transmuter, but the revenue is keyed under `GHOST` (not-yet-onboarded
    /// collateral), so the wire-time auto-flush's `addRevenue(GHOST,...)` hits
    /// the real `_requireValidCollateralAsset` gate and RE-holds. Onboarding
    /// `GHOST` opens the gate; the subsequent `flushHeld` credit now lands.
    function test_Seam1_FlushHeld_DeliversHeldCdt_SC1Fixed() public {
        uint256 fund = 5_000e18;

        // rd2: junior-only split so the whole epoch parks in ONE held ledger and
        // the flush uses only the permissionless `addRevenue` (no onlyRevDist
        // `refillSeniorClaim` auth to satisfy). Founder skim disabled.
        RevenueDistributor.RevenueSplit memory jOnly =
            RevenueDistributor.RevenueSplit({disco_ratio: 0, junior_ratio: 1e18, senior_ratio: 0, reserve_ratio: 0});
        RevenueDistributor rd2 = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), jOnly, address(0), 0);
        vm.startPrank(OWNER);
        rd2.initialize(address(cdp), address(0), address(0)); // Transmuter UNSET
        rd2.setRevenueSource(address(this), true); // let this test record revenue
        cdt.mint(address(rd2), fund); // real CDT the crank will deliver
        vm.stopPrank();

        rd2.recordRevenue(GHOST, fund); // accumulate the epoch under GHOST

        skip(DISPERSAL_WINDOW + 1); // single time advance: clear rd2's dispersal window

        // Distribute with the Transmuter UNSET -> the junior split parks.
        rd2.distribute(GHOST);
        assertEq(rd2.heldTransmuterJuniorFor(GHOST), fund, "junior epoch parked (Transmuter unset)");
        assertEq(cdt.balanceOf(address(rd2)), fund, "the parked CDT sits in rd2");

        // Wire the REAL Transmuter. The auto-flush tries to deliver but
        // `addRevenue(GHOST,...)` hits the real collateral gate (GHOST not yet
        // onboarded) and RE-holds — nothing reaches the Transmuter.
        uint256 tmCdtAtWire = cdt.balanceOf(address(transmuter));
        vm.prank(OWNER);
        rd2.setTransmuter(address(transmuter));
        assertEq(rd2.heldTransmuterJuniorFor(GHOST), fund, "still held: GHOST is not valid collateral yet");
        assertEq(cdt.balanceOf(address(transmuter)), tmCdtAtWire, "wire-time flush delivered nothing");

        // Onboard GHOST as real collateral -> the real gate now opens.
        oracle.setPrice(GHOST, 1e18);
        Collateral.AssetParams memory ap;
        ap.denom = GHOST;
        ap.temp_ltv = 5e17;
        ap.max_threshold_to_delay = 5e16;
        ap.oracle_source = address(oracle);
        ap.enabled = true;
        ap.onboarding_window_end = 0; // instantly valid
        vm.prank(OWNER);
        collateral.addAssetAtInstantiate(ap);
        assertTrue(collateral.isValidCollateral(GHOST), "GHOST is now real collateral");

        // R40 review F1/F1b: yield into a share-less tranche goes to the
        // swap-fee pot, not into the tranche (test/regression/R40OrphanRevenue).
        // Seed a GHOST junior holder so this test still sees the tranche credit.
        _seedTranche(BOB, GHOST, /*junior=*/ true, 1_000e18);

        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 jStakedBefore = _trancheStaked(GHOST, true);

        // The permissionless crank now DELIVERS the held CDT to the real Transmuter.
        vm.prank(BOB);
        uint256 flushed = rd2.flushHeld(GHOST);

        // (Liveness verified 2026-08-09: asserting the OLD pin here —
        // flushed == 0 — fails with "5000e18 != 0" against the fixed
        // contracts, so this inversion is live, not vacuous.)
        assertEq(flushed, fund, "flushHeld delivered the whole held epoch");
        assertEq(rd2.heldTransmuterJuniorFor(GHOST), 0, "held ledger drained");
        assertEq(cdt.balanceOf(address(rd2)), 0, "no CDT left stranded in rd2");
        // BALANCE + STATE delta on the REAL Transmuter.
        assertEq(cdt.balanceOf(address(transmuter)), tmCdtBefore + fund, "real CDT crossed into the Transmuter");
        assertEq(_trancheStaked(GHOST, true), jStakedBefore + fund, "junior tranche total_staked credited");
    }

    /// @notice Positive control: the Transmuter's REAL tranche-credit entrypoint
    ///         (`addRevenue`, Transmuter.sol:2381) moves both balance and
    ///         accounting. This is the entrypoint SC-1's fix repointed onto.
    ///         (Model-agnostic; unchanged by the rebase.)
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

    /// @notice Real RevDist -> real Transmuter for the haircut-recap path:
    ///         `refillLargestFirst` (RevenueDistributor STEP D-2.2). With a hole
    ///         open, 100% of the epoch fills holes BEFORE the founder skim/split.
    ///         (Mechanical rebase: revenue now produced by a real repay.)
    function test_Seam1_SeniorHaircutRefill_RealTransmuter_MovesCdt() public {
        _seedTranche(BOB, WETH, true, 1_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);

        // Open a real haircut hole on the real Transmuter. `assignBadDebt` is
        // `onlyCdp`; we prank the REAL CDP so the Transmuter's own hole
        // accounting runs for real (the CDP-side cascade is covered elsewhere).
        vm.prank(address(cdp));
        transmuter.assignBadDebt(WETH, 20_000e18);
        uint256 holeBefore = transmuter.totalOutstandingHole();
        assertGt(holeBefore, 0, "real Transmuter opened a real haircut hole");

        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 escrowBefore = transmuter.seniorRefillEscrow();

        uint256 gross = _accrueRealRevenue();

        revdist.distribute(WETH);

        // Hole >> gross, so the whole epoch is consumed by the recap BEFORE the
        // founder skim and the split.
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
        assertEq(revdist.seniorHaircutHeldFor(WETH), consumed, "RevDist recap counter matches");
        // Allowance hygiene (M1-RD-1): nothing left dangling.
        assertEq(cdt.allowance(address(revdist), address(transmuter)), 0, "no residual allowance");
    }

    // =================================================================
    // SEAM: real RevenueDistributor -> real LtvDisco (disco excess yield)
    //       Previously only ever exercised against `MockDisco`.
    // =================================================================

    function test_Seam_DiscoExcessYield_RealLtvDisco_MovesCdtAndLedger() public {
        // `LtvDisco.addExcessYield` reverts `NoClaimantsForAsset` when
        // `assetTotalVT[WETH] == 0`, so the pool must first have a real claimant
        // (mirrors STEP W-10 of RevenueDistributionIntegration.t.sol).
        _seedDisco(BOB, WETH, 25_000e18);

        uint256 gross = _accrueRealRevenue();

        uint256 discoCdtBefore = cdt.balanceOf(address(disco));
        assertEq(disco.excessYieldOf(WETH), 0, "disco ledger empty");

        revdist.distribute(WETH);

        (, uint256 net) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        assertGt(discoPortion, 0, "non-trivial disco portion");

        // Balance AND internal accounting, both sides.
        assertEq(cdt.balanceOf(address(disco)) - discoCdtBefore, discoPortion, "real CDT reached LtvDisco");
        assertEq(disco.excessYieldOf(WETH), discoPortion, "LtvDisco excessYield ledger credited");
        assertEq(disco.revenuePoolOf(WETH), discoPortion, "LtvDisco revenuePool credited");
        assertEq(revdist.heldDiscoFor(WETH), 0, "nothing held for disco -- the seam works");
        assertEq(cdt.allowance(address(revdist), address(disco)), 0, "no residual allowance");
    }

    // =================================================================
    // SEAM: real RevenueDistributor -> real FounderRevenue vault (push).
    // =================================================================

    function test_Seam_FounderSkim_RealVault_ReceivesCdt() public {
        uint256 gross = _accrueRealRevenue();

        uint256 before = cdt.balanceOf(address(founderRevenue));
        revdist.distribute(WETH);
        (uint256 founderPortion,) = _feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, gross);

        assertGt(founderPortion, 0, "founder skim active");
        assertEq(
            cdt.balanceOf(address(founderRevenue)), before + founderPortion, "real CDT pushed to the vault"
        );
    }

    /// @dev Q189, Q191: the vault's owner turns the skim off and back on
    ///      through the REAL vault and the REAL distributor. Balance delta.
    function test_Seam_FounderSkimToggle_RealVault() public {
        _accrueRealRevenue();
        address founder = founderRevenue.owner();
        vm.prank(ALICE);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        founderRevenue.setSkimOff(IFounderSkimSwitch(address(revdist)), true);

        vm.prank(founder);
        founderRevenue.setSkimOff(IFounderSkimSwitch(address(revdist)), true);
        assertTrue(revdist.founderSkimOff(), "switch reached the distributor");
        uint256 before = cdt.balanceOf(address(founderRevenue));
        revdist.distribute(WETH);
        assertEq(cdt.balanceOf(address(founderRevenue)), before, "no CDT pushed while off");

        vm.prank(founder);
        founderRevenue.setSkimOff(IFounderSkimSwitch(address(revdist)), false);
        assertFalse(revdist.founderSkimOff(), "turned back on");
        assertTrue(revdist.founderRevenueActive());
        // Back on: the next real distribution PAYS the vault (a balance delta, not a flag).
        _accrueRealRevenue();
        uint256 beforeOn = cdt.balanceOf(address(founderRevenue));
        revdist.distribute(WETH);
        assertGt(cdt.balanceOf(address(founderRevenue)), beforeOn, "skim pushed again once back on");
    }

    // =================================================================
    // SEAM 3 — real Transmuter -> real Collateral.
    //          Every Transmuter test uses `MockCollateral`, which fails OPEN.
    //          The real gate is `Collateral.isValidCollateral`.
    //          (Model-agnostic; unchanged by the rebase.)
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
    //          The real Transmuter must hold real paired inventory.
    //          (Model-agnostic; unchanged by the rebase.)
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

        vm.prank(ALICE);
        cdp.increaseDebt(pid, WETH, borrow, /*pegDebt=*/ true);

        // The CDP minted CDT to ITSELF and swapped it through the REAL
        // Transmuter; the borrower is paid in the paired asset.
        assertEq(usdc.balanceOf(ALICE), aliceUsdcBefore + borrow, "borrower received real paired asset");
        assertEq(cdt.balanceOf(ALICE), aliceCdtBefore, "borrower received NO CDT on the peg path");
        assertEq(cdt.balanceOf(address(cdp)), 0, "CDP retains no CDT -- all of it crossed the seam");
        // Transmuter inventory accounting moved on BOTH sides of the swap.
        assertEq(cdt.balanceOf(address(transmuter)), tmCdtBefore + borrow, "Transmuter absorbed the CDT");
        assertEq(usdc.balanceOf(address(transmuter)), tmUsdcBefore - borrow, "Transmuter paid out paired");
        assertEq(cdp.positionDebt(pid), borrow, "position debt booked at face value");
    }

    // =================================================================
    // Conservation — the whole-system property the mocks could never assert.
    // Was gated on the SC-1 ~79.2%-stranded pin; INVERTED to the fixed model
    // where every collected wei lands in a real sink and nothing strands.
    // =================================================================

    function test_Distribution_ConservesEveryCollectedWei_AcrossRealOrgans() public {
        _seedTranche(BOB, WETH, true, 10_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);
        _seedDisco(BOB, WETH, 25_000e18);

        uint256 gross = _accrueRealRevenue();

        uint256 discoBefore = cdt.balanceOf(address(disco));
        uint256 founderBefore = cdt.balanceOf(address(founderRevenue));
        uint256 tmBefore = cdt.balanceOf(address(transmuter));
        uint256 rdBefore = cdt.balanceOf(address(revdist));

        revdist.distribute(WETH);

        uint256 landed = (cdt.balanceOf(address(disco)) - discoBefore)
            + (cdt.balanceOf(address(founderRevenue)) - founderBefore)
            + (cdt.balanceOf(address(transmuter)) - tmBefore);

        // Every collected wei is accounted for across the real sinks...
        assertEq(landed, gross, "no revenue evaporated between real organs");
        // ...the distributor DRAINED by exactly the epoch (in the collect model
        // it HOLDS the collected epoch before distribute — the old mint model
        // started empty, so the delta direction flips)...
        assertEq(rdBefore - cdt.balanceOf(address(revdist)), gross, "RevDist drained exactly the epoch");
        // ...and with SC-1 fixed and all sinks live, nothing strands in the RevDist.
        assertEq(cdt.balanceOf(address(revdist)), 0, "post-fix: nothing strands in the RevenueDistributor");
        assertEq(revdist.heldTransmuterJuniorFor(WETH), 0, "no junior held");
        assertEq(revdist.heldTransmuterSeniorFor(WETH), 0, "no senior held");
        assertEq(revdist.heldDiscoFor(WETH), 0, "no disco held");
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
