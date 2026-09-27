// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommunityBase} from "./CommunityCampaign.t.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";

/// Community DAILIES: owner-toggled, funded ONLY by the world's own bud fees
/// (owner share + daily pool) — never minted BYTES.
contract CommunityLoopsTest is CommunityBase {
    uint256 constant FEE = 100; // BYTES per bud
    uint16 constant OWNER_BPS = 2_000;
    uint256 rung;
    uint32 world;

    function setUp() public override {
        super.setUp();
        rung = _publish(alice, 0);
        uint256 trialT = _publish(alice, 20);
        vm.prank(alice);
        world = reg.registerWorld(_one(rung), trialT, 400, 100, 60, "Alice World");
    }

    function _configure() internal {
        vm.prank(alice);
        loops.configureDailies(world, 1 /* BYTES */, FEE, OWNER_BPS);
    }

    function test_configure_guards() public {
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.configureDailies(world, 1, FEE, OWNER_BPS);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CommunityLoops.BadFeeAsset.selector, uint8(2)));
        loops.configureDailies(world, 2, FEE, OWNER_BPS);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CommunityLoops.OwnerFeeTooHigh.selector, uint256(10_001)));
        loops.configureDailies(world, 1, FEE, 10_001);
        // open / entry worlds use the IG fee instead
        uint256 t = _publish(carol, 21);
        vm.prank(carol);
        uint32 open = reg.registerOpenWorld(t, 400, 100, 60, "Boss");
        vm.prank(carol);
        vm.expectRevert(CommunityLoops.NotNormalWorld.selector);
        loops.configureDailies(open, 1, FEE, 0);
        // one-shot: terms immutable
        _configure();
        vm.prank(alice);
        vm.expectRevert(CommunityLoops.AlreadyConfigured.selector);
        loops.configureDailies(world, 0, 1, 0);
        // unconfigured worlds have no daily
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotConfigured.selector);
        loops.claimDaily(open, 0);
    }

    /// Bud fees split owner/pool; achievers are paid a bounded slice of the
    /// pool, once per wallet per world per day; nothing is ever minted.
    function test_fee_funded_daily() public {
        uint256 supply0 = bytesTok.totalSupply();
        // unconfigured: budding is free
        uint256 p0 = petNFT.mint(dave);
        uint256 d0 = bytesTok.balanceOf(dave);
        vm.prank(dave);
        cc.budFromPet(world, 0, p0, 1);
        assertEq(bytesTok.balanceOf(dave), d0, "free before dailies");

        _configure();
        // 10 buds fund the pool: 10 * 100 -> owner 200, pool 800
        for (uint8 i; i < 10; i++) {
            uint256 p = petNFT.mint(dave);
            vm.prank(dave);
            cc.budFromPet(world, i % 9, p, 10 + i);
        }
        (,,,,,, uint256 pool, uint256 ownerEarned) = loops.dailyInfo(world);
        assertEq(pool, 800);
        assertEq(ownerEarned, 200);
        assertEq(loops.ownerOwed(world), 200);

        // bob's trained bud achieves the daily
        uint256 pet = _pet(bob, rung, 64);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 7);
        _train(bob, world, 0, 64);
        (,,,,,, pool,) = loops.dailyInfo(world);
        assertEq(pool, 880);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        (bool achieved, uint256 paid) = loops.claimDaily(world, 0);
        assertTrue(achieved, "trained bud finishes the daily");
        assertEq(paid, loops.payoutFor(880, FEE, 88), "1% of the pool");
        assertEq(paid, 8);
        assertEq(bytesTok.balanceOf(bob) - b0, 8);
        assertEq(loops.dayBudgetLeft(loops.today(), world), 80, "10% day budget, minus the claim");

        // once per wallet per world per day, even with a second bud
        uint256 pet2 = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(world, 1, pet2, 8);
        vm.prank(bob);
        (, uint256 paid2) = loops.claimDaily(world, 0);
        assertEq(paid2, 0, "already claimed today");

        // an untrained bud does not achieve and is not paid
        vm.prank(dave);
        (bool ach3, uint256 paid3) = loops.claimDaily(world, 0);
        assertFalse(ach3);
        assertEq(paid3, 0);

        // next day: claim again
        vm.warp(1_800_000_000 + 1 days);
        vm.prank(bob);
        (, uint256 paid4) = loops.claimDaily(world, 0);
        assertGt(paid4, 0);

        // owner pulls the owner fee
        uint256 a0 = bytesTok.balanceOf(alice);
        vm.prank(alice);
        loops.claimOwnerFee(world);
        assertEq(bytesTok.balanceOf(alice) - a0, 240, "owner share (20%) of 12 paid bud fees");
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.claimOwnerFee(world);

        assertEq(bytesTok.totalSupply(), supply0, "community dailies never mint");
    }

    /// Toggling OFF stops fee collection only — claims keep paying from the
    /// pool, so the owner can never strand budders' money.
    function test_toggle_off_keeps_paying() public {
        _configure();
        for (uint8 i; i < 5; i++) {
            uint256 p = petNFT.mint(dave);
            vm.prank(dave);
            cc.budFromPet(world, i, p, 10 + i);
        }
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.setDailiesOn(world, false);
        vm.prank(alice);
        loops.setDailiesOn(world, false);
        uint256 pet = _pet(bob, rung, 64);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 7);
        assertEq(bytesTok.balanceOf(bob), b0, "off: budding is free");
        _train(bob, world, 0, 64);
        vm.prank(bob);
        (bool achieved, uint256 paid) = loops.claimDaily(world, 0);
        assertTrue(achieved);
        assertEq(paid, 4, "off: still pays 1% of the 400 pool");
    }

    /// The payout formula's three caps.
    function test_payout_formula() public view {
        assertEq(loops.payoutFor(10_000, 1_000, 1_000), 100, "1% of the pool");
        assertEq(loops.payoutFor(1_000_000, 50, 100_000), 50, "never more than one bud fee");
        assertEq(loops.payoutFor(10_000, 1_000, 30), 30, "never past the day's budget");
        assertEq(loops.payoutFor(0, 1_000, 1_000), 0);
    }
}
