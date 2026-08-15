// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";

/// @title  N1 — Cdp inherits threshold-to-delay from Collateral (D1) and floors
///         max_borrow_LTV at max_LTV − BORROW_LTV_GAP (gap regression).
/// @notice DIAGNOSES.md D1 ratchet test. BEFORE the fix, `max_threshold_to_delay`
///         was hardcoded 0 at deposit / top-up / refresh, so a CDP position could
///         never inherit the collateral's configured delay window — the whole
///         "delay window before liquidation" mechanism was dead for real
///         positions. This drives the REAL `Collateral` organ (genesis
///         `max_threshold_to_delay = 4e16`, RealWiringFixture.sol:176) through a
///         REAL `Cdp` deposit and asserts the position picks it up via
///         `Collateral.currentThresholdToDelay`.
///
///         N1 REAL-CONTRACT REQUIREMENT: uses the real `Collateral` — a mock
///         Collateral would fail open on `currentThresholdToDelay` and make the
///         assertion tautological. `RealWiringFixture` mocks only the external
///         price feed (`RW_Oracle`), never an in-repo organ on this path.
contract N1CdpThresholdToDelayTest is RealWiringFixture {
    function test_N1_Cdp_InheritsThresholdToDelay_AndBorrowLtvGap() public {
        // Real deposit into a real Cdp position. The deposit path derives the
        // per-asset `max_borrow_LTV` and `max_threshold_to_delay` from the real
        // Collateral organ (Cdp.sol:1235-1256).
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 10e18));

        (
            , // assets
            , // amounts
            , // ratios
            , // prices
            uint256 avgMaxLtv,
            uint256 avgMaxBorrowLtv,
            uint256 avgMaxThresholdToDelay,
            , // currentLtv
            // anyAssetFrozen
        ) = cdp.positionCollateral(pid, ALICE);

        // D1: the position inherited the collateral's currentThresholdToDelay
        // (genesis 4e16), NOT the old hardcoded 0.
        assertEq(collateral.currentThresholdToDelay(WETH), 4e16, "collateral view returns the genesis value");
        assertEq(avgMaxThresholdToDelay, 4e16, "D1: threshold-to-delay inherited from Collateral, not hardcoded 0");

        // gap regression: max_borrow_LTV == max_LTV − BORROW_LTV_GAP (3e16).
        assertEq(avgMaxLtv, WETH_LTV, "avgMaxLtv == collateral max LTV (80%)");
        assertEq(
            avgMaxBorrowLtv,
            avgMaxLtv - MembraneConstants.BORROW_LTV_GAP,
            "borrow LTV = max LTV - BORROW_LTV_GAP"
        );
        assertEq(avgMaxBorrowLtv, WETH_LTV - 3e16, "borrow LTV literal == 77%");
    }

    // -----------------------------------------------------------------
    // N1 — timer-only seam regression (sensory D-run 2026-08-14)
    // -----------------------------------------------------------------

    address internal constant KEEPER = address(0x4444);
    address internal constant BIDDER = address(0x5555);

    /// @dev Wire the REAL LiquidationEngine the way DeployFullSystem does
    ///      (script/DeployFullSystem.s.sol:549-559): CDP is positionView +
    ///      feeExtractor + badDebtSink, a REAL LiqQueue (+escrow) is the
    ///      cascade's repayment source. RealWiringFixture constructs the engine
    ///      but never initializes it (no liquidation test needed it before).
    function _wireRealEngine() internal returns (LiqQueue q) {
        LiquidationEscrow esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(address(engine));
        q.addQueue(WETH, 3, 1_000_000e18, IERC20(address(wethToken)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor
            address(q), // liqQueue
            address(cdp), // positionView
            OWNER, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(WETH, IERC20(address(wethToken)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));

        // Seed a real CDT bid so the DelayExpired cascade has repayment depth.
        cdt.mint(BIDDER, 10_000e18);
        vm.stopPrank();
        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 10_000e18);
        q.submitBid(WETH, 1, 10_000e18, address(0));
        vm.stopPrank();
    }

    /// @notice Timer-only seam bug (sensory D-run 2026-08-14): `Cdp.liquidate` on
    ///         a position INSIDE the delay band (maxLtv < LTV <= immediate
    ///         threshold) must arm the engine's delay timer and touch NOTHING.
    ///         BEFORE the fix, the engine's timer-only early-exit left
    ///         `_lastResult.valid == false`, which Cdp's STEP 4.5 read as
    ///         "legacy engine" and FULL-CLOSED the position — wiping an in-band
    ///         borrower. Latent until D1 made the band non-empty (threshold-
    ///         to-delay was hardcoded 0 before).
    ///
    ///         Fixture: 10 WETH @ $2000, borrow 15,000 CDT (75% < borrow cap
    ///         77%), then WETH → $1850 ⇒ LTV = 15000/18500 = 81.081% — inside
    ///         (80%, 83.2%] (threshold = 0.8 × 1.04 = 0.832 via the REAL
    ///         Collateral's 4e16 threshold-to-delay, the D1 value).
    ///
    ///         (a) first liquidate: engine emits LiquidationTimerStarted, debt
    ///             and collateral UNCHANGED, position still open;
    ///         (b) after the 8h delay expires, a second liquidate actually
    ///             seizes: debt reduced (partial target ~3282 CDT via the D2
    ///             restore factor), collateral reduced, timer cleared, position
    ///             still open (true partial, not a full close).
    function test_N1_TimerOnly_DoesNotTouchPosition() public {
        _wireRealEngine();

        // Real position: 10 WETH, 15,000 CDT debt at 75% LTV.
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);
        uint256 cdpWethBefore = wethToken.balanceOf(address(cdp));

        // Drop WETH into the delay band: LTV = 15000/(10 x 1850) = 81.081%.
        oracle.setPrice(WETH, 1850e18);

        uint256 debtBefore = cdp.positionDebt(pid);
        (, uint256[] memory amtsBefore,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(amtsBefore[0], 10e18, "precondition: full collateral");

        // (a) In-band liquidate arms the ENGINE timer and must not settle.
        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationTimerStarted(pid, ALICE, uint64(block.timestamp));
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertTrue(engine.isTimerActive(pid, ALICE), "delay timer armed");
        assertEq(cdp.positionDebt(pid), debtBefore, "timer-only: debt untouched");
        (, uint256[] memory amtsMid,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(amtsMid[0], 10e18, "timer-only: collateral untouched (NOT full-closed)");

        // (b) Past the 8h delay the position is genuinely liquidatable.
        // ONE skip only (via_ir warp folding — RealWiringFixture.sol:462). The
        // RW_Oracle stamps block.timestamp on every read, so no re-seed needed.
        skip(8 hours + 1);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertFalse(engine.isTimerActive(pid, ALICE), "timer cleared after DelayExpired run");
        uint256 debtAfter = cdp.positionDebt(pid);
        assertLt(debtAfter, debtBefore, "DelayExpired: debt actually repaid");
        assertGt(debtAfter, 0, "true partial: position keeps residual debt");
        (, uint256[] memory amtsAfter,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertLt(amtsAfter[0], 10e18, "DelayExpired: collateral actually seized");
        assertGt(amtsAfter[0], 0, "true partial: position keeps collateral");
        // Physical motion: seized WETH left the CDP's custody. (Do NOT assert on
        // the queue's balance — post-N4 the queue custodies nothing; won
        // collateral flows through to the LiquidationEscrow / fee recipients.)
        assertLt(wethToken.balanceOf(address(cdp)), cdpWethBefore, "seized WETH physically left the CDP");
    }

    /// @notice Stale-timer amnesty (owner-ruled 2026-08-15): a timer expired
    ///         for a FURTHER full delay period (age >= 2x liquidationDelay) is
    ///         an abandoned episode — solvent liquidate calls revert and carry
    ///         no fee, so an intervening recovery is never observed on-chain.
    ///         The next in-band call must RESTART the timer (fresh 8h window),
    ///         not classify DelayExpired off the dead episode's clock.
    ///         Within [delay, 2x delay) the episode is live (an expired in-band
    ///         position pays the auction fee, keepers act) — covered by the
    ///         DelayExpired seizure in the test above at 8h + 1.
    function test_N1_StaleTimerAmnesty_RestartsWindow() public {
        _wireRealEngine();
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);

        // Enter the band and arm the timer (episode 1).
        oracle.setPrice(WETH, 1850e18);
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        assertTrue(engine.isTimerActive(pid, ALICE), "episode-1 timer armed");

        // Abandon the episode: nobody touches the position for 2x delay.
        // (In reality: price recovered — solvent calls revert, no keeper is
        // paid to observe it — then re-entered the band. The engine cannot
        // see the path; age is the discriminator. ONE skip only: via_ir warp
        // folding, RealWiringFixture.sol:462.)
        skip(16 hours + 2);

        // Amnesty: the stale timer is cleared and a FRESH one is armed in the
        // same call — debt and collateral untouched, no DelayExpired seizure.
        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationTimerCleared(pid, ALICE);
        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationTimerStarted(pid, ALICE, uint64(block.timestamp));
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertTrue(engine.isTimerActive(pid, ALICE), "fresh episode-2 timer armed");
        // Debt may only have GROWN (16h interest accrual) — any decrease would
        // mean a seizure repaid against it. Collateral is the exact signal.
        assertGe(cdp.positionDebt(pid), debtBefore, "amnesty restart: no debt repaid");
        (, uint256[] memory amts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(amts[0], 10e18, "amnesty restart: collateral untouched");
    }
}
