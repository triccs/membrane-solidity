// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CdpTest} from "./Cdp.t.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @dev A Disco oracle that REVERTS. `Collateral.targetMaxLTV` cross-calls
///      `queryAverageLTV`, so pointing a live `Collateral` at this makes
///      `pokeLtv` revert — which is exactly the failure mode `Cdp`'s
///      try/catch around the crank has to absorb (refuter M-2).
contract RevertingDiscoStub is IDiscoOracle {
    function queryAverageLTV(bytes32) external pure returns (uint256) {
        revert("disco down");
    }
}

/// @dev Exposes `Cdp._ratioWorsened` for direct fuzzing. Inherits the real
///      contract so the function under test IS the shipped one.
contract RatioHarness is Cdp {
    constructor(Cdp.ConstructorParams memory p) Cdp(p) {}

    function ratioWorsened(uint256 preDebt, uint256 preColl, uint256 postDebt, uint256 postColl)
        external
        pure
        returns (bool)
    {
        return _ratioWorsened(preDebt, preColl, postDebt, postColl);
    }
}

/// @title  Cdp × the LTV change cap
/// @notice Owner ruling 2026-09-22 (glide) + owner approval 2026-09-22
///         (Invariant B no-worse). Covers the two CDP-side consequences:
///         (1) `liquidate` and `deposit` refresh the line instead of gating on
///             a stale snapshot (`docs/LTV-CHANGE-PARITY-AUDIT.md` §3 rows 5
///             and 5c);
///         (2) a position above the live line can still CURE — partial repay,
///             deposit and accrue all succeed — while `increaseDebt` and
///             `withdraw` still revert (row 5b).
/// @dev    Inherits `CdpTest`'s fixture: genesis ATOM at `temp_ltv = 7e17`,
///         default `max_ltv_cap` (90%), `DiscoStub` wired as the Collateral's
///         `discoOracle` and seeded to 7e17, `MockOracle` pricing ATOM at 1e18,
///         `MockLiquidationEngine` wired.
///         Time is advanced ONLY with `skip()` — under `via_ir` solc folds
///         `block.timestamp` across repeated `vm.warp` calls and the second
///         warp silently no-ops.
contract CdpLtvGlideTest is CdpTest {
    uint256 internal constant P = 14 days;
    uint256 internal constant STEP = 5e16;

    // -----------------------------------------------------------------
    // Harness
    // -----------------------------------------------------------------

    /// @dev Walk the asset's line to `targetLtv` WITHOUT touching any
    ///      position — `pokeLtv` is permissionless, so this simulates the
    ///      world cranking the glide while a borrower sits still. That is
    ///      exactly the situation in which a stored snapshot goes stale.
    function _glideLineTo(uint256 targetLtv) internal {
        discoStub.setLtv(ATOM, targetLtv);
        // A move arms only at a window boundary and is delivered over the
        // window after that, so each 5 pp step costs one iteration plus one
        // for the initial arm. 96%/5% = 20 steps, +2 slack.
        for (uint256 i = 0; i < 22 && collateral.currentMaxLTV(ATOM) != targetLtv; ++i) {
            skip(P);
            collateral.pokeLtv(ATOM);
        }
        assertEq(collateral.currentMaxLTV(ATOM), targetLtv, "glide did not converge");
    }

    /// @dev A position with 100 ATOM @ $1 and 45 CDT of debt. At the fixture's
    ///      70% line that is 70 USD of backing against 45 of debt.
    function _openBorrowedPosition() internal returns (uint256 pid) {
        pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 45e18);
    }

    /// @dev The position's STORED liquidation line. These positions hold a
    ///      single denom, so the value-weighted average IS that denom's
    ///      snapshot — which is the number the stale-snapshot bug was about.
    function _storedMaxLtv(uint256 pid) internal view returns (uint256) {
        (,,,, uint256 avgMaxLtv,,,,) = cdp.positionCollateral(pid, ALICE);
        return avgMaxLtv;
    }

    function _storedBorrowLtv(uint256 pid) internal view returns (uint256) {
        (,,,,, uint256 avgMaxBorrowLtv,,,) = cdp.positionCollateral(pid, ALICE);
        return avgMaxBorrowLtv;
    }

    function _collateralAmount(uint256 pid) internal view returns (uint256) {
        (, uint256[] memory amounts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        return amounts[0];
    }

    function _armEngineAndSinks() internal {
        mEngine.arm(ATOM, 100);
        mReserve.setCapacity(40);
        mDisco.setCapacity(20);
        mJunior.setCapacity(20);
        mSenior.setCapacity(15);
    }

    // -----------------------------------------------------------------
    // 1. Constants are what the ruling says
    // -----------------------------------------------------------------

    function test_GlideConstants_MatchTheRuling() public pure {
        assertEq(MembraneConstants.MAX_LTV_MOVE_PER_PERIOD, 5e16, "5 percentage points, absolute");
        assertEq(MembraneConstants.LTV_GLIDE_PERIOD_S, 14 days, "14-day window");
    }

    // -----------------------------------------------------------------
    // 2. liquidate reads the GLIDED line, not the stored snapshot
    //    (parity-audit §3 row 5, stale-HIGH direction)
    // -----------------------------------------------------------------

    /// @notice A position stays un-liquidatable while the glide is above its
    ///         LTV and becomes liquidatable only once the glide crosses it.
    ///         Under master the stored snapshot stayed at 70% forever and the
    ///         position could dodge liquidation indefinitely.
    function test_Liquidate_BecomesLiquidatableOnlyAsTheGlideCrosses() public {
        uint256 pid = _openBorrowedPosition();
        assertEq(_storedMaxLtv(pid), 7e17, "snapshot starts at the fixture line");

        // Crank the line down to 50%: 100 ATOM x $1 x 50% = 50 USD backing vs
        // 45 (plus a little accrued interest) of debt — still solvent.
        _glideLineTo(5e17);
        assertEq(_storedMaxLtv(pid), 7e17, "position snapshot is now STALE-HIGH");

        _armEngineAndSinks();
        vm.prank(LIQ);
        vm.expectRevert(); // InsolventAfterAction — still covered at 50%
        cdp.liquidate(pid, ALICE);

        // Down another 10 pp: 40 USD of backing against >45 of debt.
        _glideLineTo(4e17);
        _armEngineAndSinks();
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // The refresh is what made it reachable: the snapshot moved to the
        // glided line during the call.
        assertLe(_storedMaxLtv(pid), 4e17, "liquidate refreshed the line before gating");
    }

    /// @notice The other direction of the same staleness (row 5, stale-LOW):
    ///         a SOLVENT borrower must not be liquidated on a line the
    ///         protocol no longer applies.
    function test_Liquidate_StaleLowSnapshot_DoesNotLiquidateASolventPosition() public {
        uint256 pid = _openBorrowedPosition();

        // Drive the line down to 40% and TOUCH the position so the low value
        // is written into its snapshot. It has to be a DEPOSIT: `repay` pokes
        // the glide but does not rewrite the position's stored lines (only
        // `deposit`, `withdraw` and `liquidate` call
        // `_refreshLtvFromCollateral`), and `withdraw` would revert on a
        // position that is above the line.
        _glideLineTo(4e17);
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e12));
        assertLe(_storedMaxLtv(pid), 4e17, "snapshot captured the low line");

        // Backing recovers all the way to 90%. Nothing touches the position,
        // so its snapshot is now STALE-LOW.
        _glideLineTo(9e17);
        assertLe(_storedMaxLtv(pid), 4e17, "snapshot still stale-low");
        assertEq(collateral.currentMaxLTV(ATOM), 9e17, "live line recovered");

        // Master would have liquidated off the stale 40%. The refresh must
        // make this revert instead.
        _armEngineAndSinks();
        vm.prank(LIQ);
        vm.expectRevert(); // InsolventAfterAction — solvent at the live line
        cdp.liquidate(pid, ALICE);
    }

    // -----------------------------------------------------------------
    // 3. deposit refreshes ALL denoms (parity-audit §3 row 5c)
    // -----------------------------------------------------------------

    function test_Deposit_RefreshesEveryDenomsLine_NotJustTheDeposited() public {
        uint256 pid = _openBorrowedPosition();
        _glideLineTo(6e17);
        assertEq(_storedMaxLtv(pid), 7e17, "stale before the deposit");

        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e18));

        assertEq(_storedMaxLtv(pid), 6e17, "deposit refreshed the line");
        assertEq(_storedBorrowLtv(pid), 6e17 - MembraneConstants.BORROW_LTV_GAP, "BORROW_LTV_GAP derivation unchanged");
    }

    // -----------------------------------------------------------------
    // 4. The post-op brick, closed (parity-audit §3 row 5b)
    //    Owner approval 2026-09-22 ("yes").
    // -----------------------------------------------------------------

    /// @dev A position that is ABOVE its live liquidation line: 100 ATOM @ $1
    ///      with a 40% line = 40 USD of backing against ~45 of debt.
    function _underwaterByLine() internal returns (uint256 pid) {
        pid = _openBorrowedPosition();
        _glideLineTo(4e17);
        // Sanity: the LIVE line really does leave the position under-backed.
        // Backing = 100 ATOM x $1 x 40% = 40e18 USD; debt >= 45e18.
        uint256 backing = 100e18 * collateral.currentMaxLTV(ATOM) / 1e18;
        assertLt(backing, cdp.positionDebt(pid), "fixture must be above the live line");
    }

    /// @notice THE BRICK. Under master this reverted `PositionUnsolventPostOp`
    ///         — the one action that cures the position was the one action it
    ///         forbade. Only a 100% repay passed, via the `debtValueUSD == 0`
    ///         early return.
    function test_Repay_PartialSucceeds_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        uint256 before = cdp.positionDebt(pid);

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 5e18, ATOM);

        assertLt(cdp.positionDebt(pid), before, "partial repay must go through");
    }

    /// @notice Depositing collateral is the other cure. Also must not revert.
    function test_Deposit_Succeeds_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        uint256 before = _collateralAmount(pid);
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 10e18));
        assertGt(_collateralAmount(pid), before, "deposit must go through");
    }

    /// @notice `accrue` no longer asserts solvency at all. Interest pushing a
    ///         position past its line is the expected pre-liquidation state.
    function test_Accrue_Succeeds_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        skip(30 days);
        vm.prank(BOB); // permissionless-ish: any caller for the owner's ids
        cdp.accrue(ALICE, _idArr(pid));
        assertGt(cdp.positionDebt(pid), 45e18, "accrual ran");
    }

    /// @notice And the position is now actually LIQUIDATABLE — which is the
    ///         other half of the brick: master let it be neither cured nor
    ///         liquidated.
    function test_Liquidate_Succeeds_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        _armEngineAndSinks();
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
    }

    // -----------------------------------------------------------------
    // 5. The no-worse rule does NOT loosen the gate it was written for
    // -----------------------------------------------------------------

    /// @notice `increaseDebt` worsens the ratio by construction, so it still
    ///         reverts on an under-collateralized result. This is the caller
    ///         Invariant B exists for.
    function test_IncreaseDebt_StillReverts_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, ATOM, 1e18);
    }

    /// @notice `withdraw` likewise — removing backing can only worsen it.
    function test_Withdraw_StillReverts_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pid, _funds(ATOM, 1e18));
    }

    /// @notice A HEALTHY position must still be refused a borrow that would
    ///         break it — the no-worse rule must not become "anything goes as
    ///         long as you were solvent before".
    function test_IncreaseDebt_StillReverts_WhenItWouldBreakAHealthyPosition() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, ATOM, 80e18); // 80 > 70 USD of backing
    }

    // -----------------------------------------------------------------
    // 6. Refuter follow-ups
    // -----------------------------------------------------------------

    /// @notice M-2: a reverting Disco must not brick the liquidation tail.
    ///         `targetMaxLTV` cross-calls `LtvDisco.queryAverageLTV`; before
    ///         the try/catch, any revert there propagated through
    ///         `_pokeLtvGlides` and took `liquidate`, `repay`,
    ///         `closePosition` and `increaseDebt` down with it. Master only
    ///         exposed `deposit`/`withdraw` to that.
    function test_RevertingDisco_DoesNotBrickLiquidateOrRepay() public {
        uint256 pid = _openBorrowedPosition();

        // Point the live Collateral at a reverting oracle. `initialize` is
        // one-shot, so write the slot directly - the same slot index the
        // gas-audit fixture pins, asserted in the test below.
        RevertingDiscoStub bad = new RevertingDiscoStub();
        vm.store(address(collateral), bytes32(uint256(7)), bytes32(uint256(uint160(address(bad)))));
        assertEq(address(collateral.discoOracle()), address(bad), "reverting oracle wired");

        // The crank itself is now impossible...
        vm.expectRevert();
        collateral.pokeLtv(ATOM);
        vm.expectRevert();
        collateral.targetMaxLTV(ATOM);

        // ...but the LINE is still readable, because a seeded asset's
        // `currentMaxLTV` never touches the target.
        assertEq(collateral.currentMaxLTV(ATOM), 7e17, "glided line survives a dead oracle");

        // And the position paths still work. A failed crank is the SAFE
        // direction: the line simply stays where it was.
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 5e18, ATOM);

        mockOracle.setPrice(ATOM, 4e17); // make it genuinely insolvent
        _armEngineAndSinks();
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
    }

    /// @notice The gas-audit fixture pins `Collateral.discoOracle` at a
    ///         HARD-CODED slot index and writes it with `vm.store`. The glide
    ///         storage was appended at the end of the contract precisely so
    ///         that index still resolves; this asserts it directly rather
    ///         than relying on that fixture's own setUp to notice.
    function test_CollateralDiscoOracleSlotIndex_IsStillSeven() public view {
        bytes32 raw = vm.load(address(collateral), bytes32(uint256(7)));
        assertEq(
            address(uint160(uint256(raw))),
            address(collateral.discoOracle()),
            "slot 7 must still hold discoOracle - gas-audit fixture depends on it"
        );
        assertEq(address(collateral.discoOracle()), address(discoStub));
    }

    /// @notice A partial `closePosition` on a position ABOVE the live line now
    ///         succeeds. INTENDED under the no-worse rule: a partial close is
    ///         repay-shaped - it burns debt and releases collateral in the
    ///         same proportion - so it cannot raise debt/backing, and it is a
    ///         cure path exactly like `repay`. Before the rule it reverted
    ///         `PositionUnsolventPostOp` with the rest of the brick.
    function test_ClosePosition_PartialSucceeds_OnAPositionAboveTheLine() public {
        uint256 pid = _underwaterByLine();
        uint256 before = cdp.positionDebt(pid);

        vm.prank(ALICE);
        cdp.closePosition(pid, 1e17, ATOM); // 10%

        assertLt(cdp.positionDebt(pid), before, "partial close must go through");
    }

    /// @notice `_ratioWorsened`'s zero-collateral branches, fuzzed on the real
    ///         function. These encode states that are awkward to drive
    ///         end-to-end (residual debt with collateral valued at zero) and a
    ///         cross-multiplication is exactly what silently survives
    ///         integration tests with its operands transposed.
    function testFuzz_RatioWorsened_ZeroCollateralBranches(
        uint128 preDebt,
        uint128 preColl,
        uint128 postDebt,
        uint128 postColl
    ) public {
        RatioHarness h = new RatioHarness(cp);

        bool worse = h.ratioWorsened(preDebt, preColl, postDebt, postColl);

        if (postColl == 0) {
            // Post ratio is infinite: worse than any finite pre ratio, and
            // worse than an infinite one only if the debt grew.
            assertEq(worse, preColl != 0 || postDebt > preDebt, "postColl == 0");
        } else if (preColl == 0) {
            // Pre was infinite (debt, no backing) => finite post is better;
            // pre had NO debt either => this op created debt against nothing.
            assertEq(worse, preDebt == 0, "preColl == 0");
        } else {
            assertEq(
                worse,
                uint256(postDebt) * uint256(preColl) > uint256(preDebt) * uint256(postColl),
                "both finite: cross-multiplied"
            );
        }

        // Direction sanity, independent of the branch structure: repaying
        // without touching collateral can never be "worse", and borrowing
        // without adding collateral can never be "better".
        if (preColl != 0) {
            assertFalse(h.ratioWorsened(preDebt, preColl, preDebt, preColl), "a no-op is not worse");
            if (postDebt < preDebt) {
                assertFalse(h.ratioWorsened(preDebt, preColl, postDebt, preColl), "pure repay is never worse");
            }
            if (postDebt > preDebt) {
                assertTrue(h.ratioWorsened(preDebt, preColl, postDebt, preColl), "pure borrow is always worse");
            }
        }
    }
}
