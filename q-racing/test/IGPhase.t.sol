// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IGBase} from "./InvertedGhost.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";

/// PHASE SWITCH (owner rulings 2026-09-28): while the IG is live, bud fees fund
/// the WINNER'S pot; once won they go to the world's DAILIES pot (if the world
/// chose dailies at creation — the full dailies bud fee) or, without dailies,
/// only the owner share of the IG fee is charged. Deposits always go to the
/// dailies pot, never the winner's pot.
contract InvertedGhostPhaseTest is IGBase {
    uint256 constant DFEE = 100;       // dailies bud fee (BYTES)
    uint16 constant D_OWNER_BPS = 1_000;

    function _dailyTerms() internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.budFee = DFEE;
        d.ownerFeeBps = D_OWNER_BPS;
        d.claimBps = 100;
        d.budgetBps = 1_000;
    }

    function _openWithDailies() internal returns (uint32 w, uint32 entry) {
        WorldRegistry.ModeSpec memory none;
        uint256 t = _publish(carol, 21);
        vm.prank(carol);
        w = reg.registerOpenWorldFull(t, 400, 100, 60, "Boss+dailies", none, _dailyTerms());
        vm.prank(carol);
        ig.postChallenge(w, _spec(TIME_BAR), _terms(FEE_CDT, FEE, OWNER_BPS));
        uint256 r = _publish(alice, 0);
        vm.prank(alice);
        entry = reg.registerEntryWorld(w, _one(r), "curriculum");
        ig.enroll(entry);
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

    function _igPot(uint32 w) internal view returns (uint256 pot) {
        (,,,,,,, pot,,,,) = ig.challengeInfo(w);
    }

    function _dPot(uint32 w) internal view returns (uint256 pot) {
        (,, pot,,) = loops.dailyInfo(w);
    }

    function test_phase_switch_with_dailies() public {
        (uint32 w, uint32 entry) = _openWithDailies();
        vm.prank(bob);
        bytesTok.approve(address(loops), type(uint256).max);
        uint256 igCut = FEE * OWNER_BPS / 10_000;

        // LIVE: the IG fee (CDT) -> winner's pot + poster share; dailies untouched
        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        _bud(entry, 0);
        assertEq(c0 - cdt.balanceOf(bob), FEE, "live: IG fee");
        assertEq(bytesTok.balanceOf(bob), b0, "live: no dailies fee");
        assertEq(_igPot(w), FEE - igCut);
        assertEq(_dPot(w), 0);

        // deposits go to the dailies pot in BOTH phases, never the winner's pot
        vm.prank(dave);
        bytesTok.approve(address(loops), type(uint256).max);
        vm.prank(dave);
        loops.fund(entry, 500);
        assertEq(_dPot(w), 500);
        assertEq(_igPot(w), FEE - igCut, "a deposit never reaches the winner's pot");

        // WON: every bud now pays the world's DAILIES fee into the dailies pot
        _win(entry);
        assertFalse(ig.isLive(w));
        c0 = cdt.balanceOf(bob);
        b0 = bytesTok.balanceOf(bob);
        _bud(entry, 1);
        assertEq(cdt.balanceOf(bob), c0, "won: no IG fee");
        assertEq(b0 - bytesTok.balanceOf(bob), DFEE, "won: the full dailies bud fee");
        uint256 dCut = DFEE * D_OWNER_BPS / 10_000;
        assertEq(_dPot(w), 500 + DFEE - dCut, "won: fees switch to the dailies pot");
        assertEq(loops.ownerOwed(w), dCut, "owner share applies after the switch");
        assertEq(_igPot(w), FEE - igCut, "the winner's pot is final");
        vm.prank(dave);
        loops.fund(w, 100);
        assertEq(_dPot(w), 500 + DFEE - dCut + 100, "deposits still allowed after the win");
    }

    function test_phase_switch_without_dailies() public {
        _post(FEE_CDT, FEE, OWNER_BPS); // IGBase's open world: no dailies
        uint32 entry = _entry(alice, 0);
        ig.enroll(entry);
        _bud(entry, 0);
        uint256 pot0 = _pot();
        assertEq(pot0, FEE - FEE * OWNER_BPS / 10_000);
        _win(entry);
        uint256 c0 = cdt.balanceOf(bob);
        uint256 owed0 = ig.owed(open, carol);
        _bud(entry, 1);
        uint256 share = FEE * OWNER_BPS / 10_000;
        assertEq(c0 - cdt.balanceOf(bob), share, "won, no dailies: owner share only");
        assertEq(ig.owed(open, carol) - owed0, share, "to the poster");
        assertEq(_pot(), pot0, "the non-owner remainder is not charged");
        vm.expectRevert(CommunityLoops.NoDailies.selector);
        loops.fund(open, 10);
    }

    /// Pre-win, an UN-enrolled entry of a dailies world pays the dailies fee
    /// (the IG fee applies only to enrolled entries).
    function test_unenrolled_entry_pays_dailies_fee() public {
        (uint32 w,) = _openWithDailies();
        uint256 r = _publish(dave, 97);
        vm.prank(dave);
        uint32 loose = reg.registerEntryWorld(w, _one(r), "loose");
        vm.prank(bob);
        bytesTok.approve(address(loops), type(uint256).max);
        uint256 c0 = cdt.balanceOf(bob);
        _bud(loose, 0);
        assertEq(cdt.balanceOf(bob), c0, "no IG fee: not enrolled");
        assertEq(_dPot(w), DFEE - DFEE * D_OWNER_BPS / 10_000);
    }
}
