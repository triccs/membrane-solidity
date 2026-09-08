// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CdpTest, MockTransmuterPegSwap} from "./Cdp.t.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {ICarryCoverage, ICanonicalVenueSource} from "../contracts/interfaces/ICarryCoverage.sol";
import {IDeployableVenue} from "../contracts/interfaces/IDeployableVenue.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

/// @notice Carry-spine Cdp-side zero-rating (CS-1/CS-2,
///         docs/CARRY-SPINE-DESIGN.md §2/§4): coverage-scaled accrual over
///         canonical venues, the min(now, at-last-accrual) anti-retro clamp,
///         the per-owner-per-venue single-position coverage stamp, the
///         SET-ONCE factory wire, and the charge-side failure fallbacks
///         (revert / gas-bomb / non-canonical / unwired ⇒ zero coverage,
///         never a DoS).
/// @dev    Reuses the CdpTest harness (oracle @1e18, ATOM genesis
///         collateral, 5%/yr base rate, zero SystemDiscounts). Mocks below
///         make the suite independent of DeploymentVaultFactory /
///         DeploymentVaultBase, which other work streams own.
///
///         NOTE on the fixed-rate case: the task spec asked for a
///         CdpFixedRate.DebtSplit variant; fixed-rate borrowing was pruned
///         from this base entirely (owner ruling, commit 2245f9e9 — no
///         CdpFixedRate/DebtSplit symbol exists). The surviving second pool
///         is the PEG variable pool (`increaseDebt(..., pegDebt=true)`), and
///         CS-2 scales BOTH pools' gross interest — covered by
///         `test_pegPool_alsoZeroRated`.
///
///         Timestamp discipline: `skip()` only (never repeated `vm.warp`)
///         per the via_ir warp-folding trap.

/// @notice Settable stand-in for DeploymentVaultFactory's
///         ICanonicalVenueSource surface. `canonicalVenue` is the AND of
///         both flags, mirroring the real factory (a non-factory vault can
///         never be canonical).
contract MockCanonicalFactory is ICanonicalVenueSource {
    mapping(address => bool) internal _isFactory;
    mapping(address => bool) internal _isCanonical;

    function setFactoryVault(address vault, bool ok) external {
        _isFactory[vault] = ok;
    }

    function setCanonical(address vault, bool ok) external {
        _isCanonical[vault] = ok;
    }

    function isFactoryVault(address vault) external view returns (bool) {
        return _isFactory[vault];
    }

    function canonicalVenue(address vault) external view returns (bool) {
        return _isFactory[vault] && _isCanonical[vault];
    }
}

/// @notice Coverage venue implementing ICarryCoverage plus the
///         IDeployableVenue probe surface `registerDeploymentVenue` needs.
///         `coverageOf` has a revert mode and an unbounded-gas mode so the
///         150k-gas charge-side fallback can be asserted.
contract MockCoverageVenue is ICarryCoverage, IDeployableVenue {
    enum Mode {
        Normal,
        Revert,
        GasBomb
    }

    Mode public mode;
    mapping(address => uint256) internal _coverage;
    mapping(address => uint256) internal _principal;
    mapping(address => uint256) internal _retrievable;

    function setMode(Mode m) external {
        mode = m;
    }

    function setCoverage(address user, uint256 c) external {
        _coverage[user] = c;
    }

    function setPrincipal(address user, uint256 p) external {
        _principal[user] = p;
    }

    function setRetrievable(address user, uint256 r) external {
        _retrievable[user] = r;
    }

    function coverageOf(address user) external view returns (uint256) {
        if (mode == Mode.Revert) revert("coverageOf: hostile");
        if (mode == Mode.GasBomb) {
            uint256 x = 1;
            for (uint256 i = 0;; ++i) {
                x = uint256(keccak256(abi.encode(x, i)));
                if (x == 0) return x; // unreachable; keeps the loop alive
            }
        }
        return _coverage[user];
    }

    function depositPrincipal(address user) external view returns (uint256) {
        return _principal[user];
    }

    function retrievableCdt(address user) external view returns (uint256) {
        return _retrievable[user];
    }

    function repayUserDebt(address, uint256) external pure returns (uint256) {
        revert("repayUserDebt: not exercised here");
    }
}

/// @notice Minimal stand-in for the `CuratorRegistry` surface
///         `DeploymentVaultFactory.canonicalVenue` consults under CS-3
///         containment (`isListed` + `redemptionExposed`, see
///         `DeploymentVaultFactory.ICuratorContainment`).
/// @dev    Used ONLY by `CarrySpineWithdrawPokeTest` below to keep the R4
///         DeploymentVault-layer regression executable — see the note on that
///         contract. The real predicate (against the real `CuratorRegistry`,
///         with a real `CuratorVault`) is exercised in
///         `test/CS3Containment.t.sol`.
contract MockContainmentRegistry {
    mapping(address => bool) public isListed;
    mapping(address => bool) public redemptionExposed;

    function setListed(address v, bool ok) external { isListed[v] = ok; }
    function setExposed(address v, bool ok) external { redemptionExposed[v] = ok; }
}

contract CarrySpineTest is CdpTest {
    MockCanonicalFactory internal factory;
    MockCoverageVenue internal venue;

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant DEBT = 100e18;
    uint256 internal constant WINDOW = 30 days;

    event CoverageApplied(uint256 indexed positionId, uint256 coverage, uint256 principalDebt);

    function setUp() public override {
        super.setUp();
        factory = new MockCanonicalFactory();
        venue = new MockCoverageVenue();
        factory.setFactoryVault(address(venue), true);
        factory.setCanonical(address(venue), true);
        venue.setRetrievable(ALICE, 1); // register probe passes
        venue.setRetrievable(BOB, 1);
        venue.setRetrievable(LIQ, 1);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _pending(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    function _totalAccrued(uint256 pid) internal view returns (uint256 ta) {
        (,,, ta,,) = cdp.position(pid);
    }

    function _borrow(address user, uint256 pid, uint256 amount) internal {
        vm.prank(user);
        cdp.increaseDebt(pid, ATOM, amount);
    }

    function _wireFactory() internal {
        vm.prank(OWNER);
        cdp.setDeploymentVaultFactory(address(factory));
    }

    function _register(address user, uint256 pid, address v) internal {
        vm.prank(user);
        cdp.registerDeploymentVenue(pid, v, DEBT);
    }

    /// @notice Standard covered borrower: deposit + borrow + venue registered
    ///         with `cov` coverage. Factory must already be wired (or not —
    ///         per the test's point).
    function _openCovered(address user, uint256 cov) internal returns (uint256 pid) {
        pid = _depositAtom(user, COLLAT);
        _borrow(user, pid, DEBT);
        _register(user, pid, address(venue));
        venue.setCoverage(user, cov);
    }

    /// @notice Baseline borrower: identical deposit/borrow, no venue.
    function _openBaseline(address user) internal returns (uint256 pid) {
        pid = _depositAtom(user, COLLAT);
        _borrow(user, pid, DEBT);
    }

    // -----------------------------------------------------------------
    // 1. Baseline — factory unwired ⇒ unchanged full-rate behavior
    //
    // MIGRATED for CS-3 containment (docs/CS3-CONTAINMENT-DESIGN.md ruling
    // C1). The original test registered the venue with the factory UNWIRED and
    // asserted both windows charged in full. `registerDeploymentVenue` STEP 4b
    // now fails CLOSED on an unwired factory, so that registration reverts
    // before any accrual can be observed. The original intent — "an unwired
    // factory buys no discount, behaviour is the plain full-rate baseline" —
    // is preserved as the strictly STRONGER pair below: the pointer cannot be
    // created at all, and the resulting position accrues exactly the
    // uncovered baseline in both windows.
    // -----------------------------------------------------------------

    function test_baseline_unwiredFactory_registrationRejected_andFullInterest() public {
        uint256 pid = _depositAtom(ALICE, COLLAT);
        _borrow(ALICE, pid, DEBT);
        venue.setCoverage(ALICE, 2 * DEBT); // coverage high, and irrelevant

        // Hard gate: no factory ⇒ the venue pointer is refused outright.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.VenueNotCoverageEligible.selector, address(venue))
        );
        cdp.registerDeploymentVenue(pid, address(venue), DEBT);
        assertEq(cdp.deployedToLength(pid), 0, "no pointer created");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), 0, "no stamp taken");

        // ...and the position therefore accrues the plain full rate in BOTH
        // windows — the original assertion, unchanged.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0, "interest accrues at the full rate");

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w2 = _pending(pid) - w1;
        assertEq(w2, w1, "unwired factory: second window charged in full too");
        assertEq(_totalAccrued(pid), _pending(pid), "total mirrors pending (no repay)");
        assertEq(cdp.positionCoverage(pid), 0, "unwired factory => zero coverage");
    }

    // -----------------------------------------------------------------
    // 2. Full coverage — two-accrual pattern; min() charges the first window
    // -----------------------------------------------------------------

    function test_fullCoverage_zeroSecondWindow_firstWindowCharged() public {
        _wireFactory();
        uint256 pidA = _openCovered(ALICE, 2 * DEBT);
        uint256 pidB = _openBaseline(BOB);

        // Window 1: snapshot was 0 ⇒ min(covNow, 0) = 0 ⇒ FULL charge,
        // identical to the uncovered baseline (the anti-retro rule).
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pidA));
        cdp.accrue(BOB, _idArr(pidB));
        uint256 a1 = _pending(pidA);
        assertGt(a1, 0, "pre-snapshot window is charged");
        assertEq(a1, _pending(pidB), "window 1 equals uncovered baseline");

        // Window 2: snapshot warmed ⇒ min(cov, cov) >= principal ⇒ zero.
        skip(WINDOW);
        vm.expectEmit(true, false, false, true, address(cdp));
        emit CoverageApplied(pidA, 2 * DEBT, DEBT);
        cdp.accrue(ALICE, _idArr(pidA));
        assertEq(_pending(pidA), a1, "fully covered window accrues zero");

        cdp.accrue(BOB, _idArr(pidB));
        assertEq(_pending(pidB), 2 * a1, "baseline keeps paying");
    }

    // -----------------------------------------------------------------
    // 3. Partial coverage — exactly the uncovered fraction
    // -----------------------------------------------------------------

    function test_partialCoverage_halfPrincipal_halfInterest() public {
        _wireFactory();
        uint256 pidA = _openCovered(ALICE, DEBT / 2);
        uint256 pidB = _openBaseline(BOB);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pidA));
        cdp.accrue(BOB, _idArr(pidB));
        uint256 a1 = _pending(pidA);
        uint256 b1 = _pending(pidB);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pidA));
        cdp.accrue(BOB, _idArr(pidB));
        uint256 aDelta = _pending(pidA) - a1;
        uint256 bDelta = _pending(pidB) - b1;

        // gross * (P - P/2) / P — mulRatio floors, allow 1 wei.
        assertApproxEqAbs(aDelta, bDelta / 2, 1, "half coverage charges half");
        assertLt(aDelta, bDelta, "strictly discounted");
    }

    // -----------------------------------------------------------------
    // 4. Retro-gaming blocked — late coverage cannot zero the elapsed window
    // -----------------------------------------------------------------

    function test_retroCoverage_elapsedWindowStillCharged() public {
        _wireFactory();
        uint256 pidA = _openBaseline(ALICE);
        uint256 pidB = _openBaseline(BOB);

        // 30d elapse with NO coverage. Then ALICE registers + sets high
        // coverage and pokes accrual — the snapshot was 0, so min() charges
        // the whole elapsed window at the full rate.
        skip(WINDOW);
        _register(ALICE, pidA, address(venue));
        venue.setCoverage(ALICE, 10 * DEBT);

        cdp.accrue(ALICE, _idArr(pidA));
        cdp.accrue(BOB, _idArr(pidB));
        assertGt(_pending(pidA), 0, "elapsed window charged");
        assertEq(_pending(pidA), _pending(pidB), "late coverage buys nothing retroactively");
    }

    // -----------------------------------------------------------------
    // 5. Coverage drop — the drop window is charged in full
    // -----------------------------------------------------------------

    function test_coverageDrop_windowChargedInFull() public {
        _wireFactory();
        uint256 pid = _openCovered(ALICE, 2 * DEBT);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // warm snapshot (full charge W)
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // covered steady state: zero
        assertEq(_pending(pid), w1, "steady covered window is free");

        // Coverage vanishes (simulated withdraw). covNow = 0 ⇒
        // min(0, snapshot) = 0 ⇒ full charge for the window.
        venue.setCoverage(ALICE, 0);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w3 = _pending(pid) - w1;
        assertEq(w3, w1, "post-drop window charged in full (equal duration)");
    }

    // -----------------------------------------------------------------
    // 6. Non-canonical venue never covers
    //
    // MIGRATED for CS-3 containment. The original flipped the venue
    // non-canonical BEFORE registering; STEP 4b now rejects that registration
    // outright, so the accrual-side assertion was unreachable. Both halves of
    // the two-layer gate (docs/CS3-CONTAINMENT-DESIGN.md §3) are now asserted
    // in one test, and the original "full interest both windows" claim is kept
    // verbatim on the soft-gate half.
    // -----------------------------------------------------------------

    function test_nonCanonicalVenue_neverCovers() public {
        _wireFactory();

        uint256 pid = _depositAtom(ALICE, COLLAT);
        _borrow(ALICE, pid, DEBT);

        // (a) HARD gate at registration: not canonical ⇒ no pointer.
        factory.setCanonical(address(venue), false); // factory-minted, not canonical
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.VenueNotCoverageEligible.selector, address(venue))
        );
        cdp.registerDeploymentVenue(pid, address(venue), DEBT);
        assertEq(cdp.deployedToLength(pid), 0, "no pointer created");

        // (b) SOFT gate at accrual: register while canonical, then revoke. The
        //     predicate is re-read live at every accrual, so the position pays
        //     full interest in both windows exactly as the original asserted.
        factory.setCanonical(address(venue), true);
        _register(ALICE, pid, address(venue));
        venue.setCoverage(ALICE, 2 * DEBT);
        factory.setCanonical(address(venue), false);
        assertEq(cdp.positionCoverage(pid), 0, "revoked venue contributes zero coverage");

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - w1, w1, "non-canonical: full interest both windows");
    }

    // -----------------------------------------------------------------
    // 7. Hostile coverageOf — revert and gas-bomb both degrade to zero
    // -----------------------------------------------------------------

    function test_revertingCoverageOf_treatedAsZero_noDoS() public {
        _wireFactory();
        uint256 pid = _openCovered(ALICE, 2 * DEBT);
        venue.setMode(MockCoverageVenue.Mode.Revert);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // must not revert
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // still must not revert
        assertEq(_pending(pid) - w1, w1, "reverting venue = zero coverage, full charge");
    }

    function test_gasBombCoverageOf_cappedAt150k_treatedAsZero() public {
        _wireFactory();
        uint256 pid = _openCovered(ALICE, 2 * DEBT);
        venue.setMode(MockCoverageVenue.Mode.GasBomb);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // 150k cap contains the bomb
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - w1, w1, "gas-bomb venue = zero coverage, full charge");
    }

    // -----------------------------------------------------------------
    // 8. Double-cover blocked — one stamp per owner per venue; stamp moves
    // -----------------------------------------------------------------

    function test_doubleCover_blocked_thenStampMoves() public {
        _wireFactory();
        venue.setCoverage(ALICE, 2 * DEBT);

        uint256 pid1 = _depositAtom(ALICE, COLLAT);
        _borrow(ALICE, pid1, DEBT);
        uint256 pid2 = _depositAtom(ALICE, COLLAT);
        _borrow(ALICE, pid2, DEBT);

        _register(ALICE, pid1, address(venue)); // FIRST registrant takes the stamp
        _register(ALICE, pid2, address(venue)); // pointer ok, stamp NOT moved
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), pid1, "first registrant holds the stamp");

        // Warm both snapshots.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid1));
        cdp.accrue(ALICE, _idArr(pid2));
        uint256 p1w1 = _pending(pid1);
        uint256 p2w1 = _pending(pid2);
        assertEq(p1w1, p2w1, "warm-up window full for both");

        // Window 2: only the stamped position is discounted.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid1));
        cdp.accrue(ALICE, _idArr(pid2));
        assertEq(_pending(pid1), p1w1, "stamped position: covered window free");
        assertEq(_pending(pid2), 2 * p2w1, "unstamped position: full charge");

        // Move the stamp: deregister pid1 (clears), re-register on pid2.
        vm.startPrank(ALICE);
        cdp.deregisterDeploymentVenue(pid1, address(venue));
        cdp.deregisterDeploymentVenue(pid2, address(venue)); // stale unstamped pointer
        cdp.registerDeploymentVenue(pid2, address(venue), DEBT);
        vm.stopPrank();
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), pid2, "stamp moved to pid2");

        // pid2 warms (snapshot was 0-coverage), then goes free.
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid2));
        uint256 p2w3 = _pending(pid2);
        assertEq(p2w3, 3 * p2w1, "warm-up window still charged");
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid2));
        assertEq(_pending(pid2), p2w3, "pid2 now discountable: covered window free");
    }

    // -----------------------------------------------------------------
    // 9. Stamp clearing — deregister and engine ban both release it
    // -----------------------------------------------------------------

    function test_deregister_clearsStamp() public {
        _wireFactory();
        uint256 pid = _openCovered(ALICE, DEBT);
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), pid);

        vm.prank(ALICE);
        cdp.deregisterDeploymentVenue(pid, address(venue));
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), 0, "deregister clears the stamp");
    }

    function test_markVenueLiquidationFailed_clearsStamp() public {
        _wireFactory();
        uint256 pid = _openCovered(ALICE, DEBT);
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), pid);

        vm.prank(address(mEngine)); // engine role (onlyEngine)
        cdp.markVenueLiquidationFailed(pid, address(venue));
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), 0, "engine ban clears the stamp");
        assertEq(cdp.deployedToLength(pid), 0, "pointer removed with the stamp");
    }

    // -----------------------------------------------------------------
    // 10. setDeploymentVaultFactory — onlyOwner, non-zero, SET-ONCE
    // -----------------------------------------------------------------

    function test_setDeploymentVaultFactory_gates() public {
        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        cdp.setDeploymentVaultFactory(address(factory));

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setDeploymentVaultFactory(address(0));

        vm.prank(OWNER);
        cdp.setDeploymentVaultFactory(address(factory));
        assertEq(address(cdp.deploymentVaultFactory()), address(factory));

        vm.prank(OWNER);
        vm.expectRevert(Cdp.DeploymentVaultFactoryAlreadyWired.selector);
        cdp.setDeploymentVaultFactory(address(this));
    }

    // -----------------------------------------------------------------
    // 11. Peg-pool debt is zero-rated too (CS-2 spans both pools)
    //
    // The spec's fixed-rate variant (CdpFixedRate.DebtSplit) is impossible
    // on this base: fixed-rate borrowing was pruned by owner ruling (commit
    // 2245f9e9). The surviving second pool is the peg variable pool.
    // -----------------------------------------------------------------

    function test_pegPool_alsoZeroRated() public {
        _wireFactory();
        // Peg borrows revert `TransmuterNotWired` without a peg Transmuter.
        MockTransmuterPegSwap pegTm = new MockTransmuterPegSwap();
        vm.prank(OWNER);
        cdp.setTransmuterForPeg(address(pegTm));

        uint256 pid = _depositAtom(ALICE, COLLAT);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, DEBT, true); // 100% into the peg pool
        _register(ALICE, pid, address(venue));
        venue.setCoverage(ALICE, 2 * DEBT);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0, "peg segments accrue while snapshot cold");

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), w1, "covered peg-pool window accrues zero");
    }

    // -----------------------------------------------------------------
    // 12. Fuzz — claim 3 (no negative carry): discounted <= baseline,
    //     zero at full coverage, monotone non-increasing in coverage,
    //     and exactly the uncovered fraction (mulRatio floor).
    // -----------------------------------------------------------------

    function testFuzz_coverageDiscount_noNegativeCarry(uint256 covSeed, uint256 warpSeed) public {
        uint256 covHi = bound(covSeed, 0, 2 * DEBT);
        uint256 covLo = covHi / 2;
        uint256 window = bound(warpSeed, 1 hours, 365 days);

        _wireFactory();
        uint256 pidHi = _openCovered(ALICE, covHi);
        uint256 pidLo = _openCovered(BOB, covLo);
        uint256 pidBase = _openBaseline(LIQ);

        // Warm-up window: everyone pays full; snapshots stamped.
        skip(window);
        cdp.accrue(ALICE, _idArr(pidHi));
        cdp.accrue(BOB, _idArr(pidLo));
        cdp.accrue(LIQ, _idArr(pidBase));
        uint256 hi1 = _pending(pidHi);
        uint256 lo1 = _pending(pidLo);
        uint256 base1 = _pending(pidBase);
        assertEq(hi1, base1, "warm-up window undiscounted");
        assertEq(lo1, base1, "warm-up window undiscounted");

        // Measured window: coverage constant at both endpoints.
        skip(window);
        cdp.accrue(ALICE, _idArr(pidHi));
        cdp.accrue(BOB, _idArr(pidLo));
        cdp.accrue(LIQ, _idArr(pidBase));
        uint256 dHi = _pending(pidHi) - hi1;
        uint256 dLo = _pending(pidLo) - lo1;
        uint256 dBase = _pending(pidBase) - base1;

        assertGt(dBase, 0, "baseline window accrues");
        assertLe(dHi, dBase, "no coverage level increases the charge");
        assertLe(dLo, dBase, "no coverage level increases the charge");
        assertLe(dHi, dLo, "monotone non-increasing in coverage");

        if (covHi >= DEBT) {
            assertEq(dHi, 0, "full coverage at both endpoints = zero interest");
        } else {
            // Exact uncovered-fraction charge: gross identical across the
            // three positions, SystemDiscounts zero, so the discounted
            // figure is mulRatio(baseline, P - cov, P) to the wei.
            assertEq(
                dHi,
                MembraneMath.mulRatio(dBase, DEBT - covHi, DEBT),
                "charge = exactly the uncovered fraction"
            );
        }
        if (covLo < DEBT) {
            assertEq(dLo, MembraneMath.mulRatio(dBase, DEBT - covLo, DEBT));
        }
    }
}

/// @notice R4 (owner ruling 2026-09-06, carry-spine risk review). Wires a REAL
///         `DeploymentVault4626` minted by a REAL `DeploymentVaultFactory` to a
///         REAL `Cdp`, which nothing in the suite did before: `CarrySpineTest`
///         above stubs the venue, and the DeploymentVault battery stubs the Cdp
///         with a code-less EOA. Only the real pair exercises the interaction
///         this hardening is about.
///
///         The defect: `Cdp.accrue` is permissionless (Cdp.sol:2359) but no
///         venue deposit/withdraw routes through `CdpRouter`, so an EOA could
///         not atomically settle its covered window before shrinking coverage.
///         STEP 1b charges a window at `min(coverage now, coverage at last
///         accrual)` (Cdp.sol:4138-4150), so a withdraw landing first
///         retro-charges the WHOLE elapsed window at the post-withdraw
///         coverage — up to a full window of avoidance-rate interest on
///         coverage the borrower actually had. The fix auto-pokes `accrue`
///         ahead of `withdraw`/`redeem` (DeploymentVaultBase
///         `pokeCoverageAccrual`).
///
///         CS-3 MIGRATION NOTE (docs/CS3-CONTAINMENT-DESIGN.md ruling C3). The
///         DeploymentVault leg of `canonicalVenue` is retired, so a real
///         `DeploymentVault4626` can no longer be registered as a coverage
///         venue against a production `CuratorRegistry` (it is not a
///         CuratorVaultFactory instance, so `list()` refuses it). To keep this
///         R4 regression — which is about `DeploymentVaultBase`'s
///         `pokeCoverageAccrual`, NOT about the containment predicate —
///         executable, the factory's containment seam is pointed at a
///         `MockContainmentRegistry` that lists this vault. Nothing about the
///         assertion intent changes: the fixture only restores the
///         registration precondition the original test had for free. The
///         containment predicate itself is asserted for real, against a real
///         `CuratorRegistry` + `CuratorVault`, in `test/CS3Containment.t.sol`
///         — which also carries the CuratorVault-layer twin of this R4 test.
contract CarrySpineWithdrawPokeTest is CdpTest {
    DeploymentVaultFactory internal dvFactory;
    DeploymentVault4626 internal dvImpl;
    MockExternalVenue internal extVenue;
    DeploymentVault4626 internal vault;
    MockContainmentRegistry internal contReg;

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant DEBT = 100e18;
    uint256 internal constant WINDOW = 30 days;
    uint256 internal constant SEED = 10_000e18;
    bytes32 internal constant IMPL_ID = bytes32("erc4626");

    address internal constant CREATOR = address(0xC0DE);

    function setUp() public override {
        super.setUp();

        // The factory's `cdpContract` is IMMUTABLE, so the real Cdp must exist
        // first — hence the derived setUp rather than a shared fixture.
        // `usdc_`/`transmuter_`/`sellWallRouter_` only need to be non-zero:
        // this is a CDT-denominated vault, so the factory hands it
        // `transmuter = address(0)` and no USDC path is ever taken.
        dvFactory = new DeploymentVaultFactory(
            OWNER,
            GOV,
            address(cdt),
            address(newToken), // stand-in "usdc" leg, never used by a CDT vault
            address(0xBEEF), // transmuter (unused for CDT vaults)
            address(0x1E1E), // liquidationEngine
            address(cdp),
            address(0x50AA) // sellWallRouter
        );
        dvImpl = new DeploymentVault4626();
        extVenue = new MockExternalVenue(IERC20(address(cdt)));

        vm.startPrank(OWNER);
        dvFactory.registerImplementation(IMPL_ID, address(dvImpl));
        // CS-1: canonical target, else `canonicalVenue` is false and Cdp never
        // counts the vault's coverage at all.
        dvFactory.registerCanonicalVenueTarget(IMPL_ID, abi.encode(address(extVenue)));
        cdt.mint(CREATOR, SEED);
        cdt.mint(ALICE, 1_000_000e18);
        vm.stopPrank();

        vm.startPrank(CREATOR);
        cdt.approve(address(dvFactory), type(uint256).max);
        vault = DeploymentVault4626(
            dvFactory.createVault(
                IMPL_ID, address(cdt), "dvCDT", "dvCDT", abi.encode(address(extVenue)), SEED
            )
        );
        vm.stopPrank();

        // CS-3: `canonicalVenue` is now the containment conjunction
        // (canonicalCoverageVault ∧ isListed ∧ redemptionExposed). See the
        // migration note on this contract — the mock registry restores the
        // registration precondition so the R4 assertions stay reachable.
        contReg = new MockContainmentRegistry();
        contReg.setListed(address(vault), true);
        contReg.setExposed(address(vault), true);
        vm.startPrank(OWNER);
        dvFactory.setCuratorRegistry(address(contReg));
        dvFactory.registerCanonicalCoverageVault(address(vault));
        cdp.setDeploymentVaultFactory(address(dvFactory));
        vm.stopPrank();
        assertTrue(dvFactory.canonicalVenue(address(vault)), "fixture: venue must be eligible");
    }

    // ---------------- helpers ----------------

    function _pending(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    /// @dev Borrower with a REAL covered position: ATOM collateral, CDT debt,
    ///      `vaultDeposit` CDT parked in the real deployment vault, and the
    ///      vault registered as this position's coverage venue.
    function _openCoveredReal(address user, uint256 vaultDeposit)
        internal
        returns (uint256 pid)
    {
        pid = _depositAtom(user, COLLAT);
        vm.prank(user);
        cdp.increaseDebt(pid, ATOM, DEBT);

        vm.startPrank(user);
        cdt.approve(address(vault), vaultDeposit);
        vault.deposit(vaultDeposit, user);
        vm.stopPrank();

        // `registerDeploymentVenue` probes `retrievableCdt(user) > 0`, so the
        // deposit above has to land first.
        vm.prank(user);
        cdp.registerDeploymentVenue(pid, address(vault), DEBT);
        assertEq(
            cdp.venueCoverageClaimedBy(user, address(vault)), pid, "coverage stamp not taken"
        );
    }

    // ---------------- R4 instance regression ----------------

    /// @notice R4 INSTANCE REGRESSION. A fully covered borrower exits the vault
    ///         one window after the last accrual. Pre-fix the exit shrinks
    ///         coverage to zero with the window still un-accrued, so the next
    ///         accrual charges that ENTIRE window at zero coverage — a full
    ///         window of interest the borrower was covered for. Post-fix the
    ///         withdraw auto-pokes `Cdp.accrue` first and the window settles
    ///         free.
    function test_R4_redeemPokesAccrual_windowNotRetroCharged() public {
        uint256 pid = _openCoveredReal(ALICE, 4 * DEBT);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // warm the snapshot (charged in full)
        uint256 w1 = _pending(pid);
        assertGt(w1, 0, "baseline window must cost something");

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), w1, "covered steady-state window is free");

        skip(WINDOW);
        uint256 shares = vault.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.redeem(shares, ALICE, ALICE); // auto-poke fires here
        assertEq(vault.coverageOf(ALICE), 0, "exit removed all coverage");

        cdp.accrue(ALICE, _idArr(pid));
        assertEq(
            _pending(pid), w1, "exit window must settle at the PRE-withdraw coverage (free)"
        );
    }

    /// @notice Same for the `withdraw` (asset-denominated) leg.
    function test_R4_withdrawPokesAccrual_windowNotRetroCharged() public {
        uint256 pid = _openCoveredReal(ALICE, 4 * DEBT);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 w1 = _pending(pid);
        assertGt(w1, 0);

        skip(WINDOW);
        uint256 maxA = vault.maxWithdraw(ALICE);
        vm.prank(ALICE);
        vault.withdraw(maxA, ALICE, ALICE);

        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), w1, "withdraw window settled at pre-withdraw coverage");
    }

    /// @notice The poke is BEST-EFFORT and must NEVER block a withdrawal: an
    ///         unstamped depositor skips it entirely, and a `Cdp.accrue` that
    ///         reverts degrades to exactly today's behavior (the charge side).
    function test_R4_pokeIsBestEffort_neverBlocksWithdrawal() public {
        // (a) unstamped depositor: no coverage stamp for this vault.
        vm.startPrank(ALICE);
        cdt.approve(address(vault), DEBT);
        vault.deposit(DEBT, ALICE);
        uint256 bal = cdt.balanceOf(ALICE);
        vault.redeem(vault.balanceOf(ALICE), ALICE, ALICE);
        vm.stopPrank();
        assertGt(cdt.balanceOf(ALICE), bal, "unstamped exit still delivered assets");

        // (b) stamped borrower whose `Cdp.accrue` reverts.
        uint256 pid = _openCoveredReal(BOB, 4 * DEBT);
        skip(WINDOW);
        cdp.accrue(BOB, _idArr(pid));
        skip(WINDOW);
        vm.mockCallRevert(
            address(cdp), abi.encodeWithSelector(Cdp.accrue.selector), "accrue exploded"
        );

        // Read the share balance BEFORE pranking: the inner `balanceOf` call
        // would otherwise consume the one-shot prank (see CarryCoverage.t.sol).
        uint256 bobShares = vault.balanceOf(BOB);
        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(BOB);
        vault.redeem(bobShares, BOB, BOB);
        assertGt(cdt.balanceOf(BOB), bobBefore, "a reverting poke must not block the exit");
        vm.clearMockedCalls();
    }

    // ---------------- R4 class detector ----------------

    /// @notice R4 CLASS DETECTOR: no user exit path may leave a stale
    ///         un-accrued covered window. Mechanically — after ANY
    ///         withdraw/redeem, an immediately following `Cdp.accrue` must be a
    ///         NO-OP, because the exit already settled the window. Pre-fix that
    ///         follow-up accrual books a whole window of interest at the
    ///         post-exit coverage for every fuzzed elapsed time and exit size.
    function testFuzz_R4_exitLeavesNoUnaccruedWindow(
        uint256 elapsedSeed,
        uint256 fracSeed,
        bool useRedeem
    ) public {
        uint256 elapsed = bound(elapsedSeed, 1 hours, 180 days);
        uint256 frac = bound(fracSeed, 1, 100); // percent of the stake exited

        // Coverage deliberately BELOW the debt so every window carries a
        // nonzero charge — the detector must bite on every input.
        uint256 pid = _openCoveredReal(ALICE, DEBT / 2);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid)); // warm the snapshot

        skip(elapsed);
        uint256 shares = (vault.balanceOf(ALICE) * frac) / 100;
        if (shares == 0) shares = 1;
        vm.startPrank(ALICE);
        if (useRedeem) {
            vault.redeem(shares, ALICE, ALICE);
        } else {
            uint256 assets = vault.previewRedeem(shares);
            if (assets == 0) assets = 1;
            vault.withdraw(assets, ALICE, ALICE);
        }
        vm.stopPrank();

        uint256 pendingAfterExit = _pending(pid);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(
            _pending(pid),
            pendingAfterExit,
            "exit left an un-accrued covered window (Cdp.accrue was not a no-op)"
        );
    }
}
