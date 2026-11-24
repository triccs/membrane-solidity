// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Q68E2EFixture} from "../gas/Q68Fixture.sol";
import {ISellWallRouter} from "../../contracts/interfaces/ISellWallRouter.sol";

/// @dev Stand-in for the EXTERNAL swap venue behind the sell wall. It pays the
///      oracle value less 1 % in CDT. Used only by the wired control.
contract R124FairWall is ISellWallRouter {
    IERC20 internal immutable cdt;
    uint256 internal immutable priceWad;

    constructor(IERC20 cdt_, uint256 priceWad_) {
        cdt = cdt_;
        priceWad = priceWad_;
    }

    function sellToCdt(address, uint256 amountIn, uint256) external returns (uint256 cdtOut) {
        cdtOut = amountIn * priceWad / 1e18 * 99 / 100;
        cdt.transfer(msg.sender, cdtOut);
    }
}

/// @title  R124_NoRouterWallDebit
/// @notice Board defect R124 (found in Q94, run 2026-11-20). With no sell-wall
///         router on the Cdp, `Cdp.sellCollateralViaWall` sells nothing and
///         returns 0. The engine still took the "sold" collateral off the
///         position (`LiquidationEngine._executeSellWall`). Nothing was sold
///         and nothing was repaid, so:
///           - an underwater position with no bids was closed in one call.
///             The keeper took its fee, the rest of the collateral stayed in
///             the Cdp with no owner, and the whole debt became bad debt;
///           - a thin bid at any premium reverted `LiquidationRaisedLtv`,
///             because the Cdp judged a wall sale that repaid nothing.
///
///         Real Cdp -> LiquidationEngine -> LiqQueue. `Cdp.sellWallRouter` is
///         NOT set. `DeployFullSystem` always sets one, so this is not live on
///         that deploy. `DeployLiquidationCore` allows zero.
///
///         CLASS DETECTOR (N1): `_assertCollateralConserved`. After any
///         liquidation call, the collateral that left the Cdp equals the
///         collateral that left the position's record. It runs here on the
///         three shapes of a call: no router and no bids, no router and a thin
///         bid, and a wired router. Every assertion is a token balance or a
///         debt delta. This suite must stay green.
contract R124NoRouterWallDebitTest is Q68E2EFixture {
    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
    }

    function _recordedAtom(uint256 pid) internal view returns (uint256 amt) {
        (bytes32[] memory assets, uint256[] memory amounts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        for (uint256 i = 0; i < assets.length; ++i) {
            if (assets[i] == ATOM) amt += amounts[i];
        }
    }

    /// @dev The class detector. TWO-SIDED (N10): tokens that left the Cdp and
    ///      the amount taken off the position's record must be EQUAL.
    ///      Attacker direction: a keeper gains when the record falls by MORE
    ///      than the tokens that left. The position closes, the debt becomes
    ///      bad debt for the lenders, and the keeper is paid its fee on a
    ///      liquidation that sold nothing. The other direction (tokens leave
    ///      and the record stays) would let a borrower withdraw twice.
    function _assertCollateralConserved(uint256 cdpAtomBefore, uint256 recordBefore, uint256 pid) internal view {
        uint256 left = cdpAtomBefore - atomToken.balanceOf(address(cdp));
        uint256 debited = recordBefore - _recordedAtom(pid);
        assertEq(debited, left, "the position was debited for collateral that never left the Cdp");
    }

    /// INSTANCE REGRESSION 1. An underwater position, no bids, no router.
    /// Red before the fix: the record lost 1,144,000 ATOM and 228,800 left.
    function test_R124_noRouter_noBids_positionKeepsWhatWasNotSold() public {
        _deployAll();
        assertEq(cdp.sellWallRouter(), address(0), "no router wired");
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 60e16); // LTV 112 %
        uint256 cdpAtom0 = atomToken.balanceOf(address(cdp));
        uint256 rec0 = _recordedAtom(pid);
        uint256 debt0 = cdp.positionDebt(pid);
        uint256 supply0 = cdt.totalSupply();
        assertEq(rec0, 1_144_000e18, "the record holds the deposit");

        // The call may land or revert. Either way nothing may be debited
        // that did not leave. After the fix it reverts `LiquidationRaisedLtv`:
        // with no bids and no router nothing can be sold, and the keeper fee
        // alone would raise the LTV.
        vm.prank(LIQ);
        try cdp.liquidate(pid, ALICE) {
            emit log_string("the call landed");
        } catch (bytes memory err) {
            emit log_named_bytes("the call reverted", err);
        }

        _assertCollateralConserved(cdpAtom0, rec0, pid);
        // No CDT was burned, so no debt may disappear while the position
        // still has collateral that nothing tried to sell.
        assertEq(cdt.totalSupply(), supply0, "nothing was repaid");
        if (_recordedAtom(pid) != 0) {
            assertEq(cdp.positionDebt(pid), debt0, "no debt was written off while collateral was left");
        }
        assertEq(
            atomToken.balanceOf(address(cdp)),
            _recordedAtom(pid),
            "every ATOM in the Cdp belongs to a position"
        );
    }

    /// INSTANCE REGRESSION 2. A thin bid at 1 % premium, no router. The bid
    /// lowers the LTV, so the call must land and only the queue is paid.
    /// Red before the fix: `LiquidationRaisedLtv(1)`.
    function test_R124_noRouter_thinBid_lands_andOnlyTheQueueIsPaid() public {
        _deployAll();
        (address bidder, uint256 id) = _escrowBid(_slot(100), 50_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16); // LTV 72.6 %
        uint256 cdpAtom0 = atomToken.balanceOf(address(cdp));
        uint256 rec0 = _recordedAtom(pid);
        uint256 debt0 = cdp.positionDebt(pid);
        uint256 supply0 = cdt.totalSupply();
        uint256 ltv0 = debt0 * 1e18 / cdp.positionCollateralValue(pid);
        uint256 liq0 = atomToken.balanceOf(LIQ);

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        _assertCollateralConserved(cdpAtom0, rec0, pid);
        (uint256 queueRepaid, uint256 wallRepaid, uint256 wallSold) = engine.lastLiquidationFills();
        assertEq(queueRepaid, 50_000e18, "the queue repaid the whole bid");
        assertEq(wallRepaid, 0, "no wall repayment without a router");
        assertEq(wallSold, 0, "no wall sale without a router");
        // 61 seconds of interest accrue inside the call, so the debt read
        // falls by slightly less than the bid. The CDT burn below is exact.
        assertApproxEqAbs(debt0 - cdp.positionDebt(pid), 50_000e18, 1e18, "debt fell by the bid and by nothing else");
        assertEq(supply0 - cdt.totalSupply(), 50_000e18, "the bid's CDT was burned");
        uint256 ltv1 = cdp.positionDebt(pid) * 1e18 / cdp.positionCollateralValue(pid);
        assertLt(ltv1, ltv0, "a 1 % bid lowers the LTV");

        // Every ATOM that left the Cdp went to the bidder or to the keeper.
        uint256[] memory ids = new uint256[](queue.getBidLoc(ATOM, id).exists ? 1 : 0);
        if (ids.length == 1) ids[0] = id;
        uint256 b0 = atomToken.balanceOf(bidder);
        vm.prank(bidder);
        queue.claimLiquidations(ATOM, ids);
        uint256 bidderGot = atomToken.balanceOf(bidder) - b0;
        assertGt(bidderGot, uint256(50_000e18) * 1e18 / 93e16, "the bidder got more than the oracle amount");
        assertApproxEqAbs(
            bidderGot + (atomToken.balanceOf(LIQ) - liq0),
            cdpAtom0 - atomToken.balanceOf(address(cdp)),
            1e6,
            "what left the Cdp went to the bidder and the keeper"
        );
    }

    /// CONTROL. With a router wired the wall sells, and the same detector
    /// holds: what left the Cdp is what left the record.
    function test_R124_control_wiredRouter_wallSells_andTheRecordMatches() public {
        _deployAll();
        R124FairWall w = new R124FairWall(IERC20(address(cdt)), 93e16);
        vm.startPrank(OWNER);
        cdt.mint(address(w), 10_000_000e18);
        cdp.setSellWallRouter(address(w));
        vm.stopPrank();
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        uint256 cdpAtom0 = atomToken.balanceOf(address(cdp));
        uint256 rec0 = _recordedAtom(pid);
        uint256 supply0 = cdt.totalSupply();

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        _assertCollateralConserved(cdpAtom0, rec0, pid);
        (, uint256 wallRepaid, uint256 wallSold) = engine.lastLiquidationFills();
        assertGt(wallRepaid, 0, "the wall repaid");
        assertGt(wallSold, 0, "the wall sold");
        assertEq(supply0 - cdt.totalSupply(), wallRepaid, "the CDT the wall paid was burned");
        assertGt(atomToken.balanceOf(address(w)), 0, "the wall holds the collateral it bought");
    }
}
