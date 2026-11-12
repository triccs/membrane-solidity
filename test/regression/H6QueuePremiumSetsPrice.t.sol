// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Q68E2EFixture} from "../gas/Q68Fixture.sol";

/// @title  H6_QueuePremiumSetsPrice
/// @notice H6 (2026-07 audit, FA-11): `PremiumSlot.liqPremium` was written and
///         never read. The queue split the seized collateral pro-rata by CDT,
///         so a bid at ANY premium bought collateral at the oracle price and
///         every rational bidder bid the lowest slot. Rust prices a bid at
///         `oracle_price × (1 − liq_premium)` (`bid.rs:607-608`).
///         The port now does the same: a slot at premium π receives
///         `consumed / (1 − π)` of collateral value. This test must stay green.
///         Real Cdp -> LiquidationEngine -> LiqQueue (no stand-ins).
contract H6QueuePremiumSetsPriceTest is Q68E2EFixture {
    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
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

    /// One bid at 5 %: the bidder must receive collateral worth
    /// `cdt / (1 − 0.05)` at the oracle price, and the borrower must lose
    /// exactly that. Attacker direction: a bidder wants MORE than the slot's
    /// price (over-payment drains the borrower); the borrower wants LESS.
    function test_H6_bidderIsPaidAtTheSlotPrice() public {
        _deployAll();
        (address bidder, uint256 id) = _escrowBid(_slot(500), 900_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        uint256 cdpAtomBefore = atomToken.balanceOf(address(cdp));
        uint256 liqBefore = atomToken.balanceOf(LIQ);
        (, uint256 repaid) = _liq(pid);
        assertGt(repaid, 0);

        uint256 got = _claim(bidder, id);
        // collateral = repaid CDT / price (0.93) / (1 - 5 %)
        uint256 atOracle = repaid * 1e18 / 93e16;
        uint256 want = atOracle * 1e18 / 95e16;
        assertApproxEqRel(got, want, 1e12, "bidder not paid at oracle x (1 - premium)");
        assertGt(got, atOracle, "premium must buy MORE collateral than the oracle price");

        // The borrower pays exactly the bidder's collateral plus the caller fee.
        uint256 fee = atomToken.balanceOf(LIQ) - liqBefore;
        assertApproxEqAbs(cdpAtomBefore - atomToken.balanceOf(address(cdp)), got + fee, 1e6, "borrower's loss != bidder + fee");
    }

    /// Two slots: each is paid at ITS OWN premium (pay-as-bid, Rust parity),
    /// and the lower premium is consumed first.
    function test_H6_eachSlotAtItsOwnPremium() public {
        _deployAll();
        (address a, uint256 ida) = _escrowBid(_slot(10), 100_000e18); // 10 bp
        (address b, uint256 idb) = _escrowBid(_slot(1000), 900_000e18); // 10 %
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (, uint256 repaid) = _liq(pid);
        assertGt(repaid, 100_000e18, "the walk must reach the second slot");

        uint256 gotA = _claim(a, ida);
        uint256 gotB = _claim(b, idb);
        uint256 wantA = uint256(100_000e18) * 1e18 / 93e16 * 1e18 / 999e15;
        uint256 wantB = (repaid - 100_000e18) * 1e18 / 93e16 * 1e18 / 90e16;
        assertApproxEqRel(gotA, wantA, 1e12, "10 bp slot price");
        assertApproxEqRel(gotB, wantB, 1e12, "10 % slot price");
    }

    /// A premium at 0 changes nothing: the oracle price, as before the fix.
    function test_H6_zeroPremiumIsTheOraclePrice() public {
        _deployAll();
        (address bidder, uint256 id) = _escrowBid(0, 900_000e18);
        uint256 pid = _openUnderwater(1_144_000e18, 772_200e18, 93e16);
        (, uint256 repaid) = _liq(pid);
        assertApproxEqRel(_claim(bidder, id), repaid * 1e18 / 93e16, 1e12, "zero premium = oracle price");
    }
}
