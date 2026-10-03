// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IGBase} from "./InvertedGhost.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";

/// PHASE SWITCH (owner rulings 2026-09-28, 2026-10-03): entries are TRACK
/// COHORTS for beating the IG — they have no dailies of their own, and EVERY
/// bud into ANY entry of a posted IG pays the overarching IG world:
///   - LIVE: the IG fee -> the WINNER'S POT + the poster's owner fee (any
///     entry: enrolled or not, copied or not — enrolment decides scoring);
///   - WON, the poster chose dailies at creation: the open world's CHALLENGE
///     DAILY bud fee -> owner share to the poster + the challenge-daily pot;
///   - WON, no dailies: ONLY the poster's owner share of the IG fee.
/// Deposits always go to the challenge-daily pot, never the winner's pot.
contract InvertedGhostPhaseTest is IGBase {
    uint256 constant DFEE = 100;       // the challenge daily's bud fee (BYTES)
    uint16 constant D_OWNER_BPS = 1_000;

    function _dailyTerms() internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.budFee = DFEE;
        d.ownerFeeBps = D_OWNER_BPS;
        d.claimBps = 100;
        d.budgetBps = 1_000;
        d.maze.w = 11; // DailySpecs.movement(): an open world's daily needs a maze
        d.maze.h = 11;
        d.maze.openPct = 40;
    }

    /// carol's open world WITH a challenge daily (her terms) + a posted
    /// TIME_BAR challenge (CDT fee, OWNER_BPS to carol).
    function _bossWithDailies() internal returns (uint32 boss) {
        WorldRegistry.ModeSpec memory none;
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, _dailyTerms());
        vm.prank(carol);
        ig.postChallenge(boss, _spec(TIME_BAR), _terms(FEE_CDT, FEE, OWNER_BPS));
    }

    function _entryOf(uint32 parent, address author, uint256 flip) internal returns (uint32 entry) {
        uint256 r = _publish(author, flip);
        vm.prank(author);
        entry = reg.registerEntryWorld(parent, _one(r), "cohort");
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

    function _igPot(uint32 w) internal view returns (uint256 pot) {
        (,,,,,,, pot,,,,) = ig.challengeInfo(w);
    }

    /// LIVE: every entry's bud fee (enrolled or not) funds the winner pot;
    /// WON: every entry's bud fee funds the IG world's challenge daily.
    function test_phase_switch_to_the_challenge_daily() public {
        uint32 boss = _bossWithDailies();
        uint32 entry = _entryOf(boss, alice, 0);
        ig.enroll(entry);
        uint32 loose = _entryOf(boss, dave, 97); // never enrolled
        uint256 igCut = FEE * OWNER_BPS / 10_000;

        // LIVE: the IG fee (CDT) -> winner's pot + poster share, for BOTH entries
        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        _bud(entry, 0);
        _bud(loose, 0);
        assertEq(c0 - cdt.balanceOf(bob), 2 * FEE, "live: the IG fee on every entry");
        assertEq(bytesTok.balanceOf(bob), b0, "live: no dailies fee");
        assertEq(_igPot(boss), 2 * (FEE - igCut), "the winner pot");
        assertEq(ig.owed(boss, carol), 2 * igCut, "poster owner fee");
        assertEq(_dPot(boss), 0);

        // deposits go to the challenge-daily pot (via the open world or any entry)
        vm.prank(dave);
        loops.fund(entry, 500);
        assertEq(_dPot(boss), 500, "an entry deposit lands in the IG world's daily pot");
        assertEq(_igPot(boss), 2 * (FEE - igCut), "a deposit never reaches the winner's pot");

        // WON: every entry bud pays the CHALLENGE DAILY's fee into its pot
        _win(entry);
        assertFalse(ig.isLive(boss));
        c0 = cdt.balanceOf(bob);
        b0 = bytesTok.balanceOf(bob);
        _bud(entry, 1);
        _bud(loose, 1);
        assertEq(cdt.balanceOf(bob), c0, "won: no IG fee");
        assertEq(b0 - bytesTok.balanceOf(bob), 2 * DFEE, "won: the challenge daily's bud fee, every entry");
        uint256 dCut = DFEE * D_OWNER_BPS / 10_000;
        assertEq(_dPot(boss), 500 + 2 * (DFEE - dCut), "won: fees switch to the challenge-daily pot");
        assertEq(_dPot(entry), _dPot(boss), "one pot for the whole challenge");
        assertEq(loops.ownerOwed(boss), 2 * dCut, "the POSTER's dailies owner share");
        assertEq(ig.owed(boss, carol), 2 * igCut, "no IG owner fee after the win (dailies chosen)");
        assertEq(_igPot(boss), 2 * (FEE - igCut), "the winner's pot is final");
        vm.prank(alice);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.claimOwnerFee(entry); // an entry author has no dailies of their own
        uint256 k0 = bytesTok.balanceOf(carol);
        vm.prank(carol);
        loops.claimOwnerFee(boss);
        assertEq(bytesTok.balanceOf(carol) - k0, 2 * dCut, "the poster pulls the dailies owner fee");
        vm.prank(dave);
        loops.fund(boss, 100);
        assertEq(_dPot(boss), 500 + 2 * (DFEE - dCut) + 100, "deposits still allowed after the win");
    }

    /// WON, the IG world has NO dailies: budding charges ONLY the poster's
    /// owner share of the IG fee (owner ruling 2026-09-28, kept 2026-10-03).
    function test_won_without_dailies_charges_the_poster_share() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        uint32 entry = _entry(alice, 0); // IGBase's open world: no dailies
        ig.enroll(entry);
        _bud(entry, 0);
        uint256 igCut = FEE * OWNER_BPS / 10_000;
        uint256 pot0 = _pot();
        assertEq(pot0, FEE - igCut);
        _win(entry);
        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        uint256 owed0 = ig.owed(open, carol);
        _bud(entry, 1);
        assertEq(c0 - cdt.balanceOf(bob), igCut, "won, no dailies: the poster's owner share only");
        assertEq(bytesTok.balanceOf(bob), b0);
        assertEq(ig.owed(open, carol), owed0 + igCut, "accrues to the poster");
        assertEq(_pot(), pot0, "the winner's pot is final");
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(entry, 10);
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(open, 10);

        // a FREE IG (fee 0) charges nothing after the win either
        uint256 t2 = _publish(carol, 97);
        vm.prank(carol);
        uint32 open2 = reg.registerOpenWorld(t2, 400, 100, 60, "free boss");
        vm.prank(carol);
        ig.postChallenge(open2, _spec(TIME_BAR), _terms(FEE_CDT, 0, OWNER_BPS));
        uint32 e2 = _entryOf(open2, alice, 22);
        ig.enroll(e2);
        vm.prank(address(cc));
        ig.onCertified(e2, bob, 0, 5, 5, 1, true);
        c0 = cdt.balanceOf(bob);
        _bud(e2, 0);
        assertEq(cdt.balanceOf(bob), c0, "free IG: free after the win too");
    }

    /// No challenge posted yet: an entry bud pays the open world's dailies
    /// terms (if any) into the challenge-daily pot — never anything of the
    /// entry's own (entries have none).
    function test_unposted_ig_entry_pays_the_challenge_daily_terms() public {
        WorldRegistry.ModeSpec memory none;
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        uint32 boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, _dailyTerms());
        uint32 entry = _entryOf(boss, alice, 0);
        (uint32 dw,,,,) = loops.dailyInfo(entry);
        assertEq(dw, boss, "an entry's dailies world is its IG world");
        uint256 b0 = bytesTok.balanceOf(bob);
        _bud(entry, 0);
        assertEq(b0 - bytesTok.balanceOf(bob), DFEE);
        assertEq(_dPot(boss), DFEE - DFEE * D_OWNER_BPS / 10_000);
        assertEq(loops.ownerOwed(boss), DFEE * D_OWNER_BPS / 10_000, "to the IG world's creator");
    }
}
