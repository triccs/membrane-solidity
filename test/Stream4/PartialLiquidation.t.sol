// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {ILiqQueueLiquidate} from "../../contracts/interfaces/IPhaseD.sol";
import {MockPositionView, MockBadDebtSink} from "../LiquidationEngine.t.sol";
// PROPOSAL D1: `statAt()` is gone; `debtRepaid` comes from the StatsAppended log.
import {StatsAppendedProbe} from "../StatsAppendedProbe.sol";

/// @dev Harness exposing the internal partial-liquidation repay-quantity math
///      (`_getRepayQuantities`) for direct unit testing against Rust parity.
contract LEPartialHarness is LiquidationEngine {
    constructor(address owner_, address gov_, uint256 delay_, bytes32 denom_)
        LiquidationEngine(owner_, gov_, delay_, denom_)
    {}

    function repayQuantities(
        uint256 currentLtv,
        uint256 avgMaxBorrowLtv,
        uint256 creditPrice,
        uint256 totalDebt,
        bytes32[] memory assets,
        uint256[] memory amounts,
        uint256[] memory prices
    ) external view returns (uint256 repayValue, uint256 creditRepayAmount) {
        LiquidationPropagation memory p;
        p.currentLtv = currentLtv;
        p.avgMaxBorrowLtv = avgMaxBorrowLtv;
        p.creditPrice = creditPrice;
        p.totalDebt = totalDebt;
        p.collateralAssets = assets;
        p.collateralAmounts = amounts;
        p.cAssetPrices = prices;
        return _getRepayQuantities(p);
    }
}

/// @notice Test-first spec for F1 partial-liquidation parity. Locks the ported
///         `get_repay_quantities` algorithm (Rust cdp/src/liquidations.rs:457-513)
///         BEFORE it is threaded through the cascade. All values hand-computed.
contract PartialLiquidationRepayQuantitiesTest is Test {
    LEPartialHarness internal h;

    function setUp() public {
        h = new LEPartialHarness(address(this), address(0xBEEF), 28800, bytes32("cdt"));
    }

    function _one(bytes32 a, uint256 amt, uint256 px)
        internal
        pure
        returns (bytes32[] memory A, uint256[] memory M, uint256[] memory P)
    {
        A = new bytes32[](1); A[0] = a;
        M = new uint256[](1); M[0] = amt;
        P = new uint256[](1); P[0] = px;
    }

    /// D2 restore factor (sensory 2026-08-14): repay = loan × (L−B) / (L × (1−B)),
    /// NOT the old rs:475-482 form (L−B)/L × loan, which omitted the /(1−B)
    /// restore factor and under-repaid — bricking every partial once the
    /// post-op solvency assert landed the position back above borrow_LTV.
    /// 0.8 LTV, 0.6 borrow, price 1, debt 1000:
    ///   OLD (L−B)/L           = (0.2/0.8)×1000                   = 250
    ///   NEW (L−B)/(L×(1−B))   = (0.2/(0.8×0.4))×1000 = 0.625×1000 = 625
    function test_PartialTarget_BetweenBorrowAnd100() public view {
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 2000e18, 1e18);
        (uint256 rv, uint256 cra) = h.repayQuantities(8e17, 6e17, 1e18, 1000e18, A, M, P);
        assertEq(rv, 625e18, "repayValue");
        assertEq(cra, 625e18, "creditRepayAmount");
    }

    /// LTV >= 100% targets the FULL debt (intentional divergence from Rust
    /// rs:472-473, which caps at collateral value — see the divergence note in
    /// `_getRepayQuantities`). Venue recall can recover deployed capital beyond
    /// collateral value, so the target must not be collateral-capped; collateral
    /// SALES stay holdings-bounded downstream.
    /// collateral 500 @ price 1, debt 1000 → repayValue 1000, target 1000.
    function test_TargetsFullDebt_WhenLtvAbove100() public view {
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 500e18, 1e18);
        (uint256 rv, uint256 cra) = h.repayQuantities(11e17, 6e17, 1e18, 1000e18, A, M, P);
        assertEq(rv, 1000e18, "repayValue = full loan value, not collateral total");
        assertEq(cra, 1000e18, "creditRepayAmount = total debt");
    }

    /// The debt-minimum floor is a no-op at insolvency (repayValue == loanValue
    /// by construction) — the full-debt target survives a configured minimum.
    function test_FullDebtTarget_UnaffectedByDebtMinimum() public {
        h.setLiqDebtMinimum(300e18);
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 500e18, 1e18);
        (uint256 rv, uint256 cra) = h.repayQuantities(11e17, 6e17, 1e18, 1000e18, A, M, P);
        assertEq(rv, 1000e18, "repayValue = full loan value");
        assertEq(cra, 1000e18, "creditRepayAmount = total debt");
    }

    /// rs:504-508 — credit_repay_amount never exceeds total debt. At insolvency
    /// the target IS the total debt (300), regardless of richer collateral (500).
    function test_ClampsToTotalDebt() public view {
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 500e18, 1e18);
        (, uint256 cra) = h.repayQuantities(11e17, 6e17, 1e18, 300e18, A, M, P);
        assertEq(cra, 300e18, "clamped to totalDebt");
    }

    /// rs:485-494 — debt_minimum floor: a small partial (<min) lifts to the min
    /// when the remaining loan still leaves >= min.
    /// D2 note: under the NEW restore-factor formula the L=0.8/B=0.6 partial is
    /// 625 (see test_PartialTarget_BetweenBorrowAnd100), which now EXCEEDS a 300
    /// min so the floor would never engage. To keep the floor-BINDING intent we
    /// shrink the LTV gap (L=0.65, B=0.6) so the un-floored partial is a sliver:
    ///   un-floored = (0.05/(0.65×0.4))×1000 = 0.19230…×1000 ≈ 192.3   (< 300)
    ///   loan − min = 1000 − 300 = 700 ≥ 300  → lift to the minimum 300.
    function test_DebtMinimumFloor_LiftsToMinimum() public {
        h.setLiqDebtMinimum(300e18);
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 2000e18, 1e18);
        (uint256 rv, uint256 cra) = h.repayQuantities(65e16, 6e17, 1e18, 1000e18, A, M, P);
        assertEq(rv, 300e18, "floored to debtMinimum");
        assertEq(cra, 300e18, "creditRepayAmount");
    }

    /// rs:491-492 — when even the whole loan is below the minimum, repay all.
    function test_DebtMinimumFloor_LoanBelowMin_RepaysAll() public {
        h.setLiqDebtMinimum(2000e18); // min above the whole loan
        (bytes32[] memory A, uint256[] memory M, uint256[] memory P) = _one("atom", 5000e18, 1e18);
        (uint256 rv, uint256 cra) = h.repayQuantities(8e17, 6e17, 1e18, 1000e18, A, M, P);
        assertEq(rv, 1000e18, "repay whole loan value");
        assertEq(cra, 1000e18, "creditRepayAmount = full debt");
    }
}

/// @dev LiqQueue mock that RESPECTS the `maxAmount` cap (a real queue repays at
///      most the CDT-equivalent offered) and records the maxAmount the engine
///      passed — lets us prove the cascade caps repayment at the partial target.
contract MockCapQueue is ILiqQueueLiquidate {
    uint256 public lastMaxAmount;
    uint256 public callCount;
    mapping(bytes32 => uint256) internal _canned;   // good-price received (sold == received)
    mapping(bytes32 => bool) internal _bad;         // bad-price mode
    mapping(bytes32 => uint256) internal _badSold;  // collateral sold (bad price)
    mapping(bytes32 => uint256) internal _badRecv;  // credit received (bad price)

    function setCanned(bytes32 a, uint256 received) external {
        _canned[a] = received;
    }

    /// Bad-price sale: sells `sold` collateral but only returns `recv` credit
    /// (slippage) — used to drive the "partial drains all collateral" case.
    function setBadPrice(bytes32 a, uint256 sold, uint256 recv) external {
        _bad[a] = true;
        _badSold[a] = sold;
        _badRecv[a] = recv;
    }

    function liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address)
        external
        returns (uint256 amountSold, uint256 amountReceived)
    {
        lastMaxAmount = maxAmount;
        callCount++;
        if (_bad[asset]) {
            uint256 r = _badRecv[asset];
            if (r > maxAmount) r = maxAmount; // respect the credit cap
            uint256 s = _badSold[asset];
            if (s > sentAmount) s = sentAmount; // can't sell more than offered
            return (s, r);
        }
        uint256 recv = _canned[asset];
        if (recv > maxAmount) recv = maxAmount; // respect the cap
        return (recv, recv); // price 1: sold == received (good price)
    }

    function totalBidSupply(bytes32) external pure returns (uint256) {
        return type(uint256).max;
    }
}

/// @notice F1 step 2 — flag-ON integration: prove the cascade targets the
///         PARTIAL repay amount (not full debt), caps each source at the
///         remaining target, and routes bad debt only on the seize-all path.
contract PartialLiquidationCascadeTest is Test {
    LiquidationEngine internal engine;
    MockPositionView internal view_;
    MockCapQueue internal queue;
    MockBadDebtSink internal sink;

    bytes32 internal constant ATOM = bytes32("ATOM");

    function setUp() public {
        engine = new LiquidationEngine(address(this), address(0xBEEF), 28800, bytes32("cdt"));
        view_ = new MockPositionView();
        queue = new MockCapQueue();
        sink = new MockBadDebtSink();
        engine.initialize(
            address(sink),  // badDebtSink
            address(0),     // debtAuction
            address(0),     // feeExtractor
            address(queue), // liqQueue
            address(view_), // positionView
            address(0)      // transmuterAssign
        );
    }

    function _arr1(bytes32 a, uint256 v) internal pure returns (bytes32[] memory A, uint256[] memory V) {
        A = new bytes32[](1); A[0] = a;
        V = new uint256[](1); V[0] = v;
    }

    function _setPosition(uint256 debt, uint256 collat, uint256 avgMaxLtv, uint256 avgMaxBorrowLtv, uint256 currentLtv) internal {
        view_.setDebt(debt, 1e18, 0);
        (bytes32[] memory a, uint256[] memory amt) = _arr1(ATOM, collat);
        (, uint256[] memory ratio) = _arr1(ATOM, 1e18);
        (, uint256[] memory price) = _arr1(ATOM, 1e18);
        view_.setCollateral(a, amt, ratio, price, avgMaxLtv, avgMaxBorrowLtv, 0, currentLtv, false);
        queue.setCanned(ATOM, 1_000_000e18); // generous; the cap is what bounds it
    }

    /// True partial: LTV 0.8, borrow 0.6, debt 1000, collat 2000.
    /// D2 restore factor: target = loan × (L−B)/(L×(1−B)) = (0.2/(0.8×0.4))×1000
    /// = 625 (the OLD (L−B)/L form gave 250). Position is over-collateralised;
    /// only 625 should be repaid, the rest is the borrower's residual loan → NO
    /// bad debt.
    function test_PartialLiquidation_RepaysOnlyTarget() public {
        _setPosition(1000e18, 2000e18, 65e16, 6e17, 8e17);

        vm.recordLogs();
        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView, forwarding the original caller (this test contract)
        // as the keeper-fee recipient.
        vm.prank(address(view_));
        engine.liquidate(1, address(0x2222), address(this));

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(queue.lastMaxAmount(), 625e18, "queue request capped at partial target");
        assertEq(e.debtRepaid, 625e18, "repaid only the partial target");
        assertEq(sink.callCount(), 0, "residual debt is NOT bad debt");
    }

    /// Seize-all: LTV 1.1 (>100%), debt 1000, collat 400 → target 400 (all
    /// collateral). Position fully closes; uncovered 600 IS bad debt.
    function test_SeizeAll_RoutesUncoveredAsBadDebt() public {
        _setPosition(1000e18, 400e18, 5e17, 5e17, 11e17);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(2, address(0x2222), address(this));

        // Fee-independent: seize-all fully closes, so any uncovered debt
        // (totalDebt - repaid) is bad debt. Exact split depends on liq fees
        // debiting collateral, so assert the invariant, not a magic number.
        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertLt(e.debtRepaid, 1000e18, "seize-all cannot cover full debt");
        assertEq(sink.callCount(), 1, "uncovered debt routed as bad debt (full close)");
        assertEq(sink.lastAmount(), 1000e18 - e.debtRepaid, "bad debt == totalDebt - repaid");
    }

    /// Insolvency targets the FULL debt, exact-value pin. LTV 1.1, debt 1000,
    /// collat 400. With repayTarget = 1000 (not 400):
    /// - the FEE BASE is capped at seizable collateral (400), so the Euler ramp
    ///   bills a percentage of what is actually liquidated: caller
    ///   min((1.1-0.5)/1.1, FEE_RAMP_CAP) = 20%, no protocol fee (Q58), i.e.
    ///   0.20 * 400 = 80 collateral in fees → 320 survives.
    /// - the queue ask is bounded by HOLDINGS (300), not by a collateral-value
    ///   target — every seizable unit goes toward debt.
    /// - repaid 320, residual 680 books as bad debt.
    ///
    /// RETUNED 2026-11-09 (Q58, owner: protocol liquidation fee deleted).
    /// Was 300/300/700 with the 5 % protocol leg; the borrower's recovery
    /// rises by exactly that leg (0.05 * 400 = 20).
    ///
    /// RETUNED 2026-08-27 (owner ruling, fee-base cap). Was 390/390/610, from
    /// the pre-Euler world where `_applyFeeCap` always fired at insolvency and
    /// clamped the caller to 1%. `fe7c4908`'s Euler rebase dropped the rate
    /// below `collateralValue/repayValue`, silently switching that cap OFF and
    /// billing 20% of FULL DEBT (= 50% of collateral) — recovery fell to 150
    /// and this test went red on master. `fe7c4908` retuned three sibling tests
    /// in this file for the same rebase and missed this one. The fix caps the
    /// fee BASE at collateral value while leaving `p.repayTarget` at full debt,
    /// so the full-debt target and the Euler ramp both survive. 300 is the
    /// post-fix number: strictly better than the broken 150, and lower than the
    /// old 390 because the caller now earns a real ramp fee instead of 1%.
    function test_SeizeAll_TargetsFullDebt_MaximizesRecovery() public {
        _setPosition(1000e18, 400e18, 5e17, 5e17, 11e17);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(2, address(0x2222), address(this));

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(queue.lastMaxAmount(), 320e18, "queue asked for holdings-bounded remainder, not collateral-value target");
        assertEq(e.debtRepaid, 320e18, "all post-fee collateral converted to debt repayment");
        assertEq(sink.lastAmount(), 680e18, "residual bad debt = 1000 - 320");
    }

    /// N1 CLASS DETECTOR for the fee-base defect above. The instance test pins
    /// one arithmetic point and could go green again on a coincidence; this
    /// pins the INVARIANT, so any future fee-curve change that re-detaches the
    /// fee base from seizable collateral fails here regardless of the numbers.
    function test_InsolvencyFees_NeverExceedSeizableCollateral() public {
        // Sweep the insolvent band. Every case has debt > collateral, so
        // `repayTarget` is the full debt and the fee base must clamp.
        uint256[4] memory collats = [uint256(400e18), 250e18, 100e18, 900e18];
        uint256[4] memory ltvs = [uint256(11e17), 15e17, 25e17, 105e16];
        for (uint256 i = 0; i < collats.length; ++i) {
            _setPosition(1000e18, collats[i], 5e17, 5e17, ltvs[i]);
            vm.recordLogs();
            vm.prank(address(view_));
            engine.liquidate(2, address(0x2222), address(this));
            // PROPOSAL D1: re-arm per iteration and read THIS iteration's
            // stat — the same reason the pre-D1 code used `statAt(i)` and not
            // `statAt(0)`: a zero index would re-assert iteration 1 forever.
            StatsAppendedProbe.Stat memory e = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
            // Fees are debited from collateral before the queue ask, so the ask
            // is `collateral - fees`. A fee base detached from collateral eats
            // an unbounded share of the lot as the LTV climbs.
            assertLe(
                queue.lastMaxAmount(),
                collats[i],
                "queue ask exceeds the collateral backing it -- fee base detached from collateral"
            );
            assertGt(
                queue.lastMaxAmount(), 0, "fees consumed the entire lot -- fee base is billing against full debt again"
            );
            assertLe(e.debtRepaid, collats[i], "repaid more than the collateral could ever cover");
        }
    }

    /// Partial that runs collateral dry without clearing the target → the
    /// position fully liquidates and the WHOLE uncovered debt is bad debt
    /// (the post-cascade correction: don't only count shortfall-vs-target).
    function test_Partial_ButCollateralExhausted_AllUncoveredIsBadDebt() public {
        _setPosition(1000e18, 2000e18, 65e16, 6e17, 8e17); // target 250
        // Bad-price sale: the queue sells ALL offered collateral but returns
        // only 10 credit (deep slippage) → collateral drained, target missed.
        queue.setBadPrice(ATOM, 1_000_000e18, 10e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(4, address(0x2222), address(this));

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertLt(e.debtRepaid, 250e18, "fell short of the partial target");
        // collateral is gone → bad debt is ALL uncovered debt, not just the
        // shortfall against the 250 target.
        assertEq(sink.callCount(), 1, "collateral exhausted -> bad debt routed");
        assertEq(sink.lastAmount(), 1000e18 - e.debtRepaid, "bad debt == totalDebt - repaid");
    }
}
