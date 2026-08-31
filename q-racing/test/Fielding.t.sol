// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {Tournament, IWagers, ITierSource} from "../src/Tournament.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Car FIELDING: racing someone else's brain for a revenue split.
contract FieldingTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Wagers wag; Tournament cup; PetNFT petNFT; PetLens lens;
    /// gameplay is token-keyed now: each single-pet test address owns one pet
    mapping(address => uint256) internal petOf;

    // in a fielded duel: scout fields `owner`'s trained car; `bob` self-fields
    address owner = address(0x0FFE);
    address scout = address(0x5C07);
    address bob   = address(0xB0B);

    bytes32 constant TRANSFER_SIG = keccak256("Transfer(address,address,uint256)");

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        lens = new PetLens(game, petNFT);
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

        cup = new Tournament(token, IWagers(address(wag)), ITierSource(address(game)), IPetLens(address(lens)));
        wag.setScheduler(address(cup), true);
        game.setTokenMinter(address(cup), true);

        // starter grant is gone — tests fund BYTES through the minter path
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ------------------------------------------------------------ helpers
    /// A HEALTHY car (finish badge == 3), the prerequisite the wager/tournament
    /// gate now enforces on every RACED car. Rookie skill is bimodal, so a
    /// brain either converges (finishes ~100% -> HEALTHY within a few races) or
    /// is a dud that never finishes; on a dud we wipe the brain (clearHead
    /// reseeds it) and retry. Bounded. Hatch grants nothing now — funded here.
    function _healthy(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        uint256 id = game.createPet("p");
        petOf[who] = id;
        vm.stopPrank();
        token.mint(who, 60);   // replaces the deleted hatch grant
        vm.startPrank(who);
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);      // ~100 training races
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);                                      // dud -> reseed, retry
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }
    /// A hatched-but-untrained pet — a FIELDER that only posts BYTES and never
    /// races its own car, so it needs no health badge.
    function _raw(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        petOf[who] = game.createPet("p");
        vm.stopPrank();
        token.mint(who, 60);   // replaces the deleted hatch grant
    }

    function _settle(uint256 mid) internal {
        (,,,, uint64 sb,,,,) = wag.getMatch(mid);
        vm.roll(uint256(sb) + 1);
        wag.settle(mid);
    }

    /// A MULTI-PET wallet: a HEALTHY champion plus a fresh/weak brain. With
    /// token-keyed gameplay there is no active pet — both are simply owned.
    function _twoPets(address who) internal returns (uint256 champ, uint256 weak) {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        champ = game.createPet("champ");
        vm.stopPrank();
        token.mint(who, 60);   // replaces the deleted hatch grant
        vm.startPrank(who);
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(champ, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(champ) != 3; i++) game.race(champ, 0, uint32(0xC0DE + att * 131 + i));
            if (game.healthOfToken(champ) == 3) break;
            game.clearHead(champ);
        }
        require(game.healthOfToken(champ) == 3, "setup: champion never reached HEALTHY");
        weak = game.createPet("weak");
        vm.stopPrank();
    }

    // ------------------------------------------------------------ tests

    /// Scout fields owner's car in a duel. On a win, the winning side's prize is
    /// split 70% fielder / 30% owner, exact integers; the losing side pays only
    /// its stake, nothing extra.
    function test_fielded_duel_splits_prize_70_30() public {
        _healthy(owner);          // the scouted car (must be race-ready)
        _raw(scout);              // fielder: only needs BYTES
        _healthy(bob);            // self-fielding opponent — also must be race-ready now

        uint256 stake = 50;
        uint256 scoutBefore = token.balanceOf(scout);
        uint256 ownerBefore = token.balanceOf(owner);
        uint256 bobBefore   = token.balanceOf(bob);

        vm.prank(scout);
        uint256 mid = wag.openChallengeFor(0, stake, petOf[owner]);   // field owner's car
        vm.prank(bob);
        wag.acceptFor(mid, petOf[bob]);                        // bob self-fields
        _settle(mid);

        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(mid);
        uint256 pot = stake * 2;                 // 100
        uint256 rake = pot * wag.RAKE_BPS() / 10_000;   // 3
        uint256 prize = pot - rake;              // 97
        uint256 ownerCut = prize * wag.OWNER_SHARE_BPS() / 10_000;   // 29
        uint256 fielderCut = prize - ownerCut;   // 68

        if (winnerIdx == 0) {
            // fielded side (scout/owner) won → 70/30 split
            assertEq(token.balanceOf(scout), scoutBefore - stake + fielderCut, "fielder gets 70%");
            assertEq(token.balanceOf(owner), ownerBefore + ownerCut, "car owner gets 30%");
            assertEq(token.balanceOf(bob), bobBefore - stake, "loser pays only its stake");
        } else {
            // bob (self-field) won → full prize in one payment
            assertEq(token.balanceOf(bob), bobBefore - stake + prize, "self-fielder gets the full prize");
            assertEq(token.balanceOf(scout), scoutBefore - stake, "losing fielder pays only its stake");
            assertEq(token.balanceOf(owner), ownerBefore, "losing car owner is untouched");
        }
    }

    /// Fielding an opted-out car reverts on both entry paths.
    function test_fielding_requires_scoutable() public {
        _healthy(owner);
        _raw(scout);
        _healthy(bob);

        vm.prank(owner);
        game.setScoutable(petOf[owner], false);   // owner opts its pet out
        assertEq(lens.scoutableToken(petOf[owner]), false);

        vm.prank(scout);
        vm.expectRevert(bytes("not scoutable"));
        wag.openChallengeFor(0, 10, petOf[owner]);

        // and on accept: bob opens a normal challenge, scout tries to field owner
        vm.prank(bob);
        uint256 mid = wag.openChallengeFor(0, 10, petOf[bob]);
        vm.prank(scout);
        vm.expectRevert(bytes("not scoutable"));
        wag.acceptFor(mid, petOf[owner]);

        // re-opting-in restores the ability
        vm.prank(owner);
        game.setScoutable(petOf[owner], true);
        assertEq(lens.scoutableToken(petOf[owner]), true);
        vm.prank(scout);
        wag.acceptFor(mid, petOf[owner]);  // now allowed
    }

    /// Self-fielding pays the winner the full prize in a SINGLE mint (no split).
    function test_self_field_pays_full_amount_in_one_mint() public {
        _healthy(owner);   // owner self-fields a race-ready car
        _healthy(bob);     // opponent must be race-ready too

        uint256 stake = 50;
        uint256 ownerBefore = token.balanceOf(owner);

        vm.prank(owner);
        uint256 mid = wag.openChallengeFor(0, stake, petOf[owner]);   // self-field own token
        vm.prank(bob);
        wag.acceptFor(mid, petOf[bob]);

        (,,,, uint64 sb,,,,) = wag.getMatch(mid);
        vm.roll(uint256(sb) + 1);
        vm.recordLogs();
        wag.settle(mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(mid);
        uint256 prize = stake * 2 - (stake * 2 * wag.RAKE_BPS() / 10_000);

        if (winnerIdx == 0) {
            // owner won by self-fielding: exactly ONE mint to owner, full prize
            uint256 mintsToOwner;
            uint256 mintedTotal;
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].topics.length == 3 && logs[i].topics[0] == TRANSFER_SIG
                    && address(uint160(uint256(logs[i].topics[1]))) == address(0)
                    && address(uint160(uint256(logs[i].topics[2]))) == owner) {
                    mintsToOwner++;
                    mintedTotal += abi.decode(logs[i].data, (uint256));
                }
            }
            assertEq(mintsToOwner, 1, "self-field is a single mint, never two");
            assertEq(mintedTotal, prize, "and it is the full prize");
            assertEq(token.balanceOf(owner), ownerBefore - stake + prize, "owner nets the full prize");
        }
    }

    /// A fielded loss must NEVER touch the owner's PocketGP campaign stats —
    /// Wagers never calls the campaign race path, so trophies/streak/wins hold.
    function test_fielded_race_leaves_owner_campaign_stats_untouched() public {
        _healthy(owner);
        _raw(scout);
        _healthy(bob);

        // build up some campaign history for owner (this is the ONLY path that
        // writes trophies/streak/wins)
        vm.startPrank(owner);
        for (uint256 i; i < 5; i++) game.race(petOf[owner], 0, uint32(i + 1));
        vm.stopPrank();

        (uint16 streakBefore, uint32 winsBefore) = _stats(owner);
        (uint16[8] memory troBefore,) = game.getProgress(petOf[owner]);

        // scout fields owner's car in a duel; whatever the outcome, campaign
        // stats must be frozen
        vm.prank(scout);
        uint256 mid = wag.openChallengeFor(0, 10, petOf[owner]);
        vm.prank(bob);
        wag.acceptFor(mid, petOf[bob]);
        _settle(mid);

        (,,,,, Wagers.Status status,,,) = wag.getMatch(mid);
        assertEq(uint8(status), uint8(Wagers.Status.Settled), "duel actually ran");

        (uint16 streakAfter, uint32 winsAfter) = _stats(owner);
        (uint16[8] memory troAfter,) = game.getProgress(petOf[owner]);
        assertEq(streakAfter, streakBefore, "streak unchanged by fielding");
        assertEq(winsAfter, winsBefore, "wins unchanged by fielding");
        for (uint256 i; i < 8; i++) assertEq(troAfter[i], troBefore[i], "trophies unchanged by fielding");
    }

    /// A mixed self/fielded 4-entrant tournament: the champion's prize splits
    /// correctly whether the winning entry was self- or scout-fielded.
    function test_tournament_fielded_entries_split_champion_prize() public {
        // p0,p1,p3 self-field; scout fields owner's (strong) car
        address p0 = address(0xF00D00);
        address p1 = address(0xF00D01);
        address p3 = address(0xF00D03);
        _healthy(p0); _healthy(p1); _healthy(p3);   // race-ready self-fielders
        _healthy(owner);                 // the strong scouted car
        _raw(scout);                     // the fielder

        // map fielder -> car for the split check
        cup.create(0, 10);
        vm.prank(p0);    cup.registerForToken(petOf[p0]);
        vm.prank(p1);    cup.registerForToken(petOf[p1]);
        vm.prank(scout); cup.registerForToken(petOf[owner]);   // fielded entry
        vm.prank(p3);    cup.registerForToken(petOf[p3]);
        assertEq(cup.entrantCount(), 4);
        cup.start();

        // snapshot AFTER entry fees are burned so deltas are pure prize
        uint256 scoutBase = token.balanceOf(scout);
        uint256 ownerBase = token.balanceOf(owner);
        uint256 p0Base = token.balanceOf(p0);
        uint256 p1Base = token.balanceOf(p1);
        uint256 p3Base = token.balanceOf(p3);

        _settleAll(); cup.advanceRound();   // semis
        _settleAll(); cup.advanceRound();   // final

        (Tournament.Status status,,,,,,, address champion, uint256 championCar) = cup.cur();
        assertEq(uint8(status), uint8(Tournament.Status.Complete));

        uint256 pool = 40;
        uint256 prize = pool - pool * cup.RAKE_BPS() / 10_000;   // 38
        uint256 ownerCut = prize * cup.OWNER_SHARE_BPS() / 10_000;   // 11
        uint256 fielderCut = prize - ownerCut;                      // 27

        if (champion == scout) {
            // fielded entry won → 70/30 split between scout and owner. The
            // champion car is the scouted brain's TOKEN (stage 2: entries commit
            // a tokenId, not an address).
            assertEq(championCar, petOf[owner], "champion car is the scouted brain's token");
            assertEq(token.balanceOf(scout), scoutBase + fielderCut, "fielder gets 70%");
            assertEq(token.balanceOf(owner), ownerBase + ownerCut, "car owner gets 30%");
        } else {
            // a self-fielder won → full prize to them, one payment
            assertEq(championCar, petOf[champion], "self-fielded champion's own token");
            uint256 base = champion == p0 ? p0Base : champion == p1 ? p1Base : p3Base;
            assertEq(token.balanceOf(champion), base + prize, "self-field champion gets the full prize");
            assertEq(token.balanceOf(owner), ownerBase, "unrelated car owner untouched");
        }
    }

    /// Bait-and-switch (fielded self-entry): a multi-pet wallet accepts a duel
    /// committing its healthy champion TOKEN (spectators bet on that matchup).
    /// With setActivePet gone the commitment IS the explicit tokenId — playing
    /// or even training the wallet's other (weak) pet before settlement must
    /// not change which brain races.
    function test_wager_snapshots_champion_against_bait_and_switch() public {
        address w = address(0xBA24);
        (uint256 champ, uint256 weak) = _twoPets(w);
        _healthy(bob);

        vm.prank(bob);
        uint256 mid = wag.openChallengeFor(0, 20, petOf[bob]);   // bob opens (self-field)
        vm.prank(w);
        wag.acceptFor(mid, champ);                      // side B commits champ at ACCEPT

        // BAIT attempt: the wallet plays its weak pet before settlement — the
        // only lever left, and it must not touch the committed match
        vm.startPrank(w);
        game.train(weak, 0);
        game.feed(weak);
        vm.stopPrank();

        _settle(mid);

        (,,,,,,,, uint256 carA, uint256 carB) = wag.matches(mid);
        assertEq(carB, champ, "side B raced the committed champion, not the bait");
        assertTrue(carA != weak && carB != weak, "the swapped-in weak pet never raced");
        (,,,,, Wagers.Status status,,,) = wag.getMatch(mid);
        assertEq(uint8(status), uint8(Wagers.Status.Settled), "match settled on the committed brain");
    }

    /// The owner-share pays whoever owns the winning brain TOKEN AT SETTLE. If
    /// the NFT changed hands after the wager was struck, the CURRENT owner earns
    /// and the former owner gets nothing.
    function test_owner_share_pays_current_token_owner_at_settle() public {
        _healthy(owner);           // owner's champion token
        _raw(scout);
        _healthy(bob);
        uint256 champ = petOf[owner];

        vm.prank(scout);
        uint256 mid = wag.openChallengeFor(0, 50, champ);   // scout fields owner's champ (snapshotted)
        vm.prank(bob);
        wag.acceptFor(mid, petOf[bob]);

        // owner sells the champion NFT mid-wager
        address newOwner = address(0xBEEF);
        vm.prank(owner);
        petNFT.transferFrom(owner, newOwner, champ);
        assertEq(petNFT.ownerOf(champ), newOwner, "NFT transferred");

        uint256 ownerBefore = token.balanceOf(owner);
        uint256 newOwnerBefore = token.balanceOf(newOwner);
        _settle(mid);

        // the former owner never earns the owner-share, regardless of who won
        assertEq(token.balanceOf(owner), ownerBefore, "former NFT owner earns nothing");
        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(mid);
        if (winnerIdx == 0) {
            // fielded side won → owner-share routed to the CURRENT owner
            assertGt(token.balanceOf(newOwner), newOwnerBefore, "current NFT owner earns the owner-share");
        }
    }

    // -- small helpers to keep the stack shallow --
    function _stats(address who) internal view returns (uint16 streak, uint32 wins) {
        PocketGP.Pet memory pet = game.getPetByToken(petOf[who]);
        return (pet.streak, pet.wins);
    }

    function _settleAll() internal {
        uint256[] memory p = cup.pendingMatches();
        if (p.length == 0) return;
        (,,,, uint64 sb,,,,) = wag.getMatch(p[0]);
        vm.roll(uint256(sb) + 1);
        for (uint256 i; i < p.length; i++) wag.settle(p[i]);
    }
}
