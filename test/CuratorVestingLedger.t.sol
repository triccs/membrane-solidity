// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CuratorVestingLedger} from "../contracts/CuratorVestingLedger.sol";
import {CuratorTenure} from "../contracts/lib/CuratorTenure.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract TenureHarness {
    function w(uint256 first, uint256 nowTs) external pure returns (uint256) {
        return CuratorTenure.weightWad(first, nowTs);
    }
}

/// @notice CuratorVestingLedger: per-tranche linear 4y vesting, mint-on-release,
///         slash mirror `min(s·U, S)` burning only unvested, conservation.
///         All value assertions are on MBRN BALANCE deltas, not events.
contract CuratorVestingLedgerTest is Test {
    MembraneToken mbrn;
    CuratorVestingLedger ledger;

    address points = address(0xB0B);
    address slasher = address(0x5A5);
    address alice = address(0xA11CE);
    address bob = address(0xB0B0);

    uint256 constant D = 4 * 365 days;

    function setUp() public {
        vm.warp(1_000_000);
        mbrn = new MembraneToken("MBRN", "MBRN", address(this));
        ledger = new CuratorVestingLedger(IERC20(address(mbrn)));
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(ledger));
        address[] memory s = new address[](1);
        s[0] = slasher;
        ledger.initialize(points, s);
    }

    function _add(address c, uint256 amt) internal {
        vm.prank(points);
        ledger.addTranche(c, amt);
    }

    function _release(address c) internal returns (uint256 got) {
        uint256 b = mbrn.balanceOf(c);
        vm.prank(c);
        ledger.release();
        got = mbrn.balanceOf(c) - b;
    }

    function _assertConserved() internal view {
        // totalAdded == minted + burned + outstanding, and minted == real supply.
        uint256 outstanding = ledger.releasable(alice) + ledger.unvested(alice)
            + ledger.releasable(bob) + ledger.unvested(bob);
        assertEq(ledger.totalAdded(), ledger.totalMinted() + ledger.totalBurned() + outstanding);
        assertEq(mbrn.totalSupply(), ledger.totalMinted());
    }

    // -----------------------------------------------------------------
    // Auth (N12)
    // -----------------------------------------------------------------

    function test_addTranche_onlyPointsSystem() public {
        vm.expectRevert(abi.encodeWithSelector(CuratorVestingLedger.NotPointsSystem.selector, alice));
        vm.prank(alice);
        ledger.addTranche(alice, 1e18);
    }

    function test_slash_onlySlasher() public {
        _add(alice, 100e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorVestingLedger.NotSlasher.selector, alice));
        vm.prank(alice);
        ledger.applySlashMirror(alice, 1e18, 1e18);
    }

    function test_initialize_oneShot_deployerOnly() public {
        address[] memory s = new address[](0);
        vm.expectRevert(CuratorVestingLedger.AlreadyInitialized.selector);
        ledger.initialize(points, s);
        CuratorVestingLedger l2 = new CuratorVestingLedger(IERC20(address(mbrn)));
        vm.expectRevert(abi.encodeWithSelector(CuratorVestingLedger.NotDeployer.selector, alice));
        vm.prank(alice);
        l2.initialize(points, s);
    }

    // -----------------------------------------------------------------
    // Vesting schedule
    // -----------------------------------------------------------------

    function test_unvestedIsNotMinted() public {
        _add(alice, 400e18);
        assertEq(mbrn.balanceOf(alice), 0);
        assertEq(mbrn.totalSupply(), 0);
        assertEq(ledger.unvested(alice), 400e18);
    }

    function test_linearRelease_quarterHalfFull() public {
        _add(alice, 400e18);
        vm.warp(block.timestamp + D / 4);
        assertEq(_release(alice), 100e18);
        vm.warp(block.timestamp + D / 4);
        assertEq(_release(alice), 100e18);
        vm.warp(block.timestamp + D); // past end
        assertEq(_release(alice), 200e18);
        assertEq(ledger.trancheCount(alice), 0, "fully released tranche pruned");
        vm.expectRevert(CuratorVestingLedger.NothingToRelease.selector);
        vm.prank(alice);
        ledger.release();
        _assertConserved();
    }

    function test_perTrancheTimers_independent() public {
        _add(alice, 100e18);
        vm.warp(block.timestamp + D / 2);
        _add(alice, 100e18); // second tranche starts at the midpoint
        vm.warp(block.timestamp + D / 2);
        // first fully vested, second half vested
        assertEq(_release(alice), 150e18);
        assertEq(ledger.trancheCount(alice), 1);
        _assertConserved();
    }

    function test_departure_forfeitsNothing() public {
        // A curator who never accrues again still vests every tranche in full.
        _add(alice, 100e18);
        vm.warp(block.timestamp + 10 * D);
        assertEq(_release(alice), 100e18);
    }

    function test_releaseIsSelfKeyed() public {
        _add(alice, 100e18);
        vm.warp(block.timestamp + D);
        vm.prank(bob);
        vm.expectRevert(CuratorVestingLedger.NothingToRelease.selector);
        ledger.release();
        assertEq(mbrn.balanceOf(bob), 0);
    }

    function test_trancheCap() public {
        for (uint256 i; i < 64; ++i) _add(alice, 1e18);
        vm.prank(points);
        vm.expectRevert(abi.encodeWithSelector(CuratorVestingLedger.TooManyTranches.selector, alice));
        ledger.addTranche(alice, 1e18);
    }

    // -----------------------------------------------------------------
    // Slash mirror  M = min(s·U, S)
    // -----------------------------------------------------------------

    function test_slash_fractionArm() public {
        _add(alice, 1000e18);
        // s = 10%, S huge  =>  M = s·U = 100e18
        vm.prank(slasher);
        uint256 burned = ledger.applySlashMirror(alice, 0.1e18, type(uint256).max);
        assertEq(burned, 100e18);
        assertEq(ledger.unvested(alice), 900e18);
        _assertConserved();
    }

    function test_slash_amountArm_capsAt2xSlash() public {
        _add(alice, 1000e18);
        // s = 50% (s·U = 500e18) but only S = 20e18 slashed  =>  M = S
        vm.prank(slasher);
        uint256 burned = ledger.applySlashMirror(alice, 0.5e18, 20e18);
        assertEq(burned, 20e18);
        _assertConserved();
    }

    function test_slash_neverTouchesVested_andKeepsEndDate() public {
        _add(alice, 1000e18);
        vm.warp(block.timestamp + D / 2); // 500 vested, 500 unvested
        uint64 end = ledger.tranche(alice, 0).end;
        vm.prank(slasher);
        uint256 burned = ledger.applySlashMirror(alice, 1e18, type(uint256).max); // burn all unvested
        assertEq(burned, 500e18);
        assertEq(ledger.unvested(alice), 0);
        // Vested-but-unreleased survives the slash in full.
        assertEq(_release(alice), 500e18);
        _assertConserved();

        // Partial slash: surviving balance keeps the original unlock date.
        _add(bob, 1000e18);
        vm.warp(block.timestamp + D / 4); // bob: 250 vested, 750 unvested
        end = ledger.tranche(bob, 0).end;
        vm.prank(slasher);
        ledger.applySlashMirror(bob, 0.2e18, type(uint256).max); // burn 150
        assertEq(ledger.tranche(bob, 0).end, end);
        assertEq(ledger.unvested(bob), 600e18);
        vm.warp(end);
        assertEq(_release(bob), 250e18 + 600e18);
        _assertConserved();
    }

    function test_slash_cannotExceedUnvested() public {
        // Attacker direction (slasher bug / huge S): burn must stay <= U.
        _add(alice, 10e18);
        vm.prank(slasher);
        uint256 burned = ledger.applySlashMirror(alice, 1e18, type(uint256).max);
        assertEq(burned, 10e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorVestingLedger.SlashFractionTooHigh.selector, 1e18 + 1));
        vm.prank(slasher);
        ledger.applySlashMirror(alice, 1e18 + 1, 1);
    }

    /// @dev Two-sided bound on the burn (N10). Curator profits if `burned` is
    ///      LOW (keeps more points); a buggy mirror over-burning (> M or > U)
    ///      would hurt honest curators. Both directions asserted, plus full
    ///      conservation across slash + release.
    function testFuzz_slashMirror_boundsAndConservation(
        uint96 a1,
        uint96 a2,
        uint32 gap,
        uint32 elapsed,
        uint64 fracWad,
        uint128 slashAmt
    ) public {
        a1 = uint96(bound(a1, 1, 1e30));
        a2 = uint96(bound(a2, 1, 1e30));
        uint256 frac = bound(fracWad, 0, 1e18);
        _add(alice, a1);
        vm.warp(block.timestamp + bound(gap, 0, D));
        _add(alice, a2);
        vm.warp(block.timestamp + bound(elapsed, 0, 2 * D));

        uint256 u = ledger.unvested(alice);
        uint256 rel = ledger.releasable(alice);
        uint256 m = u * frac / 1e18;
        if (slashAmt < m) m = slashAmt;

        vm.prank(slasher);
        uint256 burned = ledger.applySlashMirror(alice, frac, slashAmt);

        assertLe(burned, m, "over-burn above min(s*U, S)");
        assertGe(burned + ledger.trancheCount(alice) + 2, m, "under-burn beyond per-tranche floor dust");
        assertEq(ledger.unvested(alice), u - burned, "unvested drop == burned");
        assertEq(ledger.releasable(alice), rel, "slash must not touch vested");

        vm.warp(block.timestamp + 2 * D);
        uint256 got = ledger.releasable(alice) == 0 ? 0 : _release(alice);
        assertEq(got + burned, uint256(a1) + uint256(a2), "every point either minted or burned");
        _assertConserved();
    }

    // -----------------------------------------------------------------
    // Tenure weight
    // -----------------------------------------------------------------

    function test_tenureWeight_table() public {
        TenureHarness h = new TenureHarness();
        uint256 t0 = 1_000_000;
        uint256 y = 365 days;
        assertEq(h.w(t0, t0), 1.2e18);
        assertEq(h.w(t0, t0 + y - 1), 1.2e18);
        assertEq(h.w(t0, t0 + y), 1.2e18 + uint256(0.8e18) / 3); // ~1.4667
        assertEq(h.w(t0, t0 + 2 * y), 1.2e18 + uint256(1.6e18) / 3); // ~1.7333
        assertEq(h.w(t0, t0 + 3 * y), 2e18);
        assertEq(h.w(t0, t0 + 30 * y), 2e18);
        assertEq(h.w(t0 + 5, t0), 1.2e18, "future start reads as zero tenure");
    }

    function testFuzz_tenureWeight_monotoneBounded(uint64 a, uint64 b) public {
        TenureHarness h = new TenureHarness();
        (uint256 lo, uint256 hi) = a < b ? (uint256(a), uint256(b)) : (uint256(b), uint256(a));
        uint256 wLo = h.w(0, lo);
        uint256 wHi = h.w(0, hi);
        assertGe(wLo, 1.2e18);
        assertLe(wHi, 2e18);
        assertLe(wLo, wHi);
    }
}
