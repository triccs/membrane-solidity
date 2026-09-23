// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @dev Configurable Disco stub — the ONLY thing that moves `targetMaxLTV`
///      once an asset is out of its onboarding window.
contract GlideDiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 asset, uint256 v) external {
        ltvs[asset] = v;
    }

    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        return ltvs[asset];
    }
}

/// @title  Collateral — LTV change cap (owner ruling 2026-09-22)
/// @notice 5 pp per 14-day window, absolute and symmetric, with the in-window
///         direction lock: "it can pull back but it can't push harder in
///         either direction."
/// @dev    Every time advance uses `skip()`, never a bare `vm.warp` — under
///         `via_ir` solc folds `block.timestamp` across repeated `vm.warp`
///         calls and the second warp silently no-ops (see the
///         `foundry-warp-cse-stale-timestamp` memory). `skip()` reads the
///         timestamp back through a cheatcode, which defeats the fold.
///
///         THE SAME TRAP BITES READS, not just warps, and that is the half the
///         memory note does not spell out: two `block.timestamp` reads in one
///         test body get CSE-folded to a single value even across `skip()`, so
///         `block.timestamp - t0` silently evaluates to 0 and any elapsed-time
///         assertion passes vacuously — or, as happened here, fails with an
///         allowance computed from zero elapsed time and looks like a contract
///         bug. Every clock read below goes through `vm.getBlockTimestamp()`.
contract CollateralLtvGlideTest is Test {
    Collateral internal col;
    GlideDiscoStub internal disco;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);
    address internal constant RANDO = address(0xBEEF);

    /// @dev Genesis asset. temp_ltv 20% so a climb to the 90% default cap is
    ///      exactly 70 pp = 14 windows — the worked example in the ruling.
    bytes32 internal constant ATOM = bytes32("ATOM");
    /// @dev Autonomously onboarded asset, used for the day-90 expiry case.
    bytes32 internal constant OSMO = bytes32("OSMO");

    uint256 internal constant START_LTV = 2e17;
    uint256 internal P; // LTV_GLIDE_PERIOD_S
    uint256 internal STEP; // MAX_LTV_MOVE_PER_PERIOD

    // -----------------------------------------------------------------
    // Harness
    // -----------------------------------------------------------------

    function _params(bytes32 denom, uint256 tempLtv) internal pure returns (Collateral.AssetParams memory p) {
        p.denom = denom;
        p.temp_ltv = tempLtv;
        p.max_threshold_to_delay = 95e16;
        p.oracle_source = address(0xFEED);
        p.enabled = true;
        p.onboarding_window_end = 0;
    }

    function _onboardAutonomous(bytes32 denom, uint256 tempLtv) internal {
        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(denom, route, tempLtv, we);
    }

    function setUp() public {
        // Start well away from 0 so `windowStart` arithmetic is never
        // accidentally satisfied by an uninitialised timestamp.
        vm.warp(1_700_000_000);
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = _params(ATOM, START_LTV);
        col = new Collateral(OWNER, GOV, genesis);
        disco = new GlideDiscoStub();
        vm.prank(OWNER);
        col.initialize(address(disco), MOCK_DISCO);

        P = MembraneConstants.LTV_GLIDE_PERIOD_S;
        STEP = MembraneConstants.MAX_LTV_MOVE_PER_PERIOD;
    }

    /// @dev Advance exactly one window and crank. Returns the line afterwards.
    function _advanceWindow() internal returns (uint256) {
        skip(P);
        col.pokeLtv(ATOM);
        return col.currentMaxLTV(ATOM);
    }

    /// @dev Arm the FIRST move on a freshly seeded asset.
    ///      Since the PL-4 removal a move can only ever be armed at a window
    ///      BOUNDARY, so the earliest possible arm is P after registration —
    ///      a poke at t0 lands inside the seed window with nothing in flight
    ///      and does nothing at all. Every climb/fall test therefore pays this
    ///      one extra window before the line starts to move.
    function _armFirstWindow() internal {
        skip(P);
        col.pokeLtv(ATOM);
        assertEq(col.currentMaxLTV(ATOM), uint256(_glide(ATOM).applied), "arming is not delivery");
    }

    function _glide(bytes32 a) internal view returns (Collateral.LtvGlide memory) {
        return col.ltvGlideOf(a);
    }

    // -----------------------------------------------------------------
    // 1. Seeding
    // -----------------------------------------------------------------

    function test_Seed_AtGenesisRegistration_IsTempLtv() public view {
        Collateral.LtvGlide memory g = _glide(ATOM);
        assertTrue(g.seeded, "genesis asset must be seeded");
        assertEq(uint256(g.applied), START_LTV, "applied seeds at temp_ltv");
        assertEq(int256(g.committed), int256(0), "nothing in flight at birth");
        assertEq(uint256(g.windowStart), vm.getBlockTimestamp(), "window opens at registration");
        assertEq(col.currentMaxLTV(ATOM), START_LTV);
    }

    function test_Seed_AtAutonomousOnboarding_IsTempLtv() public {
        _onboardAutonomous(OSMO, 4e17);
        Collateral.LtvGlide memory g = _glide(OSMO);
        assertTrue(g.seeded, "maybeOnboard must seed too");
        assertEq(uint256(g.applied), 4e17);
        assertEq(col.currentMaxLTV(OSMO), 4e17);
    }

    function test_Seed_OwnerRuntimeAdd_IsTempLtv() public {
        vm.prank(OWNER);
        col.addAssetAtInstantiate(_params(bytes32("JUNO"), 3e17));
        assertTrue(_glide(bytes32("JUNO")).seeded);
        assertEq(col.currentMaxLTV(bytes32("JUNO")), 3e17);
    }

    // -----------------------------------------------------------------
    // 2. The climb — day-90 expiry no longer steps
    // -----------------------------------------------------------------

    /// @notice The headline consequence: at day 90 `targetMaxLTV` jumps from
    ///         `temp_ltv` to the Disco value in one block, and `currentMaxLTV`
    ///         does NOT follow it.
    function test_OnboardingExpiry_TargetJumps_CurrentDoesNot() public {
        _onboardAutonomous(OSMO, 4e17);
        disco.setLtv(OSMO, 9e17);

        // In-window: both read temp_ltv.
        assertEq(col.targetMaxLTV(OSMO), 4e17);
        assertEq(col.currentMaxLTV(OSMO), 4e17);

        skip(col.ONBOARDING_WINDOW_DURATION() + 1);

        // The TARGET stepped. The LINE did not.
        assertEq(col.targetMaxLTV(OSMO), 9e17, "target steps at expiry");
        assertEq(col.currentMaxLTV(OSMO), 4e17, "line must not step");

        // A poke arms at most one step; the line still has not moved yet
        // (progress == 0 at the instant the window opens).
        col.pokeLtv(OSMO);
        assertEq(int256(_glide(OSMO).committed), int256(STEP), "one step armed");
        assertEq(col.currentMaxLTV(OSMO), 4e17, "arming is not delivery");

        skip(P);
        assertEq(col.currentMaxLTV(OSMO), 4e17 + STEP, "one window = one step");
    }

    function test_Climb_TwentyToNinety_TakesFourteenWindows() public {
        disco.setLtv(ATOM, 9e17); // = MAX_LTV_HARD_CAP, the default cap
        uint256 gap = 9e17 - START_LTV; // 70 pp
        uint256 expectedWindows = gap / STEP; // 14

        _armFirstWindow();
        for (uint256 i = 1; i <= expectedWindows; ++i) {
            uint256 v = _advanceWindow();
            assertEq(v, START_LTV + i * STEP, "5 pp per window, no more no less");
        }
        assertEq(col.currentMaxLTV(ATOM), 9e17, "converged to target");
        assertEq(expectedWindows, 14, "the ruling's worked example");

        // Converged: further pokes commit nothing and the line is flat.
        uint256 startBefore = _glide(ATOM).windowStart;
        skip(P);
        col.pokeLtv(ATOM);
        assertEq(col.currentMaxLTV(ATOM), 9e17);
        assertEq(int256(_glide(ATOM).committed), int256(0), "nothing left to commit");
        assertTrue(_glide(ATOM).windowStart >= startBefore);
    }

    function test_Climb_IsLinearWithinTheWindow() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();

        skip(P / 4);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP / 4, "quarter window = quarter step");
        skip(P / 4);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP / 2, "half window = half step");
        skip(P / 2);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP, "full window = full step");
        // Past the window with no poke the line HOLDS — it does not bank.
        skip(10 * P);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP, "un-poked time banks nothing");
    }

    // -----------------------------------------------------------------
    // 3. The fall — cliffs and slashes ramp too
    // -----------------------------------------------------------------

    /// @notice The 1000-MBRN Disco supply floor makes `queryAverageLTV`
    ///         return 0, which drops `targetMaxLTV` to `temp_ltv` in ONE
    ///         block. Pre-ruling that was an instant 90% -> 20% cliff.
    function test_DiscoFloorCliff_RampsDownFivePointsPerWindow() public {
        // Climb to the cap first so there is something to fall from.
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        for (uint256 i = 0; i < 14; ++i) {
            _advanceWindow();
        }
        assertEq(col.currentMaxLTV(ATOM), 9e17);

        // The cliff: Disco drops below its supply floor and reports 0, so
        // `targetMaxLTV` falls back to temp_ltv.
        disco.setLtv(ATOM, 0);
        assertEq(col.targetMaxLTV(ATOM), START_LTV, "target cliffs to temp_ltv");
        assertEq(col.currentMaxLTV(ATOM), 9e17, "line does not cliff");

        // The window that carried the last +5 pp has to elapse first; only
        // then can the reverse arm (PL-4 removal).
        skip(P);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), -int256(STEP), "one step DOWN armed");
        for (uint256 i = 1; i <= 14; ++i) {
            uint256 v = _advanceWindow();
            assertEq(v, 9e17 - i * STEP, "5 pp down per window");
        }
        assertEq(col.currentMaxLTV(ATOM), START_LTV);
    }

    function test_Slash_ThirtyPoints_TakesSixWindows() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        for (uint256 i = 0; i < 14; ++i) {
            _advanceWindow();
        }
        // An auction slash lowers the MBRN/VT ratio: 90% -> 60%.
        disco.setLtv(ATOM, 6e17);
        skip(P);
        col.pokeLtv(ATOM);
        for (uint256 i = 1; i <= 6; ++i) {
            uint256 v = _advanceWindow();
            assertEq(v, 9e17 - i * STEP);
        }
        assertEq(col.currentMaxLTV(ATOM), 6e17, "30 pp = 6 windows exactly");
    }

    // -----------------------------------------------------------------
    // 4. The in-window direction lock (the ruling's own words)
    // -----------------------------------------------------------------

    /// @notice "it can pull back" — a mid-window recovery shrinks `committed`
    ///         and the view drops back IMMEDIATELY.
    function test_PullBack_ShrinksCommitted_AndAppliesImmediately() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow(); // committed = +5 pp
        skip(P / 2);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP / 2, "half delivered");

        // Target recovers all the way back to where we started.
        disco.setLtv(ATOM, START_LTV);
        col.pokeLtv(ATOM);

        assertEq(int256(_glide(ATOM).committed), int256(0), "pulled back to zero");
        assertEq(col.currentMaxLTV(ATOM), START_LTV, "pull-back is immediate");
        // It can never pull BELOW the settled line.
        assertEq(uint256(_glide(ATOM).applied), START_LTV);
    }

    /// @notice A PARTIAL pull-back: target retreats but not all the way.
    function test_PullBack_Partial_ShrinksToTheNewGap() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow(); // committed = +5 pp
        skip(P / 2);

        // Target now only 2 pp above `applied`.
        disco.setLtv(ATOM, START_LTV + 2e16);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(2e16), "shrunk to the new gap");
        // Progress is unchanged (windowStart was NOT reset), so half of the
        // smaller offset has been delivered.
        assertEq(col.currentMaxLTV(ATOM), START_LTV + 1e16);
    }

    /// @notice "it can't push harder" — a mid-window target INCREASE while
    ///         already gliding up changes nothing until the window closes.
    function test_PushHarder_Ignored_UntilTheWindowCloses() public {
        disco.setLtv(ATOM, START_LTV + 2e16); // small up-move: +2 pp
        _armFirstWindow();
        assertEq(int256(_glide(ATOM).committed), int256(2e16));
        uint256 startBefore = _glide(ATOM).windowStart;

        skip(P / 2);
        // Now the target wants much more. The lock forbids growing.
        disco.setLtv(ATOM, 9e17);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(2e16), "must not grow mid-window");
        assertEq(uint256(_glide(ATOM).windowStart), startBefore, "and must not reset the runway");
        assertEq(col.currentMaxLTV(ATOM), START_LTV + 1e16, "still on the small ramp");

        // Only at the close does the bigger move get armed.
        skip(P / 2);
        col.pokeLtv(ATOM);
        assertEq(uint256(_glide(ATOM).applied), START_LTV + 2e16, "settled the small move");
        assertEq(int256(_glide(ATOM).committed), int256(STEP), "now a full step");
    }

    /// @notice Same lock on the way DOWN: a deeper crash mid-fall is ignored.
    function test_PushHarder_Downward_Ignored_UntilTheWindowCloses() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        for (uint256 i = 0; i < 14; ++i) {
            _advanceWindow();
        }
        disco.setLtv(ATOM, 8.8e17); // -2 pp
        skip(P);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), -int256(2e16));

        skip(P / 2);
        disco.setLtv(ATOM, 3e17); // catastrophe mid-window
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), -int256(2e16), "cannot deepen mid-window");
        assertEq(col.currentMaxLTV(ATOM), 9e17 - 1e16);
    }

    /// @notice A direction FLIP zeroes `committed`; the reverse move waits for
    ///         the next window.
    /// @notice REFUTER L-1 REGRESSION. A direction flip zeroes `committed`,
    ///         and the reverse move must then wait for the OPEN WINDOW TO
    ///         ELAPSE — not for the next poke. Before the PL-4 removal the
    ///         very next poke saw `committed == 0`, took the "open a fresh
    ///         window" branch and armed the reverse one second after the flip,
    ///         silently defeating the rule this test is named for.
    function test_DirectionFlip_ZeroesCommitted_ReverseWaitsForNextWindow() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow(); // +5 pp in flight
        uint64 windowStart = _glide(ATOM).windowStart;
        skip(P / 2);
        assertEq(col.currentMaxLTV(ATOM), START_LTV + STEP / 2);

        // Target flips below `applied`.
        disco.setLtv(ATOM, START_LTV - 4e16);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(0), "flip stops, never reverses");
        assertEq(col.currentMaxLTV(ATOM), START_LTV, "back to the settled line, not below");
        assertEq(uint256(_glide(ATOM).windowStart), uint256(windowStart), "flip must not restart the window");

        // ONE SECOND LATER: a poke must write NOTHING. This is the exact
        // assertion the L-1 defect failed.
        skip(1);
        vm.record();
        col.pokeLtv(ATOM);
        (, bytes32[] memory writes) = vm.accesses(address(col));
        assertEq(writes.length, 0, "a poke 1s after the flip must not arm the reverse");
        assertEq(int256(_glide(ATOM).committed), int256(0), "still nothing in flight");
        assertEq(uint256(_glide(ATOM).windowStart), uint256(windowStart), "window still the original one");

        // Still nothing one second BEFORE the boundary.
        skip(P / 2 - 2);
        assertEq(uint256(vm.getBlockTimestamp()), uint256(windowStart) + P - 1, "one second short");
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(0), "not until the window actually elapses");

        // AT the boundary the reverse finally arms, still capped at one step.
        skip(1);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), -int256(4e16), "reverse arms only at the boundary");
        assertEq(uint256(_glide(ATOM).windowStart), uint256(windowStart) + P, "new window starts at the boundary");
        skip(P);
        assertEq(col.currentMaxLTV(ATOM), START_LTV - 4e16);
    }

    /// @notice The accepted cost of the PL-4 removal, stated as a test so it
    ///         cannot regress silently: a freshly registered asset's FIRST
    ///         move cannot arm until a full period after registration.
    function test_FirstMove_CannotArmBeforeTheSeedWindowElapses() public {
        disco.setLtv(ATOM, 9e17);
        uint64 seedStart = _glide(ATOM).windowStart;

        // Poke as often as you like inside the seed window: nothing happens.
        col.pokeLtv(ATOM);
        skip(P / 3);
        col.pokeLtv(ATOM);
        skip(P / 3);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(0), "no arming inside the seed window");
        assertEq(col.currentMaxLTV(ATOM), START_LTV, "line has not moved");
        assertEq(uint256(_glide(ATOM).windowStart), uint256(seedStart), "and the window was never restarted");

        // Only once the seed window has elapsed.
        skip(P);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(STEP), "armed at the first boundary");
    }

    /// @notice OSCILLATING TARGET (refuter item 4c): a target that leaves and
    ///         returns within a single window leaves NO trace — the live line
    ///         snaps back to `applied` and `applied` itself never moved.
    ///         This is the Disco supply-floor case: unstake below the
    ///         1000-MBRN floor, then restake before the window closes.
    function test_OscillatingTarget_LeavesNoTrace() public {
        // Get to a settled 25% so there is room to fall.
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        skip(P);
        col.pokeLtv(ATOM); // applied = 25%, armed +5 pp again
        uint256 appliedBefore = uint256(_glide(ATOM).applied);
        assertEq(appliedBefore, START_LTV + STEP);

        // Unstake below the Disco floor: queryAverageLTV returns 0 ⇒ the
        // target cliffs back to temp_ltv, BELOW `applied`.
        disco.setLtv(ATOM, 0);
        skip(P);
        col.pokeLtv(ATOM); // settles to 30%, arms -5 pp
        uint256 appliedAfterSettle = uint256(_glide(ATOM).applied);
        assertEq(int256(_glide(ATOM).committed), -int256(STEP), "falling");
        uint64 wStart = _glide(ATOM).windowStart;

        // Ride the fall almost to the boundary, then RESTAKE.
        skip(P - 1);
        assertEq(col.currentMaxLTV(ATOM), appliedAfterSettle - (STEP * (P - 1)) / P, "nearly a full step down");
        disco.setLtv(ATOM, 9e17);
        col.pokeLtv(ATOM);

        // The whole excursion is erased, instantly, and `applied` never moved.
        assertEq(int256(_glide(ATOM).committed), int256(0), "pulled back to zero");
        assertEq(col.currentMaxLTV(ATOM), appliedAfterSettle, "line snaps back to the settled value");
        assertEq(uint256(_glide(ATOM).applied), appliedAfterSettle, "applied never moved during the excursion");
        assertEq(uint256(_glide(ATOM).windowStart), uint256(wStart), "and the window was not restarted");
    }

    /// @notice CAPITAL_LOSS_SURFACE COL-G1(c), pinned as a test: the worst
    ///         LIVE-line fall inside a span shorter than one period is TWO
    ///         steps, not one — a near-fully-glided rise revoked just before
    ///         the boundary, immediately followed by a full down-window. The
    ///         SETTLED line still moves at most one step per window, and the
    ///         live line never dips below the `applied` of its own window.
    function test_WorstCaseLiveDrop_IsTwoStepsAcrossAWindowBoundary() public {
        // Climb to a SETTLED 30% first. The scenario needs the crash target
        // (temp_ltv = 20%) to sit strictly BELOW `applied`, otherwise the
        // pull-back lands exactly on the target and there is no second step —
        // that mistake made the first draft of this test assert the wrong
        // thing and pass for the wrong reason.
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        _advanceWindow(); // applied = 25%
        _advanceWindow(); // applied = 30%, +5 pp armed
        uint256 applied = uint256(_glide(ATOM).applied);
        assertEq(applied, START_LTV + 2 * STEP);
        uint64 wStart = _glide(ATOM).windowStart;

        // Ride the rise to one second before the boundary.
        skip(P - 1);
        uint256 peak = col.currentMaxLTV(ATOM);
        assertEq(peak, applied + (STEP * (P - 1)) / P, "rise almost fully delivered");

        // Backing collapses below the Disco supply floor: target = temp_ltv,
        // which is now TWO steps under `applied`. The unsettled rise is
        // revoked in ONE block.
        disco.setLtv(ATOM, 0);
        assertEq(col.targetMaxLTV(ATOM), START_LTV, "target is temp_ltv, below applied");
        col.pokeLtv(ATOM);
        assertEq(col.currentMaxLTV(ATOM), applied, "first step: the revoked rise");
        assertEq(uint256(_glide(ATOM).applied), applied, "settled line did NOT move");

        // One second later the window elapses and a full down-step arms.
        skip(1);
        col.pokeLtv(ATOM);
        assertEq(uint256(_glide(ATOM).windowStart), uint256(wStart) + P);
        assertEq(int256(_glide(ATOM).committed), -int256(STEP));
        skip(P);
        uint256 trough = col.currentMaxLTV(ATOM);

        // Total LIVE fall over P+1 seconds: ~2 steps. This is the number
        // CAPITAL_LOSS_SURFACE COL-G1(c) discloses.
        uint256 fall = peak - trough;
        assertGt(fall, STEP, "more than one step - this is the COL-G1(c) case");
        assertLe(fall, 2 * STEP, "and never more than two");
        assertEq(trough, applied - STEP, "the down-window delivered exactly one step");
        // The live line never went below its own window's `applied`.
        assertGe(trough + STEP, applied);
        // Meanwhile the SETTLED line obeyed the bound exactly: ONE step per
        // window. Note `applied` is still the pre-fall value until someone
        // pokes at the boundary - the settle is a write, not a view.
        assertEq(uint256(_glide(ATOM).applied), applied, "not settled until poked");
        col.pokeLtv(ATOM);
        assertEq(uint256(_glide(ATOM).applied), applied - STEP, "settled line moved exactly one step");
    }

    // -----------------------------------------------------------------
    // 5. Poke mechanics
    // -----------------------------------------------------------------

    function test_Poke_IsPermissionless() public {
        disco.setLtv(ATOM, 9e17);
        skip(P);
        vm.prank(RANDO);
        col.pokeLtv(ATOM);
        assertEq(int256(_glide(ATOM).committed), int256(STEP), "anyone may crank");
    }

    /// @notice A poke on a stable asset must not touch storage — this sits on
    ///         the liquidation hot path via `Cdp._refreshLtvFromCollateral`.
    function test_Poke_StableAsset_WritesNothing() public {
        // Asset is exactly at target (no oracle value ⇒ target == temp_ltv).
        Collateral.LtvGlide memory before = _glide(ATOM);

        vm.record();
        col.pokeLtv(ATOM);
        (, bytes32[] memory writes) = vm.accesses(address(col));
        assertEq(writes.length, 0, "a no-op poke must not SSTORE");

        Collateral.LtvGlide memory afterG = _glide(ATOM);
        assertEq(uint256(afterG.windowStart), uint256(before.windowStart), "window not restarted");
        assertEq(uint256(afterG.applied), uint256(before.applied));
        assertEq(int256(afterG.committed), int256(before.committed));
    }

    /// @notice Idempotence: a second poke in the same block changes nothing,
    ///         which is what makes the line stable for a whole transaction.
    function test_Poke_IsIdempotentWithinABlock() public {
        disco.setLtv(ATOM, 9e17);
        _armFirstWindow();
        Collateral.LtvGlide memory a = _glide(ATOM);

        vm.record();
        col.pokeLtv(ATOM);
        (, bytes32[] memory writes) = vm.accesses(address(col));
        assertEq(writes.length, 0, "second poke in the same block is a no-op");

        Collateral.LtvGlide memory b = _glide(ATOM);
        assertEq(uint256(b.applied), uint256(a.applied));
        assertEq(int256(b.committed), int256(a.committed));
        assertEq(uint256(b.windowStart), uint256(a.windowStart));
    }

    function test_Poke_UnknownAsset_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, bytes32("NOPE")));
        col.pokeLtv(bytes32("NOPE"));
    }

    function test_PendingLtvMove_MirrorsWhatAPokeWouldDo() public {
        disco.setLtv(ATOM, 9e17);
        // Inside the seed window with nothing in flight a poke does nothing,
        // and `pendingLtvMove` must say so (PL-4 removal).
        assertEq(int256(col.pendingLtvMove(ATOM)), int256(0), "mid-window with nothing in flight: no-op");

        _armFirstWindow();
        // `pendingLtvMove` is what `committed` WOULD BE after a poke, not the
        // delta — so once the step is armed it keeps reporting that step.
        assertEq(int256(col.pendingLtvMove(ATOM)), int256(STEP), "already armed, a poke would not change it");

        skip(P / 2);
        disco.setLtv(ATOM, START_LTV);
        assertEq(int256(col.pendingLtvMove(ATOM)), int256(0), "pull-back target is zero");

        skip(P);
        // Window elapsed: the next poke settles +5 pp and then wants -5 pp.
        assertEq(int256(col.pendingLtvMove(ATOM)), -int256(STEP));
    }

    // -----------------------------------------------------------------
    // 6. Two-sided invariants (change-control N11)
    // -----------------------------------------------------------------

    /// @notice SIDE 1 (the bound): `committed` never exceeds one step in
    ///         magnitude, and `applied` — the SETTLED line — never moves by
    ///         more than one step per window, under any target sequence and
    ///         any poke timing.
    function testFuzz_Bound_AppliedMovesAtMostOneStepPerWindow(uint256[8] memory targets, uint32[8] memory gaps)
        public
    {
        uint256 lastApplied = uint256(_glide(ATOM).applied);
        uint256 lastSettleAt = _glide(ATOM).windowStart;

        for (uint256 i = 0; i < 8; ++i) {
            // Any target in [0, cap]; 0 means "Disco unavailable" ⇒ temp_ltv.
            disco.setLtv(ATOM, bound(targets[i], 0, 9e17));
            skip(bound(uint256(gaps[i]), 1, 3 * P));
            col.pokeLtv(ATOM);

            Collateral.LtvGlide memory g = _glide(ATOM);
            assertLe(_abs(int256(g.committed)), STEP, "committed within one step");

            uint256 applied = uint256(g.applied);
            if (applied != lastApplied) {
                // `applied` only moves at a window close, which cannot happen
                // sooner than P after the previous window opened.
                assertGe(vm.getBlockTimestamp() - lastSettleAt, P, "a settle needs a full window");
                assertLe(_absDiff(applied, lastApplied), STEP, "settled line moves <= 5 pp");
                lastApplied = applied;
                lastSettleAt = vm.getBlockTimestamp();
            }
            // The live line never escapes one step of the settled line.
            uint256 live = col.currentMaxLTV(ATOM);
            assertLe(_absDiff(live, applied), STEP, "live line within one step of settled");
            assertLe(live, 9e17, "never above the asset cap");
        }
    }

    /// @notice SIDE 2 (the progress obligation, N11): a bound that only ever
    ///         BLOCKS is a broken bound. Against a CONSTANT target the line
    ///         must actually arrive, in exactly ceil(gap / 5 pp) windows —
    ///         never slower, and never stuck.
    function testFuzz_Progress_ConvergesInCeilGapOverStepWindows(uint256 rawTarget) public {
        uint256 target = bound(rawTarget, 0, 9e17);
        // Disco reporting 0 means "unavailable" (⇒ temp_ltv == START_LTV), so
        // a literal 0 target is expressed as START_LTV, not as a 0 LTV.
        if (target == 0) target = START_LTV;
        disco.setLtv(ATOM, target);

        uint256 gap = _absDiff(target, START_LTV);
        uint256 needed = (gap + STEP - 1) / STEP; // ceil

        // ONE window to arm the first move, then `needed` windows to settle
        // the steps. The extra window is the accepted cost of the PL-4
        // removal: a move can only be armed at a boundary, so a cold asset
        // spends its seed window doing nothing.
        for (uint256 i = 0; i <= needed; ++i) {
            skip(P);
            col.pokeLtv(ATOM);
        }
        assertEq(col.currentMaxLTV(ATOM), target, "must converge, not merely stay bounded");
        assertEq(int256(_glide(ATOM).committed), int256(0), "and then hold still");
    }

    /// @notice The borrower-facing guarantee, stated as the thing that must
    ///         never happen: between any two observations the SETTLED line
    ///         cannot have fallen by more than 5 pp per elapsed window.
    function testFuzz_SettledLine_FallsNoFasterThanOneStepPerWindow(uint256[6] memory targets, uint32[6] memory gaps)
        public
    {
        uint256 t0 = vm.getBlockTimestamp();
        uint256 applied0 = uint256(_glide(ATOM).applied);

        for (uint256 i = 0; i < 6; ++i) {
            disco.setLtv(ATOM, bound(targets[i], 0, 9e17));
            skip(bound(uint256(gaps[i]), 1, 2 * P));
            col.pokeLtv(ATOM);

            uint256 elapsed = vm.getBlockTimestamp() - t0;
            uint256 allowance = STEP * (1 + elapsed / P);
            uint256 applied = uint256(_glide(ATOM).applied);
            if (applied < applied0) {
                assertLe(applied0 - applied, allowance, "settled line fell too fast");
            }
            // The live line is at worst one further step below the settled
            // line (an in-flight down-glide) — see CAPITAL_LOSS_SURFACE
            // COL-G1(c) for why the LIVE line, unlike the settled one, can
            // also snap back by a step when an unearned rise is revoked.
            uint256 live = col.currentMaxLTV(ATOM);
            assertGe(live + STEP, applied, "live line never more than a step under settled");
        }
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }
}
