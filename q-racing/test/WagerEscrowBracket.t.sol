// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// WagerEscrow BRACKET TOURNAMENTS + CRANKER TIPS + REFUND TIMELINE (owner
// rulings 2026-09-28): a tournament is a single-elimination bracket of 1v1
// head-to-head races (byes per Tournament.sol), 3rd-place match between the
// semifinal losers when 3 places are paid, every match settled permissionlessly
// on the round's future blockhash, and whoever settles a match (or refunds a
// stalled tournament) earns the creator-set tip from the pot.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Bytes} from "../src/Bytes.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {OpenFieldGate} from "./OpenFieldGate.sol";
import {TrackData} from "../script/TrackData.sol";
import {QRulesV1Duel} from "../src/QRulesV1Duel.sol";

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
        escrow = new WagerEscrow(engine, token, IWorkshopPublisher(address(new NoPub())), IWorldRegistryView(address(new NoReg())), new OpenFieldGate());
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

    // ============================================ tie-break: best-of-3 duel
    // Owner ruling 2026-09-28: a TIED 1v1 bracket race is decided by a
    // best-of-3 duel of the two frozen clones' duel brains (engine duelOnce,
    // the content's duel game, bo3 on, noLearnMask 3), seeded from the match's
    // committed seed — no longer a seeded coin. EVENT_COUNT on the plotless
    // ROOKIE track: both tally 0 harvests, so EVERY race ties.

    function _tieField(uint8 n, uint8 game, bytes32 salt) internal returns (uint256 tid) {
        WagerEscrow.Content memory c;
        c.trackId = track;
        c.duelGame = game;
        c.winCond = 2;        // EVENT_COUNT
        c.winEventClass = 2;  // EV_HARVEST
        c.harvestReward = 25; // armed, but no plots -> 0 : 0 -> tie
        tid = escrow.createTournament(c, 10, n, 7 days, 0);
        for (uint256 i; i < n; i++) {
            address p = address(uint160(0xBB00 + i));
            token.mint(p, 100);
            vm.prank(p);
            escrow.enterTournament(tid, uint256(keccak256(abi.encodePacked("tie-car", salt, i))), bytes32(i));
        }
        escrow.startTournament(tid);
    }

    /// The expected tie-break winner (0 = side a), replayed on the pure duel
    /// library from the clones' stored duel brains, plus that duel's drawn-
    /// round count (record deltas: draws at bits 64..95 of word 6).
    function _expectTie(uint256 tid, uint8 k, uint8 game) internal view returns (uint8 widx, uint256 draws) {
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        (uint8 round,,,,,) = escrow.getBracket(tid);
        uint256 seed = uint256(keccak256(abi.encodePacked(blockhash(tb), tid, round, k)));
        WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
        (,, uint256 fa) = escrow.getTourEntrant(tid, ms[k].a);
        (,, uint256 fb) = escrow.getTourEntrant(tid, ms[k].b);
        uint256[7] memory ea = _entry(fa);
        uint256[7] memory eb = _entry(fb);
        uint256 init = game == 1 ? 8 : 3;
        uint256 opts = uint256(game) | (uint256(1) << 8) | (uint256(3) << 36) | (uint256(uint32(seed >> 32)) << 40)
            | (init << 72) | (init << 80);
        (uint256 res, uint256[7] memory ea2,) = QRulesV1Duel.duel(ea, eb, opts);
        widx = res & 1 == 1 ? 0 : 1;
        draws = (ea2[6] >> 64) & type(uint32).max;
    }

    function _entry(uint256 id) internal view returns (uint256[7] memory e) {
        (uint256 rps, uint256[3] memory blot) = engine.brainStore().duelBrain(id);
        e[0] = id;
        e[2] = rps;
        e[3] = blot[0];
        e[4] = blot[1];
        e[5] = blot[2];
    }

    function _winnerOf(uint256 tid, uint8 k) internal view returns (uint8) {
        return escrow.getMatches(tid)[k].winner;
    }

    /// A tie is decided by the bo3 duel, deterministically: over 12 tied
    /// finals (both duel games), the escrow's winner is exactly the duel's
    /// replayed winner, never re-derived from the old coin (at least one final
    /// differs from `(seed >> 32) & 1`), and the frozen clones' duel brains are
    /// not written (noLearn): still blank afterwards.
    function test_tie_decided_by_bo3_duel() public {
        uint256 coinDiffers;
        for (uint256 i; i < 12; i++) {
            uint8 game = uint8(i % 2);
            uint256 tid = _tieField(2, game, bytes32(i));
            (,,,,, uint64 tb,,) = escrow.getTournament(tid);
            vm.roll(uint256(tb) + 1);
            (uint8 exp,) = _expectTie(tid, 0, game);
            WagerEscrow.Match memory m = escrow.getMatches(tid)[0];
            uint256 seed = uint256(keccak256(abi.encodePacked(blockhash(tb), tid, uint8(1), uint8(0))));
            if (uint8((seed >> 32) & 1) != exp) coinDiffers++;
            escrow.settleMatch(tid, 0);
            (,,,,, uint8[3] memory places) = escrow.getBracket(tid);
            assertEq(places[0], exp == 0 ? m.a : m.b, "tie winner = the bo3 duel's winner");
            (,, uint256 fa) = escrow.getTourEntrant(tid, m.a);
            (uint256 rps, uint256[3] memory blot) = engine.brainStore().duelBrain(fa);
            assertEq(rps | blot[0] | blot[1] | blot[2], 0, "frozen clone's duel brain not written");
        }
        assertGt(coinDiffers, 0, "the tie-break is not the old seeded coin");
    }

    /// Owner ruling 2026-09-28 ("buds and clones copy duel brains too"): the
    /// frozen clone carries its source's TRAINED duel brain byte-exact, so the
    /// bo3 tie-break reflects duel skill. S is trained in Lane Blotto (300 duels
    /// vs a uniformly random opponent: Blotto's menu has dominated "trap"
    /// splits, so a trained brain has a real edge over random/blank play); W
    /// is untrained (blank). Over 16 all-tie Blotto finals (entry order
    /// alternating) S's clone must win the tie-break at least 13 times, while
    /// the same finals between two BLANK brains are not one-sided (negative
    /// control); every clone's duel brain equals its source's.
    function test_tie_break_reflects_trained_duel_skill() public {
        uint256 sCar = uint256(keccak256("duel-skilled"));
        uint256 wCar = uint256(keccak256("duel-blank"));
        for (uint32 i; i < 300; i++) {
            engine.duelOnce(sCar, uint256(keccak256("dummy")), 1000 + i * 7, 1, true, 2, 0, 0, 0, 0); // B uniform random
        }
        (, uint256[3] memory sBlot) = engine.brainStore().duelBrain(sCar);
        assertTrue(sBlot[0] | sBlot[1] | sBlot[2] != 0, "S trained");
        uint256 sWins;
        uint256 blankAWins;
        uint256 n = 16;
        for (uint256 i; i < n; i++) {
            uint256 tid = escrow.createTournament(_tieContent(1), 10, 2, 7 days, 0);
            _enter(tid, address(uint160(0xCC00 + 2 * i)), i % 2 == 0 ? sCar : wCar);
            _enter(tid, address(uint160(0xCC01 + 2 * i)), i % 2 == 0 ? wCar : sCar);
            escrow.startTournament(tid);
            (,,,,, uint64 tb,,) = escrow.getTournament(tid);
            vm.roll(uint256(tb) + 1);
            WagerEscrow.Match memory m = escrow.getMatches(tid)[0];
            for (uint8 side; side < 2; side++) {
                (, uint256 car, uint256 frozen) = escrow.getTourEntrant(tid, side == 0 ? m.a : m.b);
                (uint256 r1, uint256[3] memory b1) = engine.brainStore().duelBrain(car);
                (uint256 r2, uint256[3] memory b2) = engine.brainStore().duelBrain(frozen);
                assertEq(r2, r1, "clone RPS brain == source");
                assertEq(keccak256(abi.encode(b2)), keccak256(abi.encode(b1)), "clone Blotto brain == source");
            }
            escrow.settleMatch(tid, 0);
            (,,,,, uint8[3] memory places) = escrow.getBracket(tid);
            (, uint256 wonCar,) = escrow.getTourEntrant(tid, places[0]);
            if (wonCar == sCar) sWins++;
            // negative control: the same kind of final between two BLANK brains
            uint256 t2 = _tieField(2, 1, bytes32(0x5000 + i));
            (,,,,, uint64 tb2,,) = escrow.getTournament(t2);
            vm.roll(uint256(tb2) + 1);
            WagerEscrow.Match memory m2 = escrow.getMatches(t2)[0];
            escrow.settleMatch(t2, 0);
            (,,,,, uint8[3] memory p2) = escrow.getBracket(t2);
            if (p2[0] == m2.a) blankAWins++;
        }
        console2.log("trained-vs-blank tie-breaks won by the trained clone", sWins, "of", n);
        console2.log("blank-vs-blank tie-breaks won by side a", blankAWins, "of", n);
        assertGe(sWins, 13, "trained duel skill decides the tie-break");
        assertGt(blankAWins, 2, "blank-vs-blank tie-break is not one-sided (a)");
        assertLt(blankAWins, 14, "blank-vs-blank tie-break is not one-sided (b)");
    }

    function _tieContent(uint8 game) internal view returns (WagerEscrow.Content memory c) {
        c.trackId = track;
        c.duelGame = game;
        c.winCond = 2;
        c.winEventClass = 2;
        c.harvestReward = 25;
    }

    function _enter(uint256 tid, address p, uint256 car) internal {
        token.mint(p, 100);
        vm.prank(p);
        escrow.enterTournament(tid, car, bytes32(uint256(uint160(p))));
    }

    /// Drawn duel rounds re-throw (bo3 rules): an RPS tie-break whose duel
    /// contains drawn rounds still produces a decisive winner — the replayed
    /// duel's.
    function test_tie_duel_draw_rethrows() public {
        bool sawDraw;
        for (uint256 i; i < 16 && !sawDraw; i++) {
            uint256 tid = _tieField(2, 0, bytes32(0x100 + i));
            (,,,,, uint64 tb,,) = escrow.getTournament(tid);
            vm.roll(uint256(tb) + 1);
            (uint8 exp, uint256 draws) = _expectTie(tid, 0, 0);
            WagerEscrow.Match memory m = escrow.getMatches(tid)[0];
            escrow.settleMatch(tid, 0);
            (,,,,, uint8[3] memory places) = escrow.getBracket(tid);
            assertEq(places[0], exp == 0 ? m.a : m.b);
            if (draws > 0) sawDraw = true;
        }
        assertTrue(sawDraw, "no drawn duel round seen (re-throw path unexercised)");
    }

    /// Who settles, and in what order, cannot change a tie-break: a 4-entrant
    /// all-tie round settled k=0,1 by CRANKER vs k=1,0 by two other addresses.
    function test_tie_outcome_independent_of_settler() public {
        uint256 tid = _tieField(4, 1, bytes32("order"));
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        uint256 snap = vm.snapshotState();
        vm.prank(CRANKER);
        escrow.settleMatch(tid, 0);
        vm.prank(CRANKER);
        escrow.settleMatch(tid, 1);
        uint8 w0 = _lastRoundWinner(tid, 0);
        uint8 w1 = _lastRoundWinner(tid, 1);
        vm.revertToState(snap);
        vm.prank(address(0xA11CE));
        escrow.settleMatch(tid, 1);
        vm.prank(address(0xB0B));
        escrow.settleMatch(tid, 0);
        assertEq(_lastRoundWinner(tid, 0), w0, "match 0 winner independent of settler/order");
        assertEq(_lastRoundWinner(tid, 1), w1, "match 1 winner independent of settler/order");
    }

    /// After a full round the bracket advances; the next round's match
    /// entrants ARE the previous winners, in order.
    function _lastRoundWinner(uint256 tid, uint8 k) internal view returns (uint8) {
        WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
        // round 2 (the final) pairs round-1 winners in match order
        return k == 0 ? ms[0].a : ms[0].b;
    }
}
