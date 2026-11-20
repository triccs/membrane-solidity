// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Q68E2EFixture} from "../gas/Q68Fixture.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {ISellWallRouter} from "../../contracts/interfaces/ISellWallRouter.sol";

/// @dev Stand-in for the EXTERNAL swap venue behind the pluggable sell wall
///      (`ISellWallRouter`). It pays `oracle value x (1 - slip)` in CDT for the
///      collateral it was sent. The contracts under test (Cdp, engine, queue)
///      are the real ones.
contract Q94SlippingWall is ISellWallRouter {
    IERC20 internal immutable cdt;
    uint256 internal immutable priceWad;
    uint256 public slipWad;

    constructor(IERC20 cdt_, uint256 priceWad_, uint256 slipWad_) {
        cdt = cdt_;
        priceWad = priceWad_;
        slipWad = slipWad_;
    }

    function sellToCdt(address, uint256 amountIn, uint256) external returns (uint256 cdtOut) {
        cdtOut = amountIn * priceWad / 1e18 * (1e18 - slipWad) / 1e18;
        cdt.transfer(msg.sender, cdtOut);
    }
}

/// @title  Q94_QueueFillMayRaiseLtv
/// @notice Owner ruling 2026-11-19 (board Q89 decision D1, option B): "B, can't
///         have liquidations waiting for better bids." A liquidation may raise
///         a position's LTV when the fill comes from the liquidation queue.
///
///         Before: `Cdp.liquidate` reverted `LiquidationRaisedLtv` whenever
///         the call left a higher LTV, unless the engine armed a continuation
///         timer. A queue fill at a premium above `1 - LTV` that did not meet
///         the repay target therefore reverted on every retry. The
///         liquidation waited for better bids.
///
///         After: the check does not judge what the queue did. It still judges
///         the sell wall, against the LTV the position had when the call
///         began. A call with no queue fill is checked exactly as before.
///
///         Real Cdp -> LiquidationEngine -> LiqQueue, with the sell wall wired
///         as the full deploy wires it. Balance and debt deltas are asserted,
///         not events. The CDP-side rule cases (queue only, the wall at the
///         line) are in `test/Cdp.t.sol` (`test_Q94_*`). This suite must stay
///         green.
contract Q94QueueFillMayRaiseLtvTest is Q68E2EFixture {
    uint256 internal constant PRICE = 93e16;

    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    /// @dev Slot 59 is 50 %, the highest premium the queue accepts
    ///      (`LiqQueue.MAX_PREMIUM`). The worst case for the borrower.
    function _maxSlot() internal pure override returns (uint256) {
        return 59;
    }

    function _ltv(uint256 pid) internal view returns (uint256) {
        return cdp.positionDebt(pid) * 1e18 / cdp.positionCollateralValue(pid);
    }

    function _wall(uint256 slipWad) internal returns (Q94SlippingWall w) {
        w = new Q94SlippingWall(IERC20(address(cdt)), PRICE, slipWad);
        vm.startPrank(OWNER);
        cdt.mint(address(w), 10_000_000e18);
        cdp.setSellWallRouter(address(w));
        vm.stopPrank();
    }

    function _claim(address u, uint256 id) internal returns (uint256 got) {
        // A fully drained bid has no record left: its collateral sits in the
        // bidder's aggregate, claimed with an empty id list.
        uint256[] memory ids = new uint256[](queue.getBidLoc(ATOM, id).exists ? 1 : 0);
        if (ids.length == 1) ids[0] = id;
        uint256 b0 = atomToken.balanceOf(u);
        vm.prank(u);
        queue.claimLiquidations(ATOM, ids);
        got = atomToken.balanceOf(u) - b0;
    }

    // -----------------------------------------------------------------
    // The regression: a queue fill that raises the LTV must land.
    // The sell wall is wired, as in `DeployFullSystem`. So a queue fill that
    // is smaller than the repay target is followed by the wall in the same
    // call. The wall here sells at 1 % under the oracle price.
    // -----------------------------------------------------------------

    /// One bid at 50 % that is smaller than the repay target. The wall sells
    /// the rest at a fair price. The whole call leaves a higher LTV because of
    /// the queue's price alone.
    /// Attacker direction: nobody gains from the revert. The loser is the
    /// protocol, which keeps an insolvent position it could have reduced.
    /// Red before the fix: `LiquidationRaisedLtv(1)`.
    function test_Q94_queueFillAtHighPremium_plusFairSellWall_landsAndRaisesLtv() public {
        _deployAll();
        Q94SlippingWall w = _wall(1e16);
        (address bidder, uint256 id) = _escrowBid(_slot(5000), 100_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, PRICE);

        uint256 ltvPre = _ltv(pid);
        uint256 debtPre = cdp.positionDebt(pid);
        uint256 cdpAtomPre = atomToken.balanceOf(address(cdp));
        uint256 liqPre = atomToken.balanceOf(LIQ);
        uint256 wallAtomPre = atomToken.balanceOf(address(w));
        uint256 wallCdtPre = cdt.balanceOf(address(w));

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Debt: the queue repaid the whole bid and the wall repaid what it paid.
        uint256 wallPaid = wallCdtPre - cdt.balanceOf(address(w));
        uint256 repaid = debtPre - cdp.positionDebt(pid);
        assertGt(wallPaid, 0, "the wall repaid debt");
        assertApproxEqRel(repaid, 100_000e18 + wallPaid, 1e13, "debt fell by the bid plus the wall proceeds");
        assertEq(queue.totalBidSupply(ATOM), 0, "the bid is spent");

        // The bidder is paid at oracle x (1 - 50 %): twice the oracle amount.
        uint256 got = _claim(bidder, id);
        assertApproxEqRel(got, uint256(100_000e18) * 1e18 / PRICE * 2, 1e12, "bidder paid at its premium");

        // Custody: the position lost the bidder's collateral, the wall's and the fee.
        uint256 fee = atomToken.balanceOf(LIQ) - liqPre;
        uint256 toWall = atomToken.balanceOf(address(w)) - wallAtomPre;
        assertApproxEqAbs(
            cdpAtomPre - atomToken.balanceOf(address(cdp)), got + toWall + fee, 1e6, "position loss = bidder + wall + fee"
        );

        // The point of the ruling: the LTV is HIGHER and the call still landed.
        assertGt(_ltv(pid), ltvPre, "this call raises the LTV");
        assertGt(cdp.positionDebt(pid), 0, "position stays open");
    }

    /// Bids at 50 % arrive one after another. Every call lands. The
    /// liquidation runs to its end and never waits for a better bid.
    /// Red before the fix: the first call reverts `LiquidationRaisedLtv(1)`.
    function test_Q94_highPremiumBidsOneAfterAnother_liquidationRunsToTheEnd() public {
        _deployAll();
        Q94SlippingWall w = _wall(1e16);
        uint256 wallCdt0 = cdt.balanceOf(address(w));
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, PRICE);
        uint256 debt0 = cdp.positionDebt(pid);
        uint256 worst = _ltv(pid);
        uint256 calls;
        uint256 bidsPlaced;
        // 70 % is the maximum LTV of the fixture asset.
        while (cdp.positionDebt(pid) != 0 && _ltv(pid) > 70e16 && calls < 40) {
            _escrowBid(_slot(5000), 100_000e18);
            bidsPlaced += 100_000e18;
            (, uint256 r) = _liq(pid);
            assertGt(r, 0, "a call with a bid in the queue must reduce the debt");
            ++calls;
            if (cdp.positionDebt(pid) != 0 && _ltv(pid) > worst) worst = _ltv(pid);
        }
        assertLt(calls, 40, "the liquidation ended");
        assertGt(calls, 1, "it took more than one call");

        // Money that really repaid debt: the bids the queue spent and the CDT
        // the wall paid. The rest of the debt was written off as bad debt.
        uint256 byQueue = bidsPlaced - queue.totalBidSupply(ATOM);
        uint256 byWall = wallCdt0 - cdt.balanceOf(address(w));
        assertEq(cdp.positionDebt(pid), 0, "the position is closed at the end");
        assertLt(byQueue + byWall, debt0, "bad debt remains");
        // What bounds the rise: the premium grid (50 % at most) and the
        // collateral itself. Nothing stops the LTV at 100 %.
        assertGt(worst, 1e18, "the LTV passed 100 % while the position was open");
        emit log_named_uint("calls", calls);
        emit log_named_uint("debt at start", debt0);
        emit log_named_uint("repaid by the queue", byQueue);
        emit log_named_uint("repaid by the sell wall", byWall);
        emit log_named_uint("written off as bad debt (start - queue - wall)", debt0 - byQueue - byWall);
        emit log_named_uint("highest LTV seen while open (1e18 = 100 %)", worst);
    }

    // -----------------------------------------------------------------
    // Controls: the barrier still holds for a fill that is not a queue fill.
    // -----------------------------------------------------------------

    /// No bid in the queue. The sell wall pays 60 % of the oracle value.
    /// Attacker direction: a keeper that moves the pool wants MORE collateral
    /// out per unit of debt repaid. That is a higher LTV. Must revert, before
    /// and after the fix, and nothing may stick.
    function test_Q94_control_sellWallFillThatRaisesLtv_stillReverts() public {
        _deployAll();
        _wall(40e16);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, PRICE);
        uint256 debtPre = cdp.positionDebt(pid);
        uint256 cvPre = cdp.positionCollateralValue(pid);

        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);

        assertEq(cdp.positionCollateralValue(pid), cvPre, "rolled back");
        assertApproxEqRel(cdp.positionDebt(pid), debtPre, 1e13, "rolled back");
    }

    /// Positive control for the test above: the same wall at 1 % slippage
    /// lands and lowers the LTV. So the revert above comes from the price.
    function test_Q94_control_sellWallFillAtAFairPrice_lands() public {
        _deployAll();
        _wall(1e16);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, PRICE);
        uint256 ltvPre = _ltv(pid);
        (, uint256 repaid) = _liq(pid);
        assertGt(repaid, 0, "the wall repaid debt");
        assertLt(_ltv(pid), ltvPre, "a fair wall fill lowers the LTV");
    }

    /// A queue fill does NOT switch the barrier off for the sell wall. One
    /// bid at 50 % fills, then the wall sells the rest at 60 % of the oracle
    /// value. Attacker direction: a keeper posts one small bid so that its
    /// sandwich of the wall is not checked. Must revert, before and after.
    function test_Q94_control_queueFillDoesNotExcuseABadSellWallFill() public {
        _deployAll();
        _wall(40e16);
        _escrowBid(_slot(5000), 5e18); // the minimum bid
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, PRICE);
        uint256 cvPre = cdp.positionCollateralValue(pid);

        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);

        assertEq(cdp.positionCollateralValue(pid), cvPre, "rolled back");
        assertEq(queue.totalBidSupply(ATOM), 5e18, "the bid is not spent");
    }
}
