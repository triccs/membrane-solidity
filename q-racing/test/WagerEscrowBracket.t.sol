// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// WagerEscrow BRACKET TOURNAMENTS + CRANKER TIPS + REFUND TIMELINE (owner
// rulings 2026-09-28): a tournament is a single-elimination bracket of 1v1
// head-to-head races (byes per Tournament.sol), 3rd-place match between the
// semifinal losers when 3 places are paid, every match settled permissionlessly
// on the round's future blockhash, and whoever settles a match (or refunds a
// stalled tournament) earns the creator-set tip from the pot.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Bytes} from "../src/Bytes.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {TrackData} from "../script/TrackData.sol";

contract NoPub {
    function publisherOf(uint256) external pure returns (address, uint64, bool) { return (address(0), 0, false); }
}

contract NoReg {
    function worldSpec(uint32) external pure returns (address) { return address(0); }
}

contract WagerEscrowBracketTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    Bytes token;
    WagerEscrow escrow;
    uint256 track;
    address constant CRANKER = address(0xC4A2);

    function setUp() public {
        vm.roll(1000);
        vm.warp(1_800_000_000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        token = new Bytes(address(this));
        escrow = new WagerEscrow(engine, token, IWorkshopPublisher(address(new NoPub())), IWorldRegistryView(address(new NoReg())));
        engine.setCaller(address(escrow), true);
        engine.setCaller(address(this), true);
        token.setMinter(address(escrow), true);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        track = tm.addTrack(w, h, tiles);
    }

    function _train(uint256 id, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = uint32(id) + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function _content() internal view returns (WagerEscrow.Content memory c) {
        c.trackId = track;
        c.duelGame = 1;
    }

    /// n entrants; entrant `strong` gets a trained brain (decisive winner).
    function _field(uint8 n, uint256 stake, uint16 tipBps, uint256 strong) internal returns (uint256 tid, address[] memory es) {
        tid = escrow.createTournament(_content(), stake, n, 7 days, tipBps);
        es = new address[](n);
        for (uint256 i; i < n; i++) {
            es[i] = address(uint160(0xAB00 + i));
            token.mint(es[i], stake * 10);
            uint256 car = uint256(keccak256(abi.encodePacked("bracket-car", n, i)));
            if (i == strong) _train(car, 120);
            vm.prank(es[i]);
            escrow.enterTournament(tid, car, bytes32(i));
        }
        escrow.startTournament(tid);
    }

    function _status(uint256 tid) internal view returns (WagerEscrow.Status st) {
        (,,,, st,,,) = escrow.getTournament(tid);
    }

    /// Settle one full round as CRANKER; returns its match count.
    function _round(uint256 tid) internal returns (uint256 n) {
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
        for (uint8 k; k < ms.length; k++) {
            vm.prank(CRANKER);
            escrow.settleMatch(tid, k);
            n++;
        }
    }

    /// n = 5: round 1 = 2 matches + a bye, round 2 = 1 match + a bye (the
    /// round-1 bye leads), then the final; 4 matches, top 2 paid.
    function test_byes_and_rounds_n5() public {
        (uint256 tid,) = _field(5, 10, 0, 99);
        (uint8 round,, uint8 bye,,,) = escrow.getBracket(tid);
        assertEq(round, 1);
        assertEq(bye, 5, "entrant 4 (idx+1) has the round-1 bye");
        assertEq(_round(tid), 2);
        (round,, bye,,,) = escrow.getBracket(tid);
        assertEq(round, 2);
        WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
        assertEq(ms.length, 1);
        assertEq(ms[0].a, 4, "the bye leads the next round");
        assertTrue(bye != 0, "3 in play: another bye");
        assertEq(_round(tid), 1);
        ms = escrow.getMatches(tid);
        assertEq(ms.length, 1, "the final");
        assertFalse(ms[0].third, "no 3rd-place match below 7 entrants");
        assertEq(_round(tid), 1);
        assertEq(uint8(_status(tid)), uint8(WagerEscrow.Status.Settled));
    }

    /// n = 7: the semifinal losers play a 3rd-place match beside the final;
    /// the three places are distinct and paid 3/2/1.
    function test_third_place_match_n7() public {
        (uint256 tid, address[] memory es) = _field(7, 10, 0, 0);
        uint256 rounds;
        while (_status(tid) == WagerEscrow.Status.Locked) {
            WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
            if (ms.length == 2 && ms[1].third) {
                assertTrue(ms[0].a != ms[1].a && ms[0].a != ms[1].b, "finalists are not in the 3rd-place match");
            }
            _round(tid);
            rounds++;
        }
        assertEq(rounds, 3, "7 -> 4 -> final + 3rd place");
        (,,,,, uint8[3] memory places) = escrow.getBracket(tid);
        assertTrue(places[0] != places[1] && places[1] != places[2] && places[0] != places[2]);
        assertEq(token.balanceOf(es[places[0]]) - 90, 35, "pot 70: 35/23/11");
        assertEq(token.balanceOf(es[places[1]]) - 90, 23);
        assertEq(token.balanceOf(es[places[2]]) - 90, 11);
    }

    /// CRANKER TIP: paid once per settled match to whoever settles it; the
    /// bracket total is bounded by the 2% cap; the ladder pays pot - tips.
    function test_tip_paid_once_per_match_and_bounded() public {
        uint256 stake = 10_000;
        (uint256 tid, address[] memory es) = _field(8, stake, 25, 0);
        uint256 pot = stake * 8;
        uint256 perMatch = pot * 25 / 10_000; // 200
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        vm.prank(CRANKER);
        escrow.settleMatch(tid, 0);
        assertEq(token.balanceOf(CRANKER), perMatch, "tip to the settler");
        vm.prank(address(0xDEAD));
        vm.expectRevert(WagerEscrow.MatchDone.selector);
        escrow.settleMatch(tid, 0); // no second tip for the same match
        uint256 matches = 1;
        WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
        for (uint8 k = 1; k < ms.length; k++) {
            vm.prank(CRANKER);
            escrow.settleMatch(tid, k);
            matches++;
        }
        while (_status(tid) == WagerEscrow.Status.Locked) matches += _round(tid);
        assertEq(matches, 8);
        (,,, uint16 tipBps, uint256 tipsPaid,) = escrow.getBracket(tid);
        assertEq(tipBps, 25);
        assertEq(tipsPaid, 8 * perMatch);
        assertEq(token.balanceOf(CRANKER), 8 * perMatch);
        assertLe(tipsPaid * 10_000 / pot, escrow.MAX_TIP_TOTAL_BPS(), "whole-bracket tips <= 2% of the pot");
        uint256 paid;
        for (uint256 i; i < 8; i++) paid += token.balanceOf(es[i]) - stake * 9;
        uint256 dist = pot - tipsPaid;
        assertEq(paid, dist * 3 / 6 + dist * 2 / 6 + dist / 6, "ladder pays pot - rake - tips");
    }

    function test_tip_cap_guard() public {
        WagerEscrow.Content memory c = _content();
        vm.expectRevert(WagerEscrow.BadTip.selector);
        escrow.createTournament(c, 10, 8, 7 days, 26); // 8 matches x 26 > 200
        escrow.createTournament(c, 10, 8, 7 days, 25);
        escrow.createTournament(c, 10, 4, 7 days, 66); // 3 matches x 66 = 198
        vm.expectRevert(WagerEscrow.BadTip.selector);
        escrow.createTournament(c, 10, 4, 7 days, 67);
        assertEq(escrow.maxMatches(8), 8);
        assertEq(escrow.maxMatches(6), 5);
        assertEq(escrow.maxMatches(2), 1);
    }

    /// A stalled bracket refunds after the creator-set window: the refunder
    /// earns one tip, every entrant gets an equal share of what is left.
    function test_refund_stalled_bracket_pays_refunder_tip() public {
        uint256 stake = 10_000;
        (uint256 tid, address[] memory es) = _field(4, stake, 50, 0);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        vm.prank(CRANKER);
        escrow.settleMatch(tid, 0); // one match, then everyone walks away
        vm.expectRevert(WagerEscrow.NotRefundable.selector);
        escrow.refundTournament(tid);
        vm.warp(1_800_000_000 + 7 days);
        address refunder = address(0x2EF);
        vm.prank(refunder);
        escrow.refundTournament(tid);
        uint256 pot = stake * 4;
        uint256 tip = pot * 50 / 10_000;
        assertEq(token.balanceOf(refunder), tip, "the refunder earns one tip");
        uint256 each = (pot - 2 * tip) / 4;
        for (uint256 i; i < 4; i++) assertEq(token.balanceOf(es[i]), stake * 9 + each, "equal share of the rest");
        assertEq(uint8(_status(tid)), uint8(WagerEscrow.Status.Void));
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.refundTournament(tid);
    }

    /// Seed discipline: nothing settles before the round's seed block; a round
    /// whose seed block aged out re-arms instead of racing on a constant seed.
    function test_seed_block_and_rearm() public {
        (uint256 tid,) = _field(2, 10, 0, 0);
        vm.expectRevert(WagerEscrow.SeedNotReady.selector);
        escrow.settleMatch(tid, 0);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 300);
        escrow.settleMatch(tid, 0); // stale: re-arms
        assertEq(uint8(_status(tid)), uint8(WagerEscrow.Status.Locked));
        (,,,,, uint64 tb2,,) = escrow.getTournament(tid);
        assertGt(tb2, tb);
        vm.roll(uint256(tb2) + 1);
        escrow.settleMatch(tid, 0);
        assertEq(uint8(_status(tid)), uint8(WagerEscrow.Status.Settled));
    }
}
