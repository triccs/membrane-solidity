// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CS3Fixture, RevertOnEveryCallVenue} from "./CS3Fixture.sol";
import {MockVenue} from "./CuratorVault.t.sol";

import {Cdp} from "../contracts/Cdp.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";

/// @notice CS-3 CONTAINMENT (docs/CS3-CONTAINMENT-DESIGN.md, rulings C1–C6).
///         Coverage — the zero rate on deployed debt — is unclaimable unless the
///         borrower's principal sits behind a venue satisfying the FULL
///         conjunction
///
///             canonicalCoverageVault[v] ∧ isListed(v) ∧ redemptionExposed(v)
///
///         i.e. an owner-curated, listed, redemption-exposed CuratorVault.
///
///         Enforcement is two-layered (§3): a HARD revert
///         (`VenueNotCoverageEligible`) at `Cdp.registerDeploymentVenue`
///         STEP 4b, and a SOFT zero at every accrual, so the owner's allowlist
///         stays retroactive in both directions.
///
///         OWNER RULING 2026-09-07 settles why the registration gate may be
///         hard even though `p.deployedTo[]` is also the list
///         `LiquidationEngine._step1_5_venueRecall` walks: DeploymentVaults are
///         CONTAINED IN CuratorVaults. A borrower never holds a DV position
///         directly — they deposit into the CV, which holds DVs as ordinary
///         ERC-4626 venue positions. Borrower capital therefore reaches the LE
///         through the CuratorVault, which pulls from its DV venues as an LP.
///         Both roles of the array are CuratorVault-only, so the gate is hard,
///         and `test/regression/ContainmentChainRecall.t.sol` proves the chain
///         Cdp → CuratorVault → DeploymentVault actually recalls end to end.
///
/// @dev    House rule — value-delta discipline: every money-moving assertion in
///         this file reads a BALANCE or a STATE mapping before and after and
///         asserts on the delta. No assertion trusts a return value or an
///         emitted event alone. Timestamp discipline: `skip()` only, never
///         repeated `vm.warp` (the via_ir warp-folding trap).
///
///         Organ wiring lives in `test/CS3Fixture.sol` — real `Cdp`, real
///         `DeploymentVaultFactory`, real `CuratorRegistry`, real
///         `CuratorVaultFactory`, real `CuratorVault`, real
///         `DeploymentVault4626`.
contract CS3ContainmentTest is CS3Fixture {
    CuratorVault internal cvPaired; // canonical + listed + exposed, Cdp+LE wired
    CuratorVault internal cvCtl; // same, but Cdp/LE deliberately UNWIRED

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant DEBT = 100e18;
    uint256 internal constant WINDOW = 30 days;
    uint256 internal constant STAKE = 400e18; // 4x DEBT — fully covering

    function setUp() public override {
        super.setUp();

        cvPaired = _newCuratorVault(address(pairedTok), bytes32("cvPaired"));
        cvCtl = _newCuratorVault(address(pairedTok), bytes32("cvCtl"));
        registry.list(address(cvPaired));
        registry.list(address(cvCtl));

        vm.startPrank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(cvPaired));
        dvFactory.registerCanonicalCoverageVault(address(cvCtl));
        // C5a: ONE SET-ONCE wire now (owner ruling 2026-09-07) — it carries the
        // R4 poke target AND the derived `onlyLiquidationEngine` authority.
        // `cvCtl` is deliberately left UNWIRED: it is simultaneously the
        // no-poke control for R4 and the closed-recall-gate fixture.
        cvPaired.setCdpContract(address(cdp));
        vm.stopPrank();

        // Sanity: the fixture's conjunction actually composes (C6 §8 item 3).
        assertTrue(dvFactory.canonicalVenue(address(cvPaired)), "fixture: cvPaired eligible");
        assertTrue(dvFactory.canonicalVenue(address(cvCtl)), "fixture: cvCtl eligible");
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _register(address user, uint256 pid, address venue) internal {
        vm.prank(user);
        cdp.registerDeploymentVenue(pid, venue, DEBT);
    }

    /// @notice The CS-3 ineligibility assertion: STEP 4b refuses the pointer
    ///         outright, so no scarce `MAX_DEPLOYMENT_VENUES_PER_POSITION` slot
    ///         is burned and the LE never walks a dead entry. Coverage is zero
    ///         because nothing was ever registered.
    function _expectIneligible(address user, uint256 pid, address venue) internal {
        uint256 lenBefore = cdp.deployedToLength(pid);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueNotCoverageEligible.selector, venue));
        cdp.registerDeploymentVenue(pid, venue, DEBT);

        assertEq(cdp.deployedToLength(pid), lenBefore, "no pointer created");
        assertEq(cdp.venueCoverageClaimedBy(user, venue), 0, "no stamp taken");
        assertEq(cdp.positionCoverage(pid), 0, "and therefore zero coverage");
    }

    /// @notice A fully covered borrower behind `v`: ATOM collateral, CDT debt,
    ///         `STAKE` of the vault's deposit asset parked in `v`, and `v`
    ///         registered as this position's coverage venue.
    function _openCovered(CuratorVault v, address user) internal returns (uint256 pid) {
        pid = _openPositionWithDebt(user, COLLAT, DEBT);
        _cvDeposit(v, user, STAKE);
        _register(user, pid, address(v));
    }

    // =================================================================
    // 1. Ruling C1 — a bare DeploymentVault is never a coverage venue
    // =================================================================

    function test_C1_bareDeploymentVault_registrationReverts() public {
        uint256 pid = _openPositionWithDebt(ALICE, COLLAT, DEBT);

        // Direct-to-DV deposits are ALLOWED at the VAULT layer (ruling C1:
        // allowed, not refused). Prove it with a balance delta, and prove the
        // STEP-4 funds probe passes — so the revert below is unambiguously the
        // containment gate and not `VenueHasNoFunds`.
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.startPrank(ALICE);
        cdt.approve(address(dv), STAKE);
        dv.deposit(STAKE, ALICE);
        vm.stopPrank();
        assertEq(cdtBefore - cdt.balanceOf(ALICE), STAKE, "DV deposit is allowed and settles");
        assertGt(dv.retrievableCdt(ALICE), 0, "STEP-4 funds probe would pass");

        // Ruling C3: the DV target allowlist is retained (the fixture registered
        // this vault's target) but no longer confers eligibility.
        assertTrue(
            dvFactory.canonicalTarget(dvFactory.vaultTargetKey(address(dv))),
            "target allowlist retained as the owner's audit record"
        );
        assertFalse(dvFactory.canonicalVenue(address(dv)), "C3: the DV leg is retired");

        // Even owner-allowlisting the DV cannot save it: `CuratorRegistry.list`
        // refuses a non-CuratorVaultFactory instance, so the `isListed` leg is
        // unsatisfiable for a DeploymentVault, forever.
        vm.prank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(dv));
        vm.expectRevert();
        registry.list(address(dv));
        assertFalse(registry.isListed(address(dv)), "a DV can never be listed");
        assertFalse(dvFactory.canonicalVenue(address(dv)), "allowlist alone is not enough");

        // The DV reports real coverage of its own, and the gate still refuses:
        // eligibility is a property of the VENUE, not of the deposit.
        assertGt(dv.coverageOf(ALICE), 0, "the DV itself reports real coverage...");
        _expectIneligible(ALICE, pid, address(dv));
        assertEq(cdp.positionCoverage(pid), 0, "...which no position can ever claim");

        // And the position pays the plain full rate in both windows — ruling
        // C1's "not punished, not blocked, and not special-cased".
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - w1, w1, "a DV depositor pays the full rate, both windows");
    }

    // =================================================================
    // 2. Ruling C2 — the full conjunction registers AND covers
    // =================================================================

    function test_C2_canonicalListedExposedCuratorVault_registersAndCovers() public {
        uint256 pid = _openCovered(cvPaired, ALICE);

        // Every leg of the conjunction, read off the real organs.
        assertTrue(dvFactory.canonicalCoverageVault(address(cvPaired)), "owner-curated");
        assertTrue(registry.isListed(address(cvPaired)), "listed");
        assertTrue(registry.redemptionExposed(address(cvPaired)), "redemption-exposed");

        assertEq(cdp.deployedToLength(pid), 1, "pointer created");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cvPaired)), pid, "stamp taken");
        assertEq(cvPaired.depositPrincipal(ALICE), STAKE, "cost basis booked");
        assertEq(cdp.positionCoverage(pid), STAKE, "nonzero coverage, capped at principal");

        // And it actually zero-rates: window 1 warms the snapshot at the full
        // rate (the anti-retro clamp), window 2 accrues nothing.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0, "cold-snapshot window charged in full");

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), w1, "covered window accrues zero");
    }

    // =================================================================
    // 3. Each leg of the conjunction independently kills eligibility
    // =================================================================

    function test_C2_leg_notAllowlisted_killsEligibility() public {
        CuratorVault v = _newCuratorVault(address(pairedTok), bytes32("legAllow"));
        registry.list(address(v)); // listed
        assertTrue(registry.redemptionExposed(address(v)), "exposed (non-CDT asset)");
        assertFalse(dvFactory.canonicalCoverageVault(address(v)), "NOT owner-allowlisted");

        assertFalse(dvFactory.canonicalVenue(address(v)), "listed+exposed is not sufficient");

        uint256 pid = _openPositionWithDebt(ALICE, COLLAT, DEBT);
        _cvDeposit(v, ALICE, STAKE);
        assertGt(v.retrievableCdt(ALICE), 0, "funds probe passes - the gate is containment");
        assertGt(v.coverageOf(ALICE), 0, "the vault reports coverage it cannot confer");
        _expectIneligible(ALICE, pid, address(v));
    }

    function test_C2_leg_notListed_killsEligibility() public {
        CuratorVault v = _newCuratorVault(address(pairedTok), bytes32("legList"));
        vm.prank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(v)); // owner-allowlisted
        assertFalse(registry.isListed(address(v)), "NOT listed");
        assertFalse(registry.redemptionExposed(address(v)), "exposure is classified at list time");

        assertFalse(dvFactory.canonicalVenue(address(v)), "the allowlist alone is not sufficient");

        uint256 pid = _openPositionWithDebt(ALICE, COLLAT, DEBT);
        // Listing it flips the leg and the SAME registration now lands — proof
        // the revert above was the listing leg and nothing else.
        registry.list(address(v));
        _cvDeposit(v, ALICE, STAKE);
        assertTrue(dvFactory.canonicalVenue(address(v)), "conjunction now composes");
        _register(ALICE, pid, address(v));
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(v)), pid, "stamp taken");
        assertEq(cdp.positionCoverage(pid), STAKE, "eligible => covered");
    }

    /// @dev A CDT-denominated CuratorVault is classified NOT redemption-exposed
    ///      at listing (`CuratorRegistry._isRedemptionExposed`: `asset() != cdt`,
    ///      HP-35), so no redemption walk can reach its depositors — precisely
    ///      the capital CS-3 refuses to zero-rate.
    function test_C2_leg_cdtDenominated_notRedemptionExposed_killsEligibility() public {
        CuratorVault v = _newCuratorVault(address(cdt), bytes32("legCdt"));
        registry.list(address(v));
        vm.prank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(v));

        assertTrue(dvFactory.canonicalCoverageVault(address(v)), "owner-allowlisted");
        assertTrue(registry.isListed(address(v)), "listed");
        assertFalse(registry.redemptionExposed(address(v)), "CDT-denominated => not exposed");

        assertFalse(dvFactory.canonicalVenue(address(v)), "two of three legs is not enough");

        uint256 pid = _openPositionWithDebt(ALICE, COLLAT, DEBT);
        _cvDeposit(v, ALICE, STAKE);
        assertGt(v.retrievableCdt(ALICE), 0, "funds probe passes - the gate is containment");
        _expectIneligible(ALICE, pid, address(v));
    }

    // =================================================================
    // 4. RETROACTIVITY — the property that made the gate a HARD revert at
    //    registration but a SOFT zero at accrual
    // =================================================================

    function test_C1_unregisterCoverageVault_dropsCoverageWithoutTouchingPosition() public {
        uint256 pid = _openCovered(cvPaired, ALICE);
        assertEq(cdp.positionCoverage(pid), STAKE, "covered before revocation");

        uint256 lenBefore = cdp.deployedToLength(pid);
        uint256 stampBefore = cdp.venueCoverageClaimedBy(ALICE, address(cvPaired));
        uint256 principalBefore = cvPaired.depositPrincipal(ALICE);
        uint256 sharesBefore = cvPaired.balanceOf(ALICE);

        vm.prank(OWNER);
        dvFactory.unregisterCanonicalCoverageVault(address(cvPaired));

        // Soft gate: the predicate is re-read live, so the NEXT read is zero.
        assertFalse(dvFactory.canonicalVenue(address(cvPaired)), "revoked");
        assertEq(cdp.positionCoverage(pid), 0, "coverage drops to zero on the next read");

        // ...WITHOUT touching the position or the vault position.
        assertEq(cdp.deployedToLength(pid), lenBefore, "pointer untouched");
        assertEq(
            cdp.venueCoverageClaimedBy(ALICE, address(cvPaired)), stampBefore, "stamp untouched"
        );
        assertEq(cvPaired.depositPrincipal(ALICE), principalBefore, "principal untouched");
        assertEq(cvPaired.balanceOf(ALICE), sharesBefore, "shares untouched");

        // And it bites at accrual: the revoked windows charge in full.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - w1, w1, "revoked venue: full interest, both windows");

        // Re-registering restores eligibility with no per-position bookkeeping
        // to unwind — the same retroactivity in the other direction.
        vm.prank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(cvPaired));
        assertEq(cdp.positionCoverage(pid), STAKE, "restored");
    }

    // =================================================================
    // 5. Ruling C4 — an unset / unreachable CuratorRegistry fails SAFE
    // =================================================================

    function test_C4_unsetCuratorRegistry_makesEverythingIneligible() public {
        // A second factory, identical except its containment seam was never
        // wired. Its allowlist is populated; the registry leg is not.
        vm.startPrank(OWNER);
        dvFactoryUnwired.registerCanonicalCoverageVault(address(cvPaired));
        dvFactoryUnwired.registerCanonicalCoverageVault(address(cvCtl));
        vm.stopPrank();

        assertEq(dvFactoryUnwired.curatorRegistry(), address(0), "seam unwired");
        assertTrue(dvFactoryUnwired.canonicalCoverageVault(address(cvPaired)), "allowlisted");
        assertFalse(
            dvFactoryUnwired.canonicalVenue(address(cvPaired)),
            "unset registry => ineligible (fail-safe)"
        );
        assertFalse(dvFactoryUnwired.canonicalVenue(address(cvCtl)), "for EVERY vault");
        assertFalse(dvFactoryUnwired.canonicalVenue(address(dv)), "and every DeploymentVault");
    }

    /// @dev The live half of the same fail-safe: a registry that stops answering
    ///      (no code / reverting) after a position is already registered
    ///      contributes ZERO coverage rather than reverting the accrual — errors
    ///      land on the CHARGE side, never the free side.
    function test_C4_unreachableRegistry_dropsCoverageToZero() public {
        uint256 pid = _openCovered(cvPaired, ALICE);
        assertEq(cdp.positionCoverage(pid), STAKE, "covered while the seam answers");

        vm.etch(address(registry), hex"");
        assertEq(address(registry).code.length, 0, "registry has no code");

        assertFalse(dvFactory.canonicalVenue(address(cvPaired)), "code-less registry => false");
        assertEq(cdp.positionCoverage(pid), 0, "coverage zero, and no revert");

        // `accrue` must still succeed and charge the full rate.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - w1, w1, "full charge, both windows");
    }

    // =================================================================
    // 6. HP-38b — coverage is capped by depositPrincipal; a marked-up venue
    //    cannot mint coverage above what was deposited
    // =================================================================

    function test_HP38b_coverageCappedByDepositPrincipal_markupMintsNothing() public {
        MockVenue mv = new MockVenue(IERC20(address(pairedTok)));

        vm.startPrank(OWNER);
        cvPaired.setCurator(CURATOR);
        cvPaired.setIsAllocator(ALLOC, true);
        vm.stopPrank();

        vm.prank(CURATOR);
        cvPaired.submitCap(address(mv), 1_000_000e18); // a raise ⇒ timelocked
        skip(CV_TIMELOCK);
        cvPaired.acceptCap(address(mv)); // permissionless apply
        address[] memory q = new address[](1);
        q[0] = address(mv);
        vm.prank(ALLOC);
        cvPaired.setSupplyQueue(q);

        uint256 pid = _openCovered(cvPaired, ALICE);
        assertEq(cvPaired.depositPrincipal(ALICE), STAKE, "cost basis");
        assertEq(cdp.positionCoverage(pid), STAKE, "coverage == principal at par");

        // Mark the venue UP by donating yield into it. `totalAssets` rises, so
        // ALICE's pooled claim strictly exceeds her cost basis.
        uint256 markup = 10 * STAKE;
        _mintPaired(address(this), markup);
        pairedTok.approve(address(mv), markup);
        mv.accrueYield(markup);

        uint256 claim = cvPaired.convertToAssets(cvPaired.balanceOf(ALICE));
        assertGt(claim, STAKE, "venue marked up: the claim now exceeds the basis");
        assertEq(cvPaired.depositPrincipal(ALICE), STAKE, "the basis never follows a mark");
        assertEq(cvPaired.coverageOf(ALICE), STAKE, "coverageOf capped at depositPrincipal");
        assertEq(cdp.positionCoverage(pid), STAKE, "an inflated mark mints no coverage");
    }

    // =================================================================
    // 7. R3 — a recall reduces depositPrincipal by the PRE-FEE valueSpent
    // =================================================================

    /// @notice R3 INSTANCE REGRESSION, one layer up. On a paired-asset instance
    ///         the Transmuter's usage fee makes the CDT delivered (`sent`)
    ///         STRICTLY LESS than the deposit-asset value that left the pool
    ///         (`valueSpent`). Reducing the cost basis by `sent` would leave the
    ///         principal inflated by exactly the fee, and `coverageOf`'s
    ///         `min(claim, principal)` would pass that inflation straight
    ///         through in the solvent case — free coverage, i.e. CS-1's
    ///         charge-side principle violated. This is the defect the DV-layer
    ///         hardening closed; it must not reappear on the CuratorVault.
    function test_R3_recallReducesPrincipalByPreFeeValueSpent_notPostFeeSent() public {
        _cvDeposit(cvPaired, ALICE, STAKE);

        uint256 recall = STAKE / 4; // served entirely out of idle
        uint256 principalBefore = cvPaired.depositPrincipal(ALICE);
        uint256 leCdtBefore = cdt.balanceOf(CS3_LE);
        uint256 vaultAssetBefore = pairedTok.balanceOf(address(cvPaired));
        uint256 sharesBefore = cvPaired.balanceOf(ALICE);

        vm.prank(CS3_LE);
        cvPaired.repayUserDebt(ALICE, recall);

        // Deltas only — never the return value (the LE itself does not trust it).
        uint256 delivered = cdt.balanceOf(CS3_LE) - leCdtBefore;
        uint256 principalDelta = principalBefore - cvPaired.depositPrincipal(ALICE);
        uint256 valueSpent = vaultAssetBefore - pairedTok.balanceOf(address(cvPaired));

        assertEq(valueSpent, recall, "deposit-asset value that left the pool");
        // T25 (2026-10-28): the CuratorVault recall converts through the
        // Transmuter carry seam `convertForCarry`, which is fee-free (owner
        // ruling 2026-09-11), so `sent == valueSpent` here. The fee-bearing R3
        // class stays covered on the DeploymentVault layer
        // (CarryCoverage.t.sol), which still converts on the public selector.
        assertEq(delivered, recall, "CDT delivered 1:1: the carry seam takes no fee");
        assertEq(principalDelta, valueSpent, "R3: principal reduced by the PRE-fee valueSpent");
        assertLt(cvPaired.balanceOf(ALICE), sharesBefore, "shares burned at the same basis");

        // The consequence the fix exists for: coverage tracks the reduced basis
        // exactly, with no fee-sized residue left free.
        assertEq(cvPaired.depositPrincipal(ALICE), STAKE - recall, "basis exact");
        assertEq(cvPaired.coverageOf(ALICE), STAKE - recall, "no fee-sized free coverage");
    }

    /// @dev A CDT-denominated instance takes no fee, so `sent == valueSpent` and
    ///      the R3 path is behaviour-identical. Guards against a "fix" that
    ///      over-reduces the basis on the fee-free leg.
    function test_R3_cdtInstance_noFee_principalDeltaEqualsDelivered() public {
        CuratorVault v = _newCuratorVault(address(cdt), bytes32("r3cdt"));
        registry.list(address(v));
        vm.prank(OWNER);
        v.setCdpContract(address(cdp)); // derives the LE gate (owner ruling)
        _cvDeposit(v, ALICE, STAKE);

        uint256 recall = STAKE / 4;
        uint256 principalBefore = v.depositPrincipal(ALICE);
        uint256 leCdtBefore = cdt.balanceOf(CS3_LE);

        vm.prank(CS3_LE);
        v.repayUserDebt(ALICE, recall);

        uint256 delivered = cdt.balanceOf(CS3_LE) - leCdtBefore;
        uint256 principalDelta = principalBefore - v.depositPrincipal(ALICE);
        assertEq(delivered, recall, "no usage fee on a CDT instance");
        assertEq(principalDelta, delivered, "sent == valueSpent, so the basis matches");
    }

    // =================================================================
    // 8. R4 — withdraw pokes Cdp.accrue FIRST (measured against a control)
    // =================================================================

    /// @notice R4 INSTANCE REGRESSION, one layer up. `Cdp._accruePosition`
    ///         clamps a window with `min(coverage now, coverage at last
    ///         accrual)`, so an exit that lands before the window is settled
    ///         retro-charges the ENTIRE window at the POST-exit coverage. The
    ///         `pokeCoverageAccrual` modifier — declared on the PUBLIC
    ///         `withdraw`/`redeem` overrides, i.e. AHEAD of `nonReentrant`,
    ///         because `coverageOf` returns 0 while the guard is entered —
    ///         settles the window at the pre-exit coverage first.
    ///
    ///         The control is a second, otherwise identical, eligible
    ///         CuratorVault whose `cdpContract` was never wired: its poke is a
    ///         silent no-op, so it reproduces the pre-fix behaviour exactly and
    ///         the difference between the two is attributable to the poke alone.
    function test_R4_redeemPokesAccrual_windowNotRetroCharged_vsNoPokeControl() public {
        uint256 pidPoke = _openCovered(cvPaired, ALICE); // Cdp wired ⇒ pokes
        uint256 pidCtl = _openCovered(cvCtl, BOB); // Cdp unset ⇒ no poke

        assertEq(cvPaired.cdpContract(), address(cdp), "poke target wired");
        assertEq(cvCtl.cdpContract(), address(0), "control deliberately unwired");

        // Window 1: cold snapshot, both charged in full and identically.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pidPoke));
        cdp.accrue(BOB, _idArr(pidCtl));
        uint256 w1 = _pending(pidPoke);
        assertGt(w1, 0, "the warm-up window must cost something");
        assertEq(_pending(pidCtl), w1, "control starts identical");

        // Window 2: both covered ⇒ free.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pidPoke));
        cdp.accrue(BOB, _idArr(pidCtl));
        assertEq(_pending(pidPoke), w1, "covered steady state is free");
        assertEq(_pending(pidCtl), w1, "covered steady state is free (control)");

        // Window 3 elapses UNACCRUED, then both borrowers exit in full.
        skip(WINDOW);
        uint256 pokeShares = cvPaired.balanceOf(ALICE);
        uint256 ctlShares = cvCtl.balanceOf(BOB);
        uint256 aliceAssetsBefore = pairedTok.balanceOf(ALICE);
        uint256 bobAssetsBefore = pairedTok.balanceOf(BOB);

        vm.prank(ALICE);
        cvPaired.redeem(pokeShares, ALICE, ALICE);
        vm.prank(BOB);
        cvCtl.redeem(ctlShares, BOB, BOB);

        // Both exits actually delivered (value delta, not a return value).
        assertGt(pairedTok.balanceOf(ALICE) - aliceAssetsBefore, 0, "poked exit delivered");
        assertGt(pairedTok.balanceOf(BOB) - bobAssetsBefore, 0, "control exit delivered");
        assertEq(cvPaired.coverageOf(ALICE), 0, "the exit removed all coverage");
        assertEq(cvCtl.coverageOf(BOB), 0, "the exit removed all coverage (control)");

        uint256 pokeAfterExit = _pending(pidPoke);
        uint256 ctlAfterExit = _pending(pidCtl);
        assertEq(pokeAfterExit - w1, 0, "the poke already settled window 3 at zero cost");

        // The follow-up accrual: a no-op for the poked position, a whole
        // retro-charged window for the control.
        cdp.accrue(ALICE, _idArr(pidPoke));
        cdp.accrue(BOB, _idArr(pidCtl));
        uint256 pokeDelta = _pending(pidPoke) - pokeAfterExit;
        uint256 ctlDelta = _pending(pidCtl) - ctlAfterExit;

        assertEq(pokeDelta, 0, "R4: a poked exit leaves no un-accrued covered window");
        assertEq(ctlDelta, w1, "control: the whole window is retro-charged at zero coverage");
        assertGt(ctlDelta, pokeDelta, "R4: the poke is what saves the window");
        assertEq(_pending(pidPoke), w1, "the poked borrower paid only the warm-up window");
    }

    /// @notice The poke is BEST-EFFORT: a reverting `Cdp.accrue` must never
    ///         block an exit (it degrades to exactly the control's behaviour —
    ///         the charge side).
    function test_R4_pokeIsBestEffort_neverBlocksWithdrawal() public {
        uint256 pid = _openCovered(cvPaired, ALICE);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        skip(WINDOW);

        vm.mockCallRevert(
            address(cdp), abi.encodeWithSelector(Cdp.accrue.selector), "accrue exploded"
        );

        // Read the share balance BEFORE pranking: the inner `balanceOf` call
        // would otherwise consume the one-shot prank.
        uint256 shares = cvPaired.balanceOf(ALICE);
        uint256 assetsBefore = pairedTok.balanceOf(ALICE);
        vm.prank(ALICE);
        cvPaired.redeem(shares, ALICE, ALICE);
        assertGt(
            pairedTok.balanceOf(ALICE) - assetsBefore, 0, "a reverting poke must not block the exit"
        );
        vm.clearMockedCalls();
    }

    // =================================================================
    // 9. Ruling C5a — SET-ONCE wiring, and both unset directions fail safe
    // =================================================================

    /// @notice OWNER RULING 2026-09-07 collapsed C5a to ONE wire.
    ///         `setLiquidationEngine(address)` is DELETED — a setter that
    ///         accepts an engine address is an operator-error surface on the
    ///         only path that burns a depositor's shares — and the recall gate
    ///         derives the engine LIVE from `Cdp.liquidationEngine()`.
    function test_C5a_cdpWireIsOwnerOnly_nonZero_andSetOnce() public {
        vm.prank(ALICE);
        vm.expectRevert(CuratorVault.NotOwner.selector);
        cvCtl.setCdpContract(address(cdp));

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.ZeroAddress.selector);
        cvCtl.setCdpContract(address(0));

        // The first wire lands, and it carries BOTH roles.
        vm.prank(OWNER);
        cvCtl.setCdpContract(address(cdp));
        assertEq(cvCtl.cdpContract(), address(cdp), "Cdp wired");
        assertEq(cvCtl.liquidationEngine(), CS3_LE, "...and the LE is DERIVED from it");
        assertEq(CS3_LE, address(cdp.liquidationEngine()), "derivation matches the Cdp's own wire");

        // ...and SET-ONCE refuses the re-wire, on both vaults.
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CdpContractAlreadyWired.selector);
        cvCtl.setCdpContract(ALICE);

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CdpContractAlreadyWired.selector);
        cvPaired.setCdpContract(ALICE);
    }

    /// @notice (a) a non-LE caller can never call `repayUserDebt`, and (c) the
    ///         recall gate is CLOSED while `cdpContract` is unset. (b) — the
    ///         address the Cdp wires IS accepted — is the R3 test above, which
    ///         drives a real recall through `CS3_LE`.
    function test_C5a_unsetCdp_makesRecallUnreachable_andNonLeCallerAlwaysRejected() public {
        _cvDeposit(cvCtl, ALICE, STAKE);
        assertEq(cvCtl.cdpContract(), address(0), "Cdp unset");
        assertEq(cvCtl.liquidationEngine(), address(0), "so the LE resolves to nothing");

        uint256 principalBefore = cvCtl.depositPrincipal(ALICE);
        uint256 sharesBefore = cvCtl.balanceOf(ALICE);

        // (c) Unset ⇒ EVERY caller is rejected, the real engine included.
        vm.prank(CS3_LE);
        vm.expectRevert(CuratorVault.NotLiquidationEngine.selector);
        cvCtl.repayUserDebt(ALICE, STAKE);

        vm.prank(ALICE);
        vm.expectRevert(CuratorVault.NotLiquidationEngine.selector);
        cvCtl.repayUserDebt(ALICE, STAKE);

        assertEq(cvCtl.depositPrincipal(ALICE), principalBefore, "no basis moved");
        assertEq(cvCtl.balanceOf(ALICE), sharesBefore, "no shares burned");

        // (a) A non-LE caller is still rejected once the Cdp IS wired — even
        //     the vault owner, who under the old design chose the address.
        vm.prank(OWNER);
        cvCtl.setCdpContract(address(cdp));
        assertEq(cvCtl.liquidationEngine(), CS3_LE, "gate now resolves");

        vm.prank(ALICE);
        vm.expectRevert(CuratorVault.NotLiquidationEngine.selector);
        cvCtl.repayUserDebt(ALICE, STAKE);

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotLiquidationEngine.selector);
        cvCtl.repayUserDebt(ALICE, STAKE);
        assertEq(cvCtl.balanceOf(ALICE), sharesBefore, "still no shares burned");
    }

    /// @dev Unset Cdp ⇒ the poke short-circuits silently: the withdrawal must
    ///      succeed and the position's accrual state must be untouched by the
    ///      exit itself. (Its economic consequence is the control leg of the R4
    ///      test above.)
    function test_C5a_unsetCdp_pokeIsSilentNoOp() public {
        uint256 pid = _openCovered(cvCtl, ALICE);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 pendingBefore = _pending(pid);

        skip(WINDOW);
        uint256 shares = cvCtl.balanceOf(ALICE);
        uint256 assetsBefore = pairedTok.balanceOf(ALICE);
        vm.prank(ALICE);
        cvCtl.redeem(shares, ALICE, ALICE);

        assertGt(pairedTok.balanceOf(ALICE) - assetsBefore, 0, "the exit delivered");
        assertEq(_pending(pid), pendingBefore, "no poke fired: the window is still un-accrued");
    }

    // =================================================================
    // 10. F3 — `coverageOf` IS A PURE FLOW LEDGER: NO EXTERNAL CALL AT ALL
    //
    //     OWNER RULING 2026-09-07. `coverageOf` used to be
    //     `min(_boundedClaim(shares), depositPrincipal[user])`, where the claim
    //     term walked `withdrawQueue`. Measurement (`test/CS3CoverageGas.t.sol`)
    //     showed that past THREE real DeploymentVault venues that walk never
    //     completes inside `Cdp.VENUE_VIEW_GAS_LIMIT` — it breaks at
    //     `VENUE_PROBE_GAS_FLOOR` and prices coverage off a stale cache. The
    //     mark was not detecting losses, it was laundering a cache. It is now
    //     `depositPrincipal[user]`: one SLOAD.
    //
    //     This is the detector that stops the walk being reintroduced. A mock
    //     venue that reverts on EVERY call — `balanceOf` included, which is what
    //     the old `_venueAssets` probe hit first — sits in the withdrawQueue
    //     holding a real position. Anything reaching for a venue valuation
    //     fails loudly here.
    // =================================================================

    function test_F3_coverageOf_makesNoExternalCall_hostileVenueIsIrrelevant() public {
        CuratorVault v = _newCuratorVault(address(pairedTok), bytes32("nocall"));
        registry.list(address(v));
        RevertOnEveryCallVenue bad = new RevertOnEveryCallVenue(IERC20(address(pairedTok)));

        vm.prank(OWNER);
        v.submitCap(address(bad), type(uint128).max);
        skip(CV_TIMELOCK);
        v.acceptCap(address(bad));
        address[] memory q = new address[](1);
        q[0] = address(bad);
        vm.prank(OWNER);
        v.setSupplyQueue(q);

        // Deposit while the venue still behaves, so it holds REAL value and a
        // valuation walk would have something to (fail to) read.
        _cvDeposit(v, ALICE, STAKE);
        assertEq(v.depositPrincipal(ALICE), STAKE, "basis recorded");
        assertEq(v.withdrawQueueLength(), 1, "the hostile venue is in the queue");

        // Arm it. From here EVERY call into it reverts, `balanceOf` included.
        bad.setHostile(true);
        (bool alive,) = address(bad).staticcall(
            abi.encodeWithSignature("balanceOf(address)", address(v))
        );
        assertFalse(alive, "the venue is armed: every call into it reverts");

        // The coverage read is completely indifferent: it never leaves the
        // contract. Asserted twice over — the value is exact, AND the call is
        // far too cheap for any venue probe to be hiding inside it (the
        // cheapest possible mock probe measured ~11,700 cold, a real
        // DeploymentVault ~32,300 — see test/CS3CoverageGas.t.sol).
        uint256 g0 = gasleft();
        uint256 cov = v.coverageOf(ALICE);
        uint256 used = g0 - gasleft();
        assertEq(cov, STAKE, "coverageOf is depositPrincipal, hostile venue or not");
        assertLt(used, 5_000, "coverageOf must be a single SLOAD, not a venue walk");

        // And under the exact envelope Cdp uses, with the venue still hostile.
        (bool ok, bytes memory ret) = address(v).staticcall{gas: 150_000}(
            abi.encodeWithSelector(v.coverageOf.selector, ALICE)
        );
        assertTrue(ok, "coverageOf must not revert under the Cdp envelope");
        assertEq(abi.decode(ret, (uint256)), STAKE, "and must return the full basis");

        // Contrast, so the fixture is provably not vacuous: everything that DOES
        // value venues degrades that position to zero.
        assertEq(v.totalAssets(), v.idleLedger(), "the hostile venue values to 0 everywhere else");
    }

    /// @notice THE ACCEPTED TRADEOFF, MADE EXECUTABLE (owner ruling 2026-09-07).
    ///         With no mark there is no valuation in `coverageOf`, so an
    ///         UNREALIZED loss is INVISIBLE: the venue halves, nobody exits, and
    ///         coverage still reads the full deposited principal. That is an
    ///         error on the FREE side, accepted knowingly.
    ///
    ///         THIS TEST IS A GAP MARKER, NOT A SAFETY PROOF. The intended
    ///         compensating control — exclusion-on-redemption-failure, board
    ///         T6/T10 — IS NOT IMPLEMENTED as of 2026-09-07: `redemptionExposed`
    ///         has one write site, at listing (`CuratorRegistry.sol:401`),
    ///         `isListed` is never cleared anywhere in `contracts/`, and
    ///         `CuratorRegistry.slash` (`:664-697`) touches neither. So nothing
    ///         currently detects an evaporated vault. The assertion below
    ///         therefore encodes a KNOWN OPEN RISK so nobody later "discovers"
    ///         it as a surprise — and so that whoever ships T6/T10 has a test
    ///         that must be INVERTED when the control lands.
    ///
    ///         The other half is real protection and is pinned with it: the
    ///         moment the loss is REALIZED by an exit, the pro-rata debit
    ///         charges it in full.
    function test_F3_acceptedTradeoff_unrealizedLossIsInvisible_realizedLossIsNot() public {
        (CuratorVault v, MockVenue mv) = _lossVault(ALICE, STAKE);
        assertEq(v.coverageOf(ALICE), STAKE, "covered at par");

        _halveVenue(mv, 5_000); // the venue halves; NOBODY exits

        // The mark would have caught this. The flow ledger does not. Stated as
        // an assertion rather than a comment, deliberately.
        assertLt(
            v.convertToAssets(v.balanceOf(ALICE)), STAKE, "the pooled claim really did halve"
        );
        assertEq(
            v.coverageOf(ALICE),
            STAKE,
            "KNOWN OPEN GAP: an UNREALIZED loss is invisible to coverage - the FREE side. "
            "INVERT THIS ASSERTION when exclusion-on-redemption-failure (T6/T10) ships."
        );

        // The other half of the bargain: realizing it charges in full.
        uint256 half = v.balanceOf(ALICE) / 2;
        vm.prank(ALICE);
        v.redeem(half, ALICE, ALICE);
        assertApproxEqAbs(
            v.coverageOf(ALICE), STAKE / 2, 2, "a realized exit retires the full share fraction"
        );
    }

    // =================================================================
    // 11. THE COST-BASIS DEBIT IS PRO-RATA BY SHARES, ROUNDED UP
    //
    //     `DeploymentVaultBase` debits the cost basis by the ASSETS an exit
    //     received (`_reducePrincipal(owner_, assets)`, :424/:445/:626). That
    //     is only correct where assets and shares are interchangeable. A
    //     CuratorVault share price MOVES, so the ported shape is a live defect
    //     one layer up, and it errs on the FREE side: under a loss the assets
    //     figure is SMALLER than the principal the exit actually retired, so
    //     principal is left HIGH and coverage outlives the capital backing it.
    //
    //     `CuratorVault._debitPrincipalProRata` replaces it with
    //     `mulDiv(principal, sharesBurned, sharesBefore, Ceil)` — no `min`
    //     against an assets term, because that variant (the sibling lane's
    //     `CuratorAllocator.sol:318`) selects the assets term under loss and
    //     RATCHETS principal-per-share upward without bound.
    // =================================================================

    /// @dev A CuratorVault with one loss-capable venue, funded by `who`.
    function _lossVault(address who, uint256 amount)
        internal
        returns (CuratorVault v, MockVenue mv)
    {
        v = _newCuratorVault(address(pairedTok), bytes32("loss"));
        registry.list(address(v));
        mv = new MockVenue(IERC20(address(pairedTok)));

        vm.startPrank(OWNER);
        v.submitCap(address(mv), type(uint128).max);
        vm.stopPrank();
        skip(CV_TIMELOCK);
        v.acceptCap(address(mv));
        address[] memory q = new address[](1);
        q[0] = address(mv);
        vm.prank(OWNER);
        v.setSupplyQueue(q);

        _cvDeposit(v, who, amount);
    }

    /// @dev Burn `bps` of the venue's underlying — a REAL loss, so the vault's
    ///      share price falls and every exit after it returns fewer assets than
    ///      the shares it retires.
    function _halveVenue(MockVenue mv, uint256 bps) internal {
        mv.takeLoss((pairedTok.balanceOf(address(mv)) * bps) / 10_000);
    }

    /// @notice THE AUM LANE'S BUG, IN THIS HOUSE. A FULL exit at a loss must
    ///         leave ZERO basis. Under subtract-by-assets a 50% loss returns
    ///         50% of the principal in assets, so `depositPrincipal` lands at
    ///         50% of the deposit on an EMPTIED position — residual coverage
    ///         backed by nothing at all.
    function test_proRata_fullExitAtLoss_leavesZeroPrincipal() public {
        (CuratorVault v, MockVenue mv) = _lossVault(ALICE, STAKE);
        assertEq(v.depositPrincipal(ALICE), STAKE, "basis at entry");

        _halveVenue(mv, 5_000); // -50%

        uint256 shares = v.balanceOf(ALICE);
        uint256 assetsBefore = pairedTok.balanceOf(ALICE);
        vm.prank(ALICE);
        v.redeem(shares, ALICE, ALICE);

        uint256 received = pairedTok.balanceOf(ALICE) - assetsBefore;
        assertLt(received, STAKE, "the exit really did realize a loss");
        assertEq(v.balanceOf(ALICE), 0, "position emptied");
        assertEq(v.depositPrincipal(ALICE), 0, "NO RESIDUE on an emptied position");
        assertEq(v.coverageOf(ALICE), 0, "and therefore no coverage");
    }

    /// @notice THE RATCHET. Repeated partial exit-and-re-enter across losses
    ///         must never raise principal-per-share. `min(assets, proRata)`
    ///         does exactly that (1.0 -> 1.5 -> 2.5 measured on the sibling
    ///         lane); pure pro-rata cannot, because the debit is defined on the
    ///         share ledger and is independent of the asset price.
    function testFuzz_proRata_repeatedLossExitReentry_neverRatchetsBasisPerShare(
        uint16 lossBps,
        uint8 rounds
    ) public {
        uint256 loss = uint256(lossBps) % 3_000; // 0-30% per round
        uint256 n = (uint256(rounds) % 6) + 2; // 2-7 rounds
        (CuratorVault v, MockVenue mv) = _lossVault(ALICE, STAKE);

        uint256 startRatio = (v.depositPrincipal(ALICE) * 1e18) / v.balanceOf(ALICE);

        for (uint256 i = 0; i < n; i++) {
            _halveVenue(mv, loss);
            uint256 half = v.balanceOf(ALICE) / 2;
            if (half == 0) break;
            vm.prank(ALICE);
            v.redeem(half, ALICE, ALICE);

            if (v.balanceOf(ALICE) == 0) break;
            uint256 ratio = (v.depositPrincipal(ALICE) * 1e18) / v.balanceOf(ALICE);
            assertLe(ratio, startRatio, "basis-per-share RATCHETED UP");

            _cvDeposit(v, ALICE, STAKE / 4); // re-enter
        }
        // Whatever the path, a final full exit still lands exactly on zero.
        uint256 rest = v.balanceOf(ALICE);
        if (rest > 0) {
            vm.prank(ALICE);
            v.redeem(rest, ALICE, ALICE);
        }
        assertEq(v.depositPrincipal(ALICE), 0, "full exit zeroes the basis, always");
    }

    /// @notice The debit is keyed on the EXITING owner's own share balance, so
    ///         one depositor realizing a loss cannot move another's basis. (The
    ///         pooled loss still lands on the survivor's SHARE PRICE, which is
    ///         the `min(claim, principal)` term's job, not the ledger's.)
    function test_proRata_oneUserExitsAtLoss_theOthersBasisIsUntouched() public {
        (CuratorVault v, MockVenue mv) = _lossVault(ALICE, STAKE);
        _cvDeposit(v, BOB, STAKE);

        uint256 bobPrincipal = v.depositPrincipal(BOB);
        uint256 bobShares = v.balanceOf(BOB);

        _halveVenue(mv, 4_000);

        // Hoisted: an argument-position `balanceOf` would consume the prank.
        uint256 aliceShares = v.balanceOf(ALICE);
        vm.prank(ALICE);
        v.redeem(aliceShares, ALICE, ALICE);

        assertEq(v.depositPrincipal(ALICE), 0, "the exiting user is zeroed");
        assertEq(v.depositPrincipal(BOB), bobPrincipal, "BOB's basis is untouched");
        assertEq(v.balanceOf(BOB), bobShares, "BOB's shares are untouched");
    }

    /// @notice ROUNDING DIRECTION. `Ceil` means many small exits drain the
    ///         basis slightly FAST — the CHARGE side. `Floor` would leave it
    ///         high, which is free coverage. Asserted as a strict inequality
    ///         against the exact rational, so a silent flip to `Floor` fails.
    function test_proRata_manyTinyExits_drainBasisFastNeverSlow() public {
        (CuratorVault v,) = _lossVault(ALICE, STAKE);

        uint256 sharesAtStart = v.balanceOf(ALICE);
        uint256 burnedTotal;
        for (uint256 i = 0; i < 20; i++) {
            uint256 burn = v.balanceOf(ALICE) / 97; // deliberately non-dividing
            if (burn == 0) break;
            vm.prank(ALICE);
            v.redeem(burn, ALICE, ALICE);
            burnedTotal += burn;
        }
        assertGt(burnedTotal, 0, "the loop must actually have exited something");

        // Exact rational basis had every step rounded to the true real number.
        uint256 exactRemaining = (STAKE * (sharesAtStart - burnedTotal)) / sharesAtStart;
        assertLe(
            v.depositPrincipal(ALICE),
            exactRemaining,
            "Ceil: the basis must never sit ABOVE the exact pro-rata remainder"
        );
        // And it never over-drains catastrophically: bounded by one wei per exit.
        assertGe(v.depositPrincipal(ALICE) + 20, exactRemaining, "drift is <= 1 wei per exit");
    }

    /// @notice The LE recall path takes the SAME debit rule. A recall that
    ///         burns the user's whole balance zeroes the basis exactly, at a
    ///         loss, even on a paired instance where the Transmuter fee makes
    ///         the CDT delivered strictly less than the value consumed.
    function test_proRata_recallBurningWholeBalanceAtLoss_zeroesPrincipal() public {
        (CuratorVault v, MockVenue mv) = _lossVault(ALICE, STAKE);
        vm.prank(OWNER);
        v.setCdpContract(address(cdp));

        _halveVenue(mv, 5_000);

        vm.prank(CS3_LE);
        v.repayUserDebt(ALICE, type(uint128).max); // capped to the pooled claim

        assertEq(v.balanceOf(ALICE), 0, "the recall consumed the whole position");
        assertEq(v.depositPrincipal(ALICE), 0, "and the basis with it, exactly");
    }
}
