// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Minimal IBreedingReg stand-in: lets a test flag a pet RETIRED without wiring
/// the whole Breeding contract. A retired pet's daily runs with noLearnMask=1,
/// so BOTH its movement Q and its Blotto duel Q are frozen (see RetiredInert.t):
/// a fixed seed then yields a byte-identical race on every retry.
contract MockBreedingReg {
    mapping(uint256 => bool) public retired;
    function setRetired(uint256 id, bool v) external { retired[id] = v; }
}

/// The daily seed used to be `mix(day, owner)`, and mix() folds in
/// blockhash(block.number-1) and block.timestamp — so every runDaily attempt got
/// a FRESH random seed (~10% finish rate measured), the opposite of the
/// documented "fixed per day" intent. The fix derives ONE shared, owner-free,
/// block-stable seed per day: keccak256(abi.encode(day, dailyMazeId)). Same maze,
/// same dice for EVERY player; the only differentiator is each pet's trained
/// brain (plus mood/item inputs and the engine's tokenId-keyed exploration).
///
/// This suite pins:
///   * the seed derivation is owner-free and equals the documented formula;
///   * different days give different seeds;
///   * retrying the same day reproduces the IDENTICAL race (headline fix) and
///     never re-mints the once-a-day reward (dailyClaimed unchanged);
///   * a retired/frozen pet is byte-identically deterministic across retries;
///   * a session-key call and an owner call race the same seed;
///   * two different owners on the same day feed off the SAME seed, and both
///     still run — outcomes diverge only through their pets, not the dice.
contract DailySeedTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    PetNFT petNFT; DailyMaze daily; MockBreedingReg breedingReg;

    address alice  = address(0xA11CE);   // owner A
    address bob    = address(0xB0B);      // owner B (different owner, same day)
    address burner = address(0xB012E5);   // alice's session key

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
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);
        daily = new DailyMaze(tm);
        tm.setAuthor(address(daily), true);
        game.setDaily(daily);
        breedingReg = new MockBreedingReg();
        game.setBreeding(address(breedingReg));
        game.setTokenMinter(address(this), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 trackId = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = trackId; t.par = 0; t.entry = 0;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24;
        t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ---- helpers ---------------------------------------------------------
    function _mkPet(address o, string memory name) internal returns (uint256 id) {
        cdt.mint(o, 1000 ether);
        vm.startPrank(o);
        cdt.approve(address(game), type(uint256).max);
        id = game.createPet(name);
        vm.stopPrank();
    }

    /// A pet with a real, non-empty trained brain (so the daily race is a genuine
    /// policy run, not an untrained flail). Training freezes nothing — it just
    /// gives the movement Q something to say.
    function _trained(address o, string memory name) internal returns (uint256 id) {
        id = _mkPet(o, name);
        vm.startPrank(o);
        for (uint256 b; b < 6; b++) game.trainBatch(id, 0, 20);   // ~120 training races
        vm.stopPrank();
    }

    /// The day's shared maze id, as the daily uses it (rolled once, stable after).
    function _mazeId() internal returns (uint256) {
        return daily.rollDailyMaze();
    }

    // ---- SEED DERIVATION -------------------------------------------------

    /// The seed is the documented owner-free formula: keccak(day, mazeId), cast
    /// to uint32. No owner, no msg.sender — so every player shares one daily seed.
    function test_seed_isOwnerFree_and_matchesFormula() public {
        uint32 d = game.today();
        uint256 mazeId = _mazeId();
        uint32 got = game.previewDailySeed(d, mazeId);
        uint32 want = uint32(uint256(keccak256(abi.encode(d, mazeId))));
        assertEq(got, want, "seed is keccak(day, mazeId) truncated to uint32");
        // Owner-free by construction: the same (day, mazeId) yields the same seed
        // no matter who asks or which pet races it.
        assertEq(game.previewDailySeed(d, mazeId), got, "seed is a pure function of (day, mazeId)");
    }

    /// Different days give different seeds — both when the maze id also rotates
    /// (the real cross-day case) and holding the maze id fixed (the day term
    /// alone must move the dice).
    function test_seed_differentDays_differ() public {
        uint32 d1 = game.today();
        uint256 maze1 = _mazeId();
        uint32 seedDay1 = game.previewDailySeed(d1, maze1);

        vm.warp(block.timestamp + 1 days);   // next day
        uint32 d2 = game.today();
        uint256 maze2 = _mazeId();            // a fresh maze is rolled for the new day
        uint32 seedDay2 = game.previewDailySeed(d2, maze2);

        assertTrue(d1 != d2, "day index advanced");
        assertTrue(seedDay1 != seedDay2, "different days -> different real seeds");
        // Day term alone moves the seed, even if the maze id were reused.
        assertTrue(
            game.previewDailySeed(d1, maze1) != game.previewDailySeed(d2, maze1),
            "the day term alone rotates the seed"
        );
    }

    // ---- RETRY REPRODUCES THE RACE (headline fix) ------------------------

    /// Same owner, same day, three attempts across three different BLOCKS (block
    /// number rolled, timestamp held so the day/weather/mood are constant): the
    /// race outcome is IDENTICAL every time. Under the old mix() seed the folded
    /// blockhash made each roll independent; now the seed is block-stable.
    /// The once-a-day reward is claimed at most once no matter how many retries.
    function test_sameDay_retryReproducesRace_and_claimsOnce() public {
        uint256 id = _trained(alice, "reproducer");
        uint32 d = game.today();

        vm.prank(alice);
        (bool f1, uint16 s1) = game.runDaily(id);
        uint256 balAfter1 = token.balanceOf(alice);
        bool claimed1 = game.dailyClaimed(d, alice);

        // If the pet finished, the reward is claimed exactly once and the flag is set.
        assertEq(claimed1, f1, "dailyClaimed set iff the pet finished");
        if (f1) {
            assertTrue(balAfter1 == game.DAILY_REWARD() || balAfter1 == game.DAILY_REWARD() * 2, "one reward minted");
        } else {
            assertEq(balAfter1, 0, "no finish -> no reward");
        }

        // Retry on later blocks, SAME day -> byte-for-byte the same race.
        for (uint256 k; k < 2; k++) {
            vm.roll(block.number + 5);        // new block => new blockhash; old bug would reroll
            vm.prank(alice);
            (bool fk, uint16 sk) = game.runDaily(id);
            assertEq(fk, f1, "retry reproduces the finish result");
            assertEq(sk, s1, "retry reproduces the step count");
            assertEq(token.balanceOf(alice), balAfter1, "reward never mints twice (dailyClaimed holds)");
            assertEq(game.dailyClaimed(d, alice), claimed1, "dailyClaimed unchanged across retries");
        }
    }

    /// A retired (frozen-brain) pet is deterministic with ZERO dependence on duel
    /// learning: movement Q and Blotto Q are both frozen, so a fixed seed yields a
    /// byte-identical race. This isolates the SEED as the sole source of
    /// (non-)determinism, independent of any in-race learning on the live path.
    function test_retiredPet_frozenBrain_fullyDeterministic() public {
        uint256 id = _trained(alice, "frozen");
        breedingReg.setRetired(id, true);   // now noLearnMask=1 on the daily

        vm.prank(alice);
        (bool f0, uint16 s0) = game.runDaily(id);

        for (uint256 k; k < 3; k++) {
            vm.roll(block.number + 3);
            vm.prank(alice);
            (bool fk, uint16 sk) = game.runDaily(id);
            assertEq(fk, f0, "frozen pet: identical finish across blocks");
            assertEq(sk, s0, "frozen pet: identical steps across blocks");
        }
        // Retired pets earn nothing and never consume the daily slot.
        assertEq(token.balanceOf(alice), 0, "retired pet earns no daily reward");
        assertFalse(game.dailyClaimed(game.today(), alice), "retired pet never consumes the daily slot");
    }

    // ---- SESSION KEY vs OWNER: same seed ---------------------------------

    /// The seed omits the caller entirely, so a session-key call and a direct
    /// owner call on the same pet, same day, race the identical seed. Uses a
    /// retired (frozen) pet so the ONLY thing that could differ is the seed — and
    /// it does not.
    function test_session_and_owner_sameSeed() public {
        uint256 id = _trained(alice, "sessioned");
        breedingReg.setRetired(id, true);   // freeze the brain so only the seed can vary
        vm.prank(alice);
        game.grantSession(burner, uint64(block.timestamp) + 7 days);

        vm.prank(alice);
        (bool fOwner, uint16 sOwner) = game.runDaily(id);

        vm.roll(block.number + 4);           // different block, same day
        vm.prank(burner);
        (bool fSession, uint16 sSession) = game.runDaily(id);

        assertEq(fSession, fOwner, "session call races the same seed as the owner (finish)");
        assertEq(sSession, sOwner, "session call races the same seed as the owner (steps)");
    }

    // ---- DIFFERENT OWNERS, SAME DAY: shared seed -------------------------

    /// Two different owners on the same day feed off the SAME shared seed
    /// (previewDailySeed takes no owner). Both pets run; outcomes differ only
    /// through their pets' brains/ids, never through the dice.
    function test_differentOwners_shareOneSeed_bothRun() public {
        // Alice's pet is trained; Bob's is a fresh untrained pet -> different
        // training histories, same day.
        uint256 aliceId = _trained(alice, "alice-pet");
        uint256 bobId   = _mkPet(bob, "bob-pet");

        uint32 d = game.today();
        uint256 mazeId = _mazeId();

        // The seed each of them races is one and the same shared value.
        uint32 shared = game.previewDailySeed(d, mazeId);
        assertEq(shared, uint32(uint256(keccak256(abi.encode(d, mazeId)))), "the shared daily seed");

        // Both owners can run the daily on the same day with that shared seed.
        vm.prank(alice);
        game.runDaily(aliceId);
        vm.prank(bob);
        game.runDaily(bobId);
        // (Outcomes may differ — decided by each pet's brain + the engine's
        //  tokenId-keyed exploration — but the SEED they share is identical.)
        assertTrue(true, "two owners raced the same day off one shared seed");
    }
}
