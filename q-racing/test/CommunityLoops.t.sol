// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommunityBase} from "./CommunityCampaign.t.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";

/// Shared: dailies terms + world builders.
abstract contract LoopsBase is CommunityBase {
    uint256 constant FEE = 100; // BYTES per bud
    uint16 constant OWNER_BPS = 2_000;
    uint256 rung;
    uint256 trialT;

    function setUp() public virtual override {
        super.setUp();
        rung = _publish(alice, 0);
        trialT = _publish(alice, 20);
    }

    /// the 2026-09-27 formula as creator-chosen terms: 1% of the pot per
    /// achiever, capped at one bud fee, 10% of the pot per day
    function _terms() internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.budFee = FEE;
        d.ownerFeeBps = OWNER_BPS;
        d.claimBps = 100;
        d.claimCap = FEE;
        d.budgetBps = 1_000;
    }

    function _world(WorldRegistry.DailiesTerms memory d) internal returns (uint32 w) {
        WorldRegistry.ModeSpec memory none;
        vm.prank(alice);
        w = reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "Alice World", none, d, new uint16[](0), _noGate());
    }

    function _pot(uint32 w) internal view returns (uint256 pot) {
        (,, pot,,) = loops.dailyInfo(w);
    }
}

/// Community DAILIES chosen at world CREATION (owner ruling 2026-09-28):
/// immutable creator terms, funded ONLY by bud fees and permissionless
/// deposits (owner share + dailies pot) — never minted BYTES.
contract CommunityLoopsTest is LoopsBase {
    function test_terms_validated_at_creation() public {
        WorldRegistry.DailiesTerms memory d = _terms();
        WorldRegistry.ModeSpec memory none;
        d.claimBps = 0;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "x", none, d, new uint16[](0), _noGate());
        d = _terms();
        d.claimBps = 2_000; // > budgetBps
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "x", none, d, new uint16[](0), _noGate());
        d = _terms();
        d.feeAsset = 2;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "x", none, d, new uint16[](0), _noGate());
        d = _terms();
        d.ownerFeeBps = 10_001;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "x", none, d, new uint16[](0), _noGate());
        d = _terms();
        d.budgetBps = 10_001;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "x", none, d, new uint16[](0), _noGate());

        // a world without dailies: no daily, no deposits, free buds
        vm.prank(alice);
        uint32 plain = reg.registerWorld(_one(rung), trialT, 400, 100, 60, "plain");
        assertFalse(reg.dailiesOf(plain).enabled);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(plain, 10);
        uint256 p = petNFT.mint(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(plain, 0, p, 1);
        assertEq(bytesTok.balanceOf(bob), b0, "free without dailies");
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.claimDaily(plain, 0);

        // terms are exactly what the creator chose
        uint32 w = _world(_terms());
        WorldRegistry.DailiesTerms memory got = reg.dailiesOf(w);
        assertTrue(got.enabled);
        assertEq(got.budFee, FEE);
        assertEq(got.claimCap, FEE);
        assertEq(reg.dailiesWorld(w), w);
    }

    /// Bud fees split owner/pot; achievers are paid a bounded slice of the pot,
    /// once per wallet per world per day; nothing is ever minted.
    function test_fee_funded_daily() public {
        uint32 world = _world(_terms());
        uint256 supply0 = bytesTok.totalSupply();
        // 10 buds fund the pot: 10 * 100 -> owner 200, pot 800
        for (uint8 i; i < 10; i++) {
            uint256 p = petNFT.mint(dave);
            vm.prank(dave);
            cc.budFromPet(world, i % 9, p, 10 + i);
        }
        assertEq(_pot(world), 800);
        assertEq(loops.ownerEarned(world), 200);
        assertEq(loops.ownerOwed(world), 200);

        uint256 pet = _pet(bob, rung, 64);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 7);
        _train(bob, world, 0, 64);
        assertEq(_pot(world), 880);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        (bool achieved, uint256 paid) = loops.claimDaily(world, 0);
        assertTrue(achieved, "trained bud finishes the daily");
        assertEq(paid, loops.payoutFor(880, 100, FEE, 88), "1% of the pot");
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

        // the creator pulls the owner share
        uint256 a0 = bytesTok.balanceOf(alice);
        vm.prank(alice);
        loops.claimOwnerFee(world);
        assertEq(bytesTok.balanceOf(alice) - a0, 240, "owner share (20%) of 12 paid bud fees");
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.claimOwnerFee(world);

        assertEq(bytesTok.totalSupply(), supply0, "community dailies never mint");
    }

    /// Anyone may top up a world's pot (no owner cut); creator-chosen payout
    /// parameters (5% per achiever, no absolute cap, 20% per day) apply.
    function test_permissionless_fund_and_creator_payout_params() public {
        WorldRegistry.DailiesTerms memory d = _terms();
        d.budFee = 0; // free buds: the pot is funded by deposits only
        d.claimBps = 500;
        d.claimCap = 0;
        d.budgetBps = 2_000;
        uint32 world = _world(d);
        vm.prank(carol);
        bytesTok.approve(address(loops), type(uint256).max);
        vm.prank(carol);
        loops.fund(world, 1_000);
        assertEq(_pot(world), 1_000, "deposits go 100% to the pot");
        assertEq(loops.ownerOwed(world), 0, "no owner cut on deposits");

        uint256 pet = _pet(bob, rung, 64);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 7);
        assertEq(bytesTok.balanceOf(bob), b0, "budFee 0: free buds");
        _train(bob, world, 0, 64);
        vm.prank(bob);
        (bool achieved, uint256 paid) = loops.claimDaily(world, 0);
        assertTrue(achieved);
        assertEq(paid, 50, "5% of the pot, no absolute cap");
        assertEq(loops.dayBudgetLeft(loops.today(), world), 150, "20% day budget, minus the claim");
    }

    /// The payout formula's caps.
    function test_payout_formula() public view {
        assertEq(loops.payoutFor(10_000, 100, 1_000, 1_000), 100, "claimBps of the pot");
        assertEq(loops.payoutFor(1_000_000, 100, 50, 100_000), 50, "never more than claimCap");
        assertEq(loops.payoutFor(1_000_000, 100, 0, 100_000), 10_000, "claimCap 0 = no absolute cap");
        assertEq(loops.payoutFor(10_000, 100, 1_000, 30), 30, "never past the day's budget");
        assertEq(loops.payoutFor(0, 100, 1_000, 1_000), 0);
    }

    /// ENTRY worlds have NO dailies of their own (owner ruling 2026-10-03:
    /// entries are track cohorts for beating the IG): an entry's dailies world
    /// is its OPEN world — its terms, pot, owner-fee accrual (to the poster)
    /// and daily. An open world's terms may carry a bud fee now (charged on
    /// entry buds; post-win once a challenge is posted — test/IGPhase.t.sol).
    function test_entries_resolve_to_their_ig_world() public {
        WorldRegistry.ModeSpec memory none;
        uint256 t = _publish(carol, 21);
        WorldRegistry.DailiesTerms memory cd = _terms();
        vm.prank(carol);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerOpenWorldFull(t, 400, 100, 60, "Boss", none, cd); // a challenge daily needs a maze
        cd.maze.w = 11; // DailySpecs.movement()
        cd.maze.h = 11;
        cd.maze.openPct = 40;
        WorldRegistry.DailiesTerms memory bad = _terms(); // (memory structs alias: a fresh copy)
        bad.maze = cd.maze;
        bad.feeAsset = 2;
        vm.prank(carol);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerOpenWorldFull(t, 400, 100, 60, "Boss", none, bad); // validated like any world
        vm.prank(carol);
        uint32 open = reg.registerOpenWorldFull(t, 400, 100, 60, "Boss", none, cd);

        uint256 r = _publish(dave, 22);
        vm.prank(dave);
        uint32 entry = _regEntry(open, _one(r), "entry");
        assertEq(reg.dailiesWorld(entry), open, "an entry resolves to its open world");
        assertEq(reg.dailiesWorld(open), open);
        assertEq(reg.dailiesOf(entry).budFee, FEE, "the entry reads the IG world's terms");

        // no challenge posted: an entry bud pays the IG world's dailies fee
        // into the IG world's pot; the owner share accrues to the POSTER
        uint256 p = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(entry, 0, p, 1);
        assertEq(_pot(open), FEE - FEE * OWNER_BPS / 10_000);
        assertEq(_pot(entry), _pot(open), "one pot for the whole challenge");
        assertEq(loops.ownerOwed(open), FEE * OWNER_BPS / 10_000);
        vm.prank(dave);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.claimOwnerFee(entry); // the entry author has no dailies of their own
        uint256 c0 = bytesTok.balanceOf(carol);
        vm.prank(carol);
        loops.claimOwnerFee(entry);
        assertEq(bytesTok.balanceOf(carol) - c0, FEE * OWNER_BPS / 10_000, "paid to the IG poster");
        vm.prank(dave);
        loops.fund(entry, 10);
        assertEq(_pot(open), FEE - FEE * OWNER_BPS / 10_000 + 10, "a deposit via an entry funds the IG pot");

        // the daily: claimDaily(open) has no bud; claimDaily(entry) IS the
        // challenge daily (here no maze roller is wired, and an open world has
        // no rungs to fall back on)
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.OpenWorld.selector);
        loops.claimDaily(open, 0);
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NoDailyMaze.selector);
        loops.claimDaily(entry, 0);

        // an IG world WITHOUT dailies: its entries bud free, no pot to fund
        WorldRegistry.DailiesTerms memory off;
        uint256 t2 = _publish(carol, 23);
        vm.prank(carol);
        uint32 open2 = reg.registerOpenWorldFull(t2, 400, 100, 60, "Boss2", none, off);
        uint256 r2 = _publish(alice, 97);
        vm.prank(alice);
        uint32 bare = _regEntry(open2, _one(r2), "no dailies");
        assertFalse(reg.dailiesOf(bare).enabled);
        uint256 b0 = bytesTok.balanceOf(bob);
        uint256 p2 = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(bare, 0, p2, 2);
        assertEq(bytesTok.balanceOf(bob), b0);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(bare, 10);
    }
}
