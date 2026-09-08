// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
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

/// Commit-then-reveal seeding for MONEY races. The engine is deterministic
/// given a seed and every brain is public, so the market-integrity property
/// under test is: for any race with stakes at risk, the seed comes from the
/// hash of a block that DID NOT EXIST when the money was committed — no party
/// can simulate the outcome before their money is locked, and the EVM's
/// 256-block blockhash horizon re-arms instead of degrading to a zero seed.
contract SeedCommitTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Wagers wag;

    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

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

        wag = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wag), true);
        game.setTokenMinter(address(wag), true);

        // Starter BYTES are gone (arb-vector ruling); fund via the minter path.
        // Ghost/wager stakes burn BYTES, so replicate the old 60-per-hatch grant.
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    /// Same bounded HEALTHY-pet bootstrap as Fielding.t.sol. Returns the
    /// tokenId — gameplay is token-keyed, so every subsequent call needs it.
    function _healthy(address who) internal returns (uint256 id) {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        id = game.createPet("p");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        token.mint(who, 60);   // replicate the old hatch grant (stakes burn BYTES)
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    /// A MULTI-PET wallet: a HEALTHY champion plus a fresh/weak brain. No
    /// "active pet" concept left to select — both tokens are simply owned and
    /// directly playable by id.
    function _twoPets(address who) internal returns (uint256 champ, uint256 weak) {
        cdt.mint(who, 1000 ether);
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
        weak = game.createPet("weak");
        vm.stopPrank();
        token.mint(who, 120);   // replicate the old hatch grant (two pets; stakes burn BYTES)
    }

    /// STAGE 2 bait-and-switch (ghost), TOKEN-KEYED VERSION. The old attack
    /// swapped the wallet's "active pet" register mid-flight to try to divert
    /// settlement onto a different brain than the one shown when the stake
    /// went in; that whole active-pet register is now DELETED (challengeGhost
    /// takes the pet id explicitly, so there is nothing left to "switch").
    /// The surface that remains to attack: does playing the wallet's OTHER
    /// owned pet in between commit and settle disturb the commit snapshotted
    /// on the champion? It must not — settle always races the exact tokenId
    /// passed to challengeGhost, regardless of what else the wallet does with
    /// its other pets. (Twin of MultiPet.t.sol
    /// test_ghost_commit_snapshots_pet_a_while_b_plays, which pins the same
    /// property with the timing collapsed into one block.)
    function test_ghost_snapshots_brain_against_bait_and_switch() public {
        address w = address(0xBA60);
        (uint256 champ, uint256 weak) = _twoPets(w);

        vm.prank(w);
        game.challengeGhost(champ, 0, 50);               // snapshots champ as playerId
        (,, uint64 tb,,,, uint256 playerId) = game.ghostCommits(w);
        assertEq(playerId, champ, "commit snapshots the explicitly-committed champion brain");

        // seed block mined (winning brain now knowable); the wallet plays its
        // OTHER owned pet in the meantime. Only the committed champion is
        // frozen (brainCommitted is per-pet), so the weak pet trains/races
        // freely — and none of that activity can redirect the pending commit.
        vm.roll(uint256(tb) + 1);
        vm.startPrank(w);
        game.train(weak, 0);
        game.race(weak, 0, 999);
        vm.stopPrank();

        (bool settled,) = game.settleGhost(w);
        assertTrue(settled, "settled on the committed champion brain, weak-pet play notwithstanding");
        // the raced brain was c.playerId (== champ), asserted above; the
        // commit is consumed regardless of the wallet's other-pet activity.
        (,,,,, bool pending,) = game.ghostCommits(w);
        assertFalse(pending, "commit consumed");
    }

    // ------------------------------------------------------------ the Ghost

    /// The core property: at commit time the seed does not exist. The commit tx
    /// burns the stake without racing, blockhash(targetBlock) is still zero (the
    /// block is in the future), and no settlement is possible until the seed
    /// block has been MINED — so a same-block "simulate first, submit only
    /// winners" attack has nothing to simulate against.
    function test_ghost_commit_cannot_be_presimulated() public {
        uint256 id = _healthy(alice);
        uint256 before = token.balanceOf(alice);
        vm.startPrank(alice);
        game.challengeGhost(id, 0, 50);
        (,, uint64 tb,,, bool pending,) = game.ghostCommits(alice);
        assertTrue(pending);
        assertGt(uint256(tb), block.number, "seed block is in the future");
        assertEq(blockhash(uint256(tb)), bytes32(0), "seed is unknowable at commit time");
        assertEq(token.balanceOf(alice), before - 50, "stake burned at commit; no race ran");
        // not in the commit block, and not even AT the target block — the hash
        // of the block being built is unknowable inside it.
        vm.expectRevert(PocketGP.SeedNotReady.selector);
        game.settleGhost(alice);
        vm.roll(uint256(tb));
        vm.expectRevert(PocketGP.SeedNotReady.selector);
        game.settleGhost(alice);
        vm.stopPrank();
    }

    /// Settlement consumes the commit and pays exactly the committed rate on a
    /// first-win-of-day, nothing on a loss.
    function test_ghost_settle_pays_committed_rate_or_nothing() public {
        uint256 id = _healthy(alice);
        vm.prank(alice); game.challengeGhost(id, 0, 50);
        (uint256 stake,, uint64 tb, uint16 mult,,,) = game.ghostCommits(alice);
        vm.roll(uint256(tb) + 1);
        uint256 before = token.balanceOf(alice);
        (bool settled, bool won) = game.settleGhost(alice);   // permissionless: the test contract settles
        assertTrue(settled);
        (,,,,, bool pending,) = game.ghostCommits(alice);
        assertFalse(pending, "commit consumed");
        if (won) assertEq(token.balanceOf(alice), before + stake * mult / 100, "paid at the rate locked at commit");
        else assertEq(token.balanceOf(alice), before, "a loss pays nothing");
        vm.expectRevert(PocketGP.NoGhostCommit.selector);
        game.settleGhost(alice);
    }

    /// The decay multiplier is charged at COMMIT — the burn IS the try. Under
    /// the old single-tx flow a pre-simulating player never submitted losing
    /// tries, so the decay (the thing that stops retry-grinding being a money
    /// printer) never applied to them.
    function test_ghost_decay_charged_at_commit() public {
        uint256 id = _healthy(alice);
        assertEq(game.ghostMultPct(alice), 180);
        vm.prank(alice); game.challengeGhost(id, 0, 5);
        assertEq(game.ghostMultPct(alice), 160, "one step of decay per commit, before any outcome exists");
    }

    /// One commit at a time, and the committed PET's brain is frozen until it
    /// settles (per-pet now, not per-wallet): once blockhash(targetBlock) is
    /// public, a mutable Q-table would let the player perturb-and-resimulate
    /// (train/clearHead) until the known seed wins — the exact exploit the
    /// commit removed, moved one block later.
    function test_ghost_pending_commit_freezes_the_brain() public {
        uint256 id = _healthy(alice);
        vm.startPrank(alice);
        game.challengeGhost(id, 0, 5);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.challengeGhost(id, 0, 5);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.train(id, 0);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.trainBatch(id, 0, 1);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.clearHead(id);
        vm.stopPrank();
        (,, uint64 tb,,,,) = game.ghostCommits(alice);
        vm.roll(uint256(tb) + 1);
        game.settleGhost(alice);              // anyone may clear the freeze
        vm.prank(alice); game.train(id, 0);   // trainable again
    }

    /// Past the EVM's 256-block blockhash horizon the hash reads as zero — a
    /// constant, farmable seed. Settlement must RE-ARM to a fresh future block:
    /// not race on zero, not revert forever, not refund (a free roll for
    /// whoever expects to lose).
    function test_ghost_rearms_past_blockhash_window() public {
        uint256 id = _healthy(alice);
        vm.prank(alice); game.challengeGhost(id, 0, 50);
        (,, uint64 tb0,,,,) = game.ghostCommits(alice);
        vm.roll(uint256(tb0) + 300);
        assertEq(blockhash(uint256(tb0)), bytes32(0), "hash aged out");
        (bool settled,) = game.settleGhost(alice);
        assertFalse(settled, "re-armed, not raced");
        (,, uint64 tb1,,, bool pending,) = game.ghostCommits(alice);
        assertTrue(pending, "commit still live");
        assertEq(uint256(tb1), block.number + game.GHOST_SETTLE_DELAY(), "fresh future seed block");
        vm.roll(uint256(tb1) + 1);
        (settled,) = game.settleGhost(alice);
        assertTrue(settled, "settles normally on the re-armed block");
    }

    // ------------------------------------------------------------ Wagers

    /// Regression guard for the property Wagers already had: accepting fixes a
    /// FUTURE seed block, bets close strictly before it, and at the last
    /// bettable block the seed still does not exist.
    function test_wager_bets_close_before_the_seed_exists() public {
        uint256 a = _healthy(alice); uint256 b = _healthy(bob);
        vm.prank(alice); uint256 mid = wag.openChallengeFor(0, 50, a);
        vm.prank(bob); wag.acceptFor(mid, b);
        (,,,, uint64 sb,,,,) = wag.getMatch(mid);
        assertGt(uint256(sb), block.number, "seed block is in the future at accept time");
        vm.roll(uint256(sb) - 1);                       // last bettable block
        assertEq(blockhash(uint256(sb)), bytes32(0), "seed unknowable while bets are open");
        vm.roll(uint256(sb));
        vm.expectRevert(Wagers.TooLate.selector);
        wag.bet(mid, true, 1);
    }

    /// >256-block expiry on a PvP match: re-arm and stay Locked instead of
    /// voiding, so a side that expects to lose gains nothing by stalling.
    function test_wager_rearms_past_blockhash_window() public {
        uint256 a = _healthy(alice); uint256 b = _healthy(bob);
        vm.prank(alice); uint256 mid = wag.openChallengeFor(0, 50, a);
        vm.prank(bob); wag.acceptFor(mid, b);
        (,,,, uint64 sb0,,,,) = wag.getMatch(mid);
        vm.roll(uint256(sb0) + 300);
        assertEq(blockhash(uint256(sb0)), bytes32(0), "hash aged out");
        wag.settle(mid);
        (,,,, uint64 sb1, Wagers.Status st,,,) = wag.getMatch(mid);
        assertTrue(st == Wagers.Status.Locked, "still live, not voided");
        assertEq(uint256(sb1), block.number + wag.SETTLE_DELAY(), "fresh future seed block");
        vm.roll(uint256(sb1) + 1);
        wag.settle(mid);
        (,,,,, st,,,) = wag.getMatch(mid);
        assertTrue(st == Wagers.Status.Settled, "settles normally after the re-arm");
    }
}
