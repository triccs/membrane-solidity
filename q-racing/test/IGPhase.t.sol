// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IGBase} from "./InvertedGhost.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";

/// PHASE SWITCH (owner rulings 2026-09-28): while the IG is live, bud fees into
/// an ENROLLED entry fund the WINNER'S pot (the poster's IG fee terms + poster
/// owner fee). Once won, a bud into that entry follows the ENTRY's OWN dailies
/// terms (chosen by the entry's author at registerEntryWorldFull: entry owner
/// share + the entry's dailies pot) or, if the entry has no dailies, charges
/// nothing extra. Deposits always go to the entry's dailies pot, never the
/// winner's pot.
contract InvertedGhostPhaseTest is IGBase {
    uint256 constant DFEE = 100;       // entry dailies bud fee (BYTES)
    uint16 constant D_OWNER_BPS = 1_000;

    function _dailyTerms() internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.budFee = DFEE;
        d.ownerFeeBps = D_OWNER_BPS;
        d.claimBps = 100;
        d.budgetBps = 1_000;
    }

    /// IGBase's open world + posted TIME_BAR challenge; alice's entry WITH its
    /// own dailies, enrolled.
    function _entryWithDailies(address author, uint256 flip) internal returns (uint32 entry) {
        uint256 r = _publish(author, flip);
        vm.prank(author);
        entry = reg.registerEntryWorldFull(open, _one(r), "curriculum", _dailyTerms());
    }

    function _bud(uint32 entry, uint8 slot) internal {
        uint256 p = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(entry, slot, p, slot);
    }

    function _win(uint32 entry) internal {
        vm.prank(address(cc));
        ig.onCertified(entry, bob, 0, 5, 5, 1, true);
    }

    function _dPot(uint32 w) internal view returns (uint256 pot) {
        (,, pot,,) = loops.dailyInfo(w);
    }

    function test_phase_switch_with_entry_dailies() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        uint32 entry = _entryWithDailies(alice, 0);
        ig.enroll(entry);
        uint256 igCut = FEE * OWNER_BPS / 10_000;

        // LIVE: the IG fee (CDT) -> winner's pot + poster share; entry dailies untouched
        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        _bud(entry, 0);
        assertEq(c0 - cdt.balanceOf(bob), FEE, "live: IG fee");
        assertEq(bytesTok.balanceOf(bob), b0, "live: no dailies fee");
        assertEq(_pot(), FEE - igCut);
        assertEq(ig.owed(open, carol), igCut, "poster owner fee unchanged");
        assertEq(_dPot(entry), 0);

        // deposits go to the ENTRY's dailies pot in both phases, never the winner's pot
        vm.prank(dave);
        loops.fund(entry, 500);
        assertEq(_dPot(entry), 500);
        assertEq(_pot(), FEE - igCut, "a deposit never reaches the winner's pot");

        // WON: every bud now pays the ENTRY's dailies fee into the entry's pot
        _win(entry);
        assertFalse(ig.isLive(open));
        c0 = cdt.balanceOf(bob);
        b0 = bytesTok.balanceOf(bob);
        _bud(entry, 1);
        assertEq(cdt.balanceOf(bob), c0, "won: no IG fee");
        assertEq(b0 - bytesTok.balanceOf(bob), DFEE, "won: the entry's full dailies bud fee");
        uint256 dCut = DFEE * D_OWNER_BPS / 10_000;
        assertEq(_dPot(entry), 500 + DFEE - dCut, "won: fees switch to the entry's dailies pot");
        assertEq(loops.ownerOwed(entry), dCut, "the entry AUTHOR's owner share");
        assertEq(ig.owed(open, carol), igCut, "the poster earns nothing after the win");
        assertEq(_pot(), FEE - igCut, "the winner's pot is final");
        uint256 a0 = bytesTok.balanceOf(alice);
        vm.prank(alice);
        loops.claimOwnerFee(entry);
        assertEq(bytesTok.balanceOf(alice) - a0, dCut, "entry author pulls the owner fee");
        vm.prank(dave);
        loops.fund(entry, 100);
        assertEq(_dPot(entry), 500 + DFEE - dCut + 100, "deposits still allowed after the win");
    }

    /// Won, entry WITHOUT dailies: nothing extra is charged (owner ruling
    /// 2026-09-28 default; flagged alternative: the poster's owner share).
    function test_phase_switch_without_entry_dailies() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        uint32 entry = _entry(alice, 0); // plain registerEntryWorld: no dailies
        ig.enroll(entry);
        _bud(entry, 0);
        uint256 pot0 = _pot();
        assertEq(pot0, FEE - FEE * OWNER_BPS / 10_000);
        _win(entry);
        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        uint256 owed0 = ig.owed(open, carol);
        _bud(entry, 1);
        assertEq(cdt.balanceOf(bob), c0, "won, no entry dailies: nothing charged");
        assertEq(bytesTok.balanceOf(bob), b0);
        assertEq(ig.owed(open, carol), owed0, "no poster share after the win");
        assertEq(_pot(), pot0);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(entry, 10);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(open, 10);
    }

    /// Pre-win, an UN-enrolled entry with dailies pays ITS OWN dailies fee into
    /// its own pot (the IG fee applies only to enrolled entries); an enrolled
    /// sibling entry's pot is untouched — every entry has a separate pot.
    function test_unenrolled_entry_pays_its_own_dailies_fee() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        uint32 enrolledE = _entryWithDailies(alice, 0);
        ig.enroll(enrolledE);
        uint32 loose = _entryWithDailies(dave, 97);
        uint256 c0 = cdt.balanceOf(bob);
        _bud(loose, 0);
        assertEq(cdt.balanceOf(bob), c0, "no IG fee: not enrolled");
        assertEq(_dPot(loose), DFEE - DFEE * D_OWNER_BPS / 10_000);
        assertEq(loops.ownerOwed(loose), DFEE * D_OWNER_BPS / 10_000, "to the loose entry's author");
        assertEq(_dPot(enrolledE), 0, "separate pots per entry");
        assertEq(_pot(), 0, "nothing reaches the winner's pot");
    }

    /// The CHALLENGE daily's pot (the open world's own dailies, 2026-09-29) is
    /// deposit-funded only, in both phases: live, an enrolled entry's bud fee
    /// funds the winner pot; won, the entry's own dailies pot. Decision (flag):
    /// no bud-fee share reaches the challenge daily's pot.
    function test_challenge_daily_pot_is_deposit_only_in_both_phases() public {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory cd = _dailyTerms();
        cd.budFee = 0;
        cd.ownerFeeBps = 0;
        cd.maze.w = 11; // DailySpecs.movement()
        cd.maze.h = 11;
        cd.maze.openPct = 40;
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        uint32 boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, cd);
        vm.prank(carol);
        ig.postChallenge(boss, _spec(TIME_BAR), _terms(FEE_CDT, FEE, OWNER_BPS));
        uint256 r = _publish(alice, 0);
        vm.prank(alice);
        uint32 entry = reg.registerEntryWorldFull(boss, _one(r), "A", _dailyTerms());
        ig.enroll(entry);
        vm.prank(dave);
        loops.fund(boss, 500);

        _bud(entry, 0); // live: the IG fee
        (,,,,,,, uint256 igPot,,,,) = ig.challengeInfo(boss);
        assertEq(igPot, FEE - FEE * OWNER_BPS / 10_000, "live: the winner pot");
        assertEq(_dPot(boss), 500, "challenge pot: deposits only");
        assertEq(_dPot(entry), 0);

        vm.prank(address(cc));
        ig.onCertified(entry, bob, 0, 5, 5, 1, true); // won
        _bud(entry, 1); // won: the entry's own dailies fee
        assertEq(_dPot(entry), DFEE - DFEE * D_OWNER_BPS / 10_000);
        assertEq(_dPot(boss), 500, "challenge pot: deposits only");
        assertEq(loops.ownerOwed(boss), 0, "no owner fee on a deposit-only pot");
    }

    /// No challenge posted: an entry is an ordinary community world with its
    /// own dailies (or none).
    function test_entry_dailies_without_a_challenge() public {
        uint32 entry = _entryWithDailies(alice, 0);
        uint256 b0 = bytesTok.balanceOf(bob);
        _bud(entry, 0);
        assertEq(b0 - bytesTok.balanceOf(bob), DFEE);
        assertEq(_dPot(entry), DFEE - DFEE * D_OWNER_BPS / 10_000);
        (uint32 dw,,,,) = loops.dailyInfo(entry);
        assertEq(dw, entry);
    }
}
