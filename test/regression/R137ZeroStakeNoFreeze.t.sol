// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {R125FrozenRouteFixture} from "./R125FrozenRouteCascade.t.sol";

/// @title  R137_ZeroStakeNoFreeze
/// @notice Board defect R137 (found in Q97 by a run on the real contracts).
///         Bad debt reaches `LtvDisco.queueAuction` for an asset that has NO
///         MBRN staked under it. The Disco reserved 0 and opened no MBRN
///         sale, and it still set the asset's freeze flag
///         (`assetAuction[asset].active`). Only the Auction lifts that flag,
///         when a sale ends (`clearBadDebtFreeze`). No sale existed, so
///         nothing ever lifted it. From then on nobody could stake MBRN under
///         the asset, for ever. The owner's `Auction.removeAuction` did not
///         reach it either: it walks the Auction's sale assets.
///
///         The fix: `queueAuction` returns 0 and writes nothing when it has
///         nothing to reserve. The Cdp's waterfall already passes the whole
///         residual on to the next sink in that case.
///
///         REAL Cdp, REAL Auction, REAL LtvDisco, REAL custody clone (the
///         R125 fixture). Only the two tranche sinks are recording stand-ins.
///         Every money assertion is a balance or a state read.
///
///         CLASS DETECTOR (N1): `_assertFrozenIffSaleOpen`. The class is a
///         freeze that nothing can lift. On the real Disco and the real
///         Auction the flag must be set exactly while the Auction holds an
///         open MBRN allocation for the asset. It runs after every step of
///         every test here. The same class is checked under random call
///         sequences by `invariant_frozen_asset_has_a_reservation` in
///         `test/invariants/LtvDiscoInvariants.t.sol`.
///         This suite must stay green.
contract R137ZeroStakeNoFreezeTest is R125FrozenRouteFixture {
    /// @dev The class detector. TWO-SIDED (N10).
    ///      Direction 1, frozen with no sale: every staker of the asset is
    ///      locked out (no deposit, no exit, no move) and nothing ends it. An
    ///      attacker who can cause 1 wei of bad debt on an asset with no
    ///      stake bricks that asset's Disco. Direction 2, a sale with no
    ///      freeze: stakers leave ahead of the slash and the buyers of the
    ///      sale are paid from stake that is no longer there.
    function _assertFrozenIffSaleOpen(bytes32 asset) internal view {
        assertEq(
            realDisco.isAssetFrozen(asset),
            auction.isAllocationActive(asset),
            "the Disco freeze must be set exactly while the Auction has an open MBRN sale for the asset"
        );
    }

    /// INSTANCE REGRESSION 1. No MBRN is staked under USDC. A frozen position
    /// owes 50 CDT and is written off. Red before the fix: the asset's Disco
    /// is frozen with nothing reserved and no sale open.
    function test_R137_badDebtOnAnAssetWithNoStake_doesNotFreezeItsDisco() public {
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);
        _assertFrozenIffSaleOpen(USDC);

        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(cdp.positionDebt(pid), 0, "the debt left the books");
        assertEq(_reserved(USDC), 0, "the Disco holds no stake to reserve");
        assertFalse(auction.mbrnSaleActive(), "no MBRN sale was opened");
        assertFalse(realDisco.isAssetFrozen(USDC), "bad debt with nothing reserved froze the asset's Disco");
        _assertFrozenIffSaleOpen(USDC);
        // The debt still went down the waterfall: the next sinks took it all.
        uint256 absorbed = junior.asked(USDC) + senior.asked(USDC);
        assertGe(absorbed, 50e18, "the whole debt reached the sinks after the Disco");
        assertLe(absorbed, 50e18 + 50e18 / 100, "and not more than the debt");
    }

    /// INSTANCE REGRESSION 2. The user-visible harm. After that write-off a
    /// staker deposits MBRN under the asset, now and a year later.
    /// Red before the fix: `AssetFrozenForAuction(USDC)`.
    function test_R137_afterBadDebtWithNoStake_aStakerCanStillDeposit() public {
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);
        auction.concludeUnsoldBlacklistAuction(pid);

        uint256 s0 = mbrn.balanceOf(STAKER);
        uint256 d0 = mbrn.balanceOf(address(realDisco));
        vm.prank(STAKER);
        bytes32 key = realDisco.submitDeposit(USDC, 50, 100e18, address(0), address(0));
        assertEq(s0 - mbrn.balanceOf(STAKER), 100e18, "the staker paid 100 MBRN");
        assertEq(mbrn.balanceOf(address(realDisco)) - d0, 100e18, "the Disco holds it");
        assertEq(realDisco.depositBalanceOf(key), 100e18, "the deposit is booked");
        assertEq(realDisco.assetTotalMbrn(USDC), 100e18, "the asset's stake is the deposit");
        _assertFrozenIffSaleOpen(USDC);

        vm.warp(block.timestamp + 365 days);
        vm.prank(STAKER);
        realDisco.submitDeposit(USDC, 60, 50e18, address(0), address(0));
        assertEq(realDisco.assetTotalMbrn(USDC), 150e18, "a second deposit a year later");
        _assertFrozenIffSaleOpen(USDC);
    }

    /// INSTANCE REGRESSION 3. The Disco is not lost as a sink. After a write-off
    /// with no stake, MBRN is staked, and a second write-off reserves it and
    /// opens the MBRN sale. Red before the fix: the stake was refused
    /// (`AssetFrozenForAuction`), so the Disco could never absorb again.
    function test_R137_afterAZeroReservation_aLaterBadDebtStillReachesTheDisco() public {
        uint256 pidA = _frozenUnsold(ALICE, 100e18, 50e18);
        auction.concludeUnsoldBlacklistAuction(pidA);
        uint256 sinksAfterA = junior.asked(USDC) + senior.asked(USDC);

        _stakeUnderUsdc(20e18);
        uint256 pidB = _frozenUnsold(BOB, 100e18, 40e18);
        auction.concludeUnsoldBlacklistAuction(pidB);

        assertEq(cdp.positionDebt(pidB), 0, "the second position was written off");
        assertEq(_reserved(USDC), 20e18, "the Disco reserved the stake under the asset");
        assertTrue(auction.mbrnSaleActive(), "the MBRN sale is open");
        assertTrue(realDisco.isAssetFrozen(USDC), "the stake is frozen for the sale");
        _assertFrozenIffSaleOpen(USDC);
        // Conservation of the second debt, both sides: the Disco's 20 plus
        // what the next sinks took is the 40 that left the books.
        uint256 sinksB = junior.asked(USDC) + senior.asked(USDC) - sinksAfterA;
        assertGe(20e18 + sinksB, 40e18, "the second debt has an absorber for all of it");
        assertLe(20e18 + sinksB, 40e18 + 40e18 / 100, "and the sinks took no more than the debt");
    }

    /// NEGATIVE CONTROL. With stake under the asset the freeze must still be
    /// set while the sale runs, it must block a deposit, and the end of the
    /// sale must lift it. The fix must not have removed this. It passes
    /// before and after the fix.
    function test_R137_control_withStake_frozenWhileTheSaleRuns_andTheSaleEndLiftsIt() public {
        _stakeUnderUsdc(20e18);
        uint256 pid = _frozenUnsold(ALICE, 100e18, 50e18);
        auction.concludeUnsoldBlacklistAuction(pid);

        assertTrue(realDisco.isAssetFrozen(USDC), "frozen while the sale runs");
        _assertFrozenIffSaleOpen(USDC);
        vm.prank(STAKER);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, USDC));
        realDisco.submitDeposit(USDC, 50, 100e18, address(0), address(0));

        // ALICE buys the whole sale with CDT she borrowed. The MBRN comes out
        // of the Disco's stake and the sale ends.
        uint256 aM = mbrn.balanceOf(ALICE);
        uint256 dM = mbrn.balanceOf(address(realDisco));
        uint256 aC = cdt.balanceOf(ALICE);
        vm.startPrank(ALICE);
        cdt.approve(address(auction), type(uint256).max);
        auction.buySuppliedMBRN(0, address(0), 20e18);
        vm.stopPrank();
        assertEq(mbrn.balanceOf(ALICE) - aM, 20e18, "the buyer received the 20 MBRN on sale");
        assertEq(dM - mbrn.balanceOf(address(realDisco)), 20e18, "it left the Disco");
        assertLe(aC - cdt.balanceOf(ALICE), 20e18, "the buyer paid at most the reserved CDT");
        assertGt(aC - cdt.balanceOf(ALICE), 0, "and it paid something");

        assertFalse(auction.mbrnSaleActive(), "the sale ended");
        assertFalse(realDisco.isAssetFrozen(USDC), "the end of the sale lifted the freeze");
        _assertFrozenIffSaleOpen(USDC);

        uint256 s0 = mbrn.balanceOf(STAKER);
        vm.prank(STAKER);
        realDisco.submitDeposit(USDC, 50, 100e18, address(0), address(0));
        assertEq(s0 - mbrn.balanceOf(STAKER), 100e18, "a staker can deposit again");
    }

    /// The legacy entry `addBadDebt` shares the code path. Only the Cdp may
    /// call it. With no stake it returns 0 and freezes nothing.
    /// Red before the fix: the asset is frozen.
    function test_R137_addBadDebt_withNoStake_reservesNothing_andDoesNotFreeze() public {
        vm.prank(address(cdp));
        uint256 reserved = realDisco.addBadDebt(USDC, 7e18);
        assertEq(reserved, 0, "nothing to reserve");
        assertFalse(realDisco.isAssetFrozen(USDC), "a zero reservation froze the asset");
        _assertFrozenIffSaleOpen(USDC);

        // N12: still only the Cdp may call the two entries.
        vm.expectRevert(LtvDisco.NotCdp.selector);
        realDisco.addBadDebt(USDC, 7e18);
        vm.expectRevert(LtvDisco.NotCdp.selector);
        realDisco.queueAuction(USDC, 7e18);
    }
}
