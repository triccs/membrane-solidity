// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract WagersTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt; Wagers wag;
    /// gameplay is token-keyed now: each single-pet test address owns one pet
    mapping(address => uint256) internal petOf;
    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCAC0);   // spectator
    address dave  = address(0xDA7E);   // spectator
    uint256 aliceId;
    uint256 bobId;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        PetLens lens = new PetLens(game, petNFT);
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id; t.par = 0; t.entry = 0; t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24; t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        // Wagers escrows BYTES and runs races, so it needs both rights
        wag = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wag), true);
        game.setTokenMinter(address(wag), true);
        // Starter BYTES are gone (arb-vector ruling): fund test wallets
        // through the minter path instead of the deleted hatch grant.
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
        aliceId = _pet(alice);
        bobId = _pet(bob);
        _bytes(carol); _bytes(dave);
    }

    /// A HEALTHY pet (finish badge == 3) — every self-fielded challenger must
    /// clear the wager gate now. Rookie skill is bimodal, so a brain either
    /// converges (finishes ~100% -> HEALTHY fast) or is a dud; on a dud we wipe
    /// the brain (clearHead reseeds) and retry. Bounded. Gameplay is
    /// token-keyed now, so this returns the minted tokenId every call site needs.
    function _pet(address who) internal returns (uint256 id) {
        cdt.mint(who, 1000 ether);
        token.mint(who, 1000);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        id = game.createPet("p");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);      // ~100 training races
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    /// A spectator only needs BYTES to bet — funded straight through the
    /// minter path (no pet required, unlike the old hatch-grant flow).
    function _bytes(address who) internal {
        token.mint(who, 1000);
    }

    /// A MULTI-PET wallet: a HEALTHY champion plus a second, never-raced brain.
    /// Returns both tokenIds.
    function _twoPets(address who) internal returns (uint256 champ, uint256 weak) {
        cdt.mint(who, 1000 ether);
        token.mint(who, 1000);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        champ = game.createPet("champ");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(champ, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(champ) != 3; i++) game.race(champ, 0, uint32(0xC0DE + att * 131 + i));
            if (game.healthOfToken(champ) == 3) break;
            game.clearHead(champ);
        }
        require(game.healthOfToken(champ) == 3, "setup: champion never reached HEALTHY");
        weak = game.createPet("weak");   // fresh, UNRATED, never touched again
        vm.stopPrank();
    }

    /// THE HOLE (stage 2) that used to exist here: a multi-pet wallet could
    /// open/accept a duel showing its healthy champion — letting spectators bet
    /// on that matchup — then setActivePet to a weaker/different brain before
    /// settle, because settle resolved activePetOf at SETTLE time. That whole
    /// mechanism (activePet + the address-taking openChallenge/accept wrappers)
    /// is DELETED: openChallengeFor/acceptFor now take an explicit carToken,
    /// snapshotted into the match at commit, with no wallet-level "active pet"
    /// left to swap. This pins that the snapshot is truly immutable: a second
    /// pet the wallet holds never enters the match, and settle races only the
    /// token that was actually committed.
    function test_carToken_is_snapshotted_immutable_in_match() public {
        address w = address(0xBA17);
        (uint256 champ, uint256 weak) = _twoPets(w);

        vm.prank(w);
        uint256 id = wag.openChallengeFor(0, 20, champ);   // carToken snapshotted at OPEN

        // no switching tx exists anymore — the second pet just sits there,
        // untouched, with nothing that could route it into this match
        vm.prank(alice);
        wag.acceptFor(id, aliceId);   // alice self-fields her healthy pet
        (,,,, uint64 sb,,,,) = wag.getMatch(id);
        vm.roll(uint256(sb) + 1);
        wag.settle(id);

        // the SNAPSHOT held: side A raced the committed champion, never the
        // untouched second pet
        (,,,,,,,, uint256 carA, uint256 carB) = wag.matches(id);
        assertEq(carA, champ, "side A raced the committed champion token");
        assertTrue(carA != weak && carB != weak, "the untouched second pet never raced");
        (,,,,, Wagers.Status status,,,) = wag.getMatch(id);
        assertEq(uint8(status), uint8(Wagers.Status.Settled), "match settled on the committed brain");
    }

    /// The whole point: the outcome must not exist while bets are open.
    function test_race_seed_is_unknowable_while_bets_are_open() public {
        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, 10, aliceId);
        vm.prank(bob);
        wag.acceptFor(id, bobId);
        (,,,, uint64 settleBlock, Wagers.Status status,,,) = wag.getMatch(id);
        assertEq(uint8(status), uint8(Wagers.Status.Locked));
        assertGt(settleBlock, block.number, "seed block must be in the future");

        // settling early is impossible — the seed does not exist yet
        vm.expectRevert(Wagers.TooEarly.selector);
        wag.settle(id);

        // and betting after the seed block is impossible
        vm.roll(settleBlock);
        vm.prank(carol);
        vm.expectRevert(Wagers.TooLate.selector);
        wag.bet(id, true, 5);
    }

    function test_pvp_winner_takes_pot_minus_rake() public {
        // Whole-unit BYTES: pick a stake large enough that the 3% rake is a
        // non-zero integer (pot 100 -> rake 3), so this still exercises the
        // rake path rather than flooring to 0.
        uint256 stake = 50;
        uint256 aBefore = token.balanceOf(alice);
        uint256 bBefore = token.balanceOf(bob);

        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, stake, aliceId);
        vm.prank(bob);
        wag.acceptFor(id, bobId);
        (,,,, uint64 sb,,,,) = wag.getMatch(id);
        vm.roll(uint256(sb) + 1);
        wag.settle(id);                       // permissionless

        (,,,,, Wagers.Status status, uint8 winnerIdx,,) = wag.getMatch(id);
        assertEq(uint8(status), uint8(Wagers.Status.Settled));
        uint256 pot = stake * 2;
        uint256 expected = pot - pot * wag.RAKE_BPS() / 10_000;
        address winner = winnerIdx == 0 ? alice : bob;
        address loser  = winnerIdx == 0 ? bob : alice;
        uint256 wBefore = winner == alice ? aBefore : bBefore;
        uint256 lBefore = loser == alice ? aBefore : bBefore;
        assertEq(token.balanceOf(winner), wBefore - stake + expected, "winner nets the pot minus rake");
        assertEq(token.balanceOf(loser), lBefore - stake, "loser is down their stake");
    }

    /// Parimutuel must never pay out more than was staked.
    function test_spectator_payouts_never_exceed_the_pool() public {
        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, 10, aliceId);
        vm.prank(bob);
        wag.acceptFor(id, bobId);

        vm.prank(carol); wag.bet(id, true, 30);
        vm.prank(dave);  wag.bet(id, false, 10);
        (,,,, uint64 sb,,,, ) = wag.getMatch(id);
        uint256 pool = 40;

        vm.roll(uint256(sb) + 1);
        wag.settle(id);

        uint256 paid;
        vm.prank(carol);
        try wag.claim(id) returns (uint256 p) { paid += p; } catch { }
        vm.prank(dave);
        try wag.claim(id) returns (uint256 p) { paid += p; } catch { }

        assertLe(paid, pool, "cannot pay out more than the pool held");
        assertGt(paid, 0, "the winning side must be paid something");
        emit log_named_uint("pool", pool);
        emit log_named_uint("paid out", paid);
    }

    function test_double_claim_blocked_and_losers_get_nothing() public {
        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, 10, aliceId);
        vm.prank(bob); wag.acceptFor(id, bobId);
        vm.prank(carol); wag.bet(id, true, 20);
        vm.prank(dave);  wag.bet(id, false, 20);
        (,,,, uint64 sb,,,,) = wag.getMatch(id);
        vm.roll(uint256(sb) + 1);
        wag.settle(id);
        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(id);

        address backedWinner = winnerIdx == 0 ? carol : dave;
        address backedLoser  = winnerIdx == 0 ? dave : carol;

        vm.prank(backedWinner);
        uint256 p = wag.claim(id);
        assertGt(p, 0);
        vm.prank(backedWinner);
        vm.expectRevert(bytes("claimed"));
        wag.claim(id);

        vm.prank(backedLoser);
        vm.expectRevert(bytes("nothing"));
        wag.claim(id);
    }

    /// A stale seed block no longer voids — it RE-ARMS to a fresh future
    /// block. Voiding gave whichever side expected to lose (once the old hash
    /// went public) a reason to hope nobody settles; re-arming keeps the match
    /// alive with an equally unknowable seed.
    function test_stale_seed_rearms_then_settles() public {
        uint256 stake = 10;
        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, stake, aliceId);
        vm.prank(bob); wag.acceptFor(id, bobId);
        vm.prank(carol); wag.bet(id, true, 5);
        (,,,, uint64 sb,,,,) = wag.getMatch(id);

        vm.roll(uint256(sb) + 300);            // blockhash window has passed
        wag.settle(id);                        // -> re-arm, not void
        (,,,, uint64 sb2, Wagers.Status status,,,) = wag.getMatch(id);
        assertEq(uint8(status), uint8(Wagers.Status.Locked), "stays live");
        assertGt(sb2, sb + 300, "settleBlock re-armed to a fresh future block");

        vm.roll(uint256(sb2) + 1);
        wag.settle(id);                        // fresh seed -> settles normally
        (,,,,, Wagers.Status s2,,,) = wag.getMatch(id);
        assertEq(uint8(s2), uint8(Wagers.Status.Settled));
        // it settled for real: the pot paid out (winner side) and carol's bet
        // resolves as a normal parimutuel claim — win pays, loss reverts
        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(id);
        vm.prank(carol);
        if (winnerIdx == 0) assertGt(wag.claim(id), 0, "backed the winner");
        else { vm.expectRevert(bytes("nothing")); wag.claim(id); }
    }

    function test_cancel_returns_stake() public {
        uint256 before = token.balanceOf(alice);
        vm.prank(alice);
        uint256 id = wag.openChallengeFor(0, 7, aliceId);
        assertEq(token.balanceOf(alice), before - 7);
        vm.prank(alice);
        wag.cancel(id);
        assertEq(token.balanceOf(alice), before);
    }
}
