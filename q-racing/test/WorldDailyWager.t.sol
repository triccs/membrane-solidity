// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "../src/WorldRegistry.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailyMazeSpec} from "../src/DailyMazeSpec.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// The campaign DAILY GHOST WAGER (owner rulings 2026-09-29, 2026-10-03,
/// 2026-10-04): a BYTES wager vs the world's daily ghost on a track DRAWN AT
/// SETTLE, separate from the solo daily. commitDailyWager burns the stake
/// (1..dailyReward), clones the bud and fixes a future block (commit + 1); the
/// permissionless settleDailyWager derives k = keccak(blockhash(target),
/// player, world, day), races with seed uint32(k) on a fresh draw of the
/// world's daily maze / family keyed by k (WorldDailyMaze.draw) — so the
/// matchup's track is unknown at commit (research/wager-house-edge.md §7: the
/// pre-simulating bettor's edge). A world with no maze spec races a rung
/// picked by k. Double-or-nothing: WIN mints
/// 2 x stake (a max-stake win = 2 x the daily reward in total); LOSS mints
/// nothing (the stake stays burned). One attempt per wallet per world per day;
/// no per-world budget; an aged-out target forfeits (no re-arm: a re-arm was
/// a free reroll, research/wager-house-edge.md).
///
/// NN brains (kind 2 MLP) are the product path: the pet is flipped to kind 2
/// before budding, so every bud and the frozen commit clone are NN cars. The
/// payout paths need a bud that finishes the settle track: they run on a
/// world with NO maze spec (the settle key picks its one rung, which the bud
/// was raised on); the draw itself is tested on maze / family worlds
/// (test_track_drawn_at_settle_*). A blank NN bud never finishes (the loss
/// path).
/// Every settle seed is a PINNED blockhash (vm.setBlockhash), never the
/// executor's synthesized one (the WorldLoops.t.sol deflake rule).
contract WorldDailyWagerTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    WorldLoops wl;
    Bytes bytesTok;
    MockCDT cdt;
    WorldDailyMaze dm;
    uint256 petId;

    address ME; // the test contract itself (set in setUp)
    address constant BOB = address(0xB0B);
    uint256 constant R = 40; // dailyReward
    uint256 constant T0_TS = 1_800_000_000;
    uint256 constant T0_BLOCK = 1000;
    uint256 constant TB = T0_BLOCK + 1; // T0_BLOCK + GHOST_SETTLE_DELAY

    function setUp() public {
        ME = address(this);
        vm.warp(T0_TS);
        vm.roll(T0_BLOCK);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), address(0xD15));
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        engine.setCaller(address(this), true); // flip the pet to an NN brain
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        petId = petNFT.mint(ME);
        engine.setBrainKind(petId, 2, 0x5EED); // NN (kind 2 MLP): the product path
        cdt.mint(ME, 1000e18);
        vm.prank(ME);
        cdt.approve(address(wc), type(uint256).max);
        bytesTok.mint(ME, 2000);
        bytesTok.mint(BOB, 2000);
        vm.warp(T0_TS);
        vm.roll(T0_BLOCK);
        assertEq(TB, T0_BLOCK + wl.GHOST_SETTLE_DELAY());
    }

    // ------------------------------------------------------------ helpers
    function _small() internal pure returns (DailyMazeSpec memory s) {
        s.w = 7;
        s.h = 7;
        s.openPct = 40;
    }

    /// Today's maze tiles for campaign world `worldId`, rolled on a private
    /// roller, copied onto the live TrackManager (to raise a bud ON it).
    function _mazeCopy(uint32 worldId, DailyMazeSpec memory s) internal returns (uint256 copyId) {
        TrackManager tmp = new TrackManager();
        WorldDailyMaze pre = new WorldDailyMaze(tmp);
        tmp.setAuthor(address(pre), true);
        pre.setRoller(address(this), true);
        (bool ok, uint256 id) = pre.roll(1, worldId, s);
        assertTrue(ok, "today's maze rolls");
        (uint8 w, uint8 h,, bytes memory tiles,,) = tmp.getTrack(id);
        copyId = tm.addTrack(w, h, tiles);
    }

    function _rookie() internal returns (uint256 id) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        id = tm.addTrack(w, h, tiles);
    }

    /// A racing world (7x7 daily maze) whose rung is a copy of today's maze.
    function _world() internal returns (uint32 wid) {
        DailyMazeSpec memory s = _small();
        uint32 expect = wc.worldCount() + 1;
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = _mazeCopy(expect, s);
        wid = wc.registerWorld(rungs, _rookie(), true);
        assertEq(wid, expect);
        wl.registerDaily(wid, R, true);
        wl.registerDailyMaze(wid, s);
    }

    function _bud(uint32 w, uint8 slot, uint32 races) internal returns (uint256 carId) {
        vm.startPrank(ME);
        wc.budFromPet(w, slot, petId, uint32(0x4242 + slot));
        for (uint32 done; done < races; done += 16) wc.train(w, slot, 0, 16);
        vm.stopPrank();
        carId = wc.budCarId(ME, w, slot);
        assertEq(engine.brainKind(carId), 2, "NN bud");
    }

    /// A racing world with NO daily-maze spec: the solo daily rotates its rung
    /// and the wager's settle track is the rung picked by the settle key (the
    /// world's one rung: a copy of a 7x7 daily-style maze, small enough that
    /// 160 NN training races raise a bud that finishes it).
    function _rungWorld() internal returns (uint32 wid) {
        uint32 expect = wc.worldCount() + 1;
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = _mazeCopy(expect, _small());
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        wid = wc.registerWorld(rungs, tm.addTrack(pw, ph, pt), true);
        assertEq(wid, expect);
        wl.registerDaily(wid, R, true);
    }

    /// A rung world with a raised NN bud in slot 0 and a BLANK NN ghost (slot 8).
    function _wagerWorld() internal returns (uint32 w, uint256 ghost) {
        w = _rungWorld();
        _bud(w, 0, 160);
        ghost = _bud(w, 8, 0);
        wl.registerDailyGhost(w, ghost, true);
    }

    function _commit(uint32 w, uint8 slot, uint256 stake) internal {
        vm.prank(ME);
        wl.commitDailyWager(w, slot, stake);
    }

    // dailyWagers -> (pending, worldId, day, targetBlock, maxTicks, family, stake, ghostId, frozenId)
    function _pending(address p) internal view returns (bool pending, uint64 tb, uint256 frozen) {
        (pending,,, tb,,,,, frozen) = wl.dailyWagers(p);
    }

    /// Mine past `tb` with a PINNED blockhash and settle (as `by`).
    function _settle(uint256 tb, bytes32 h, address by) internal returns (bool settled, bool won) {
        vm.roll(tb + 1);
        vm.setBlockhash(tb, h);
        vm.prank(by);
        return wl.settleDailyWager(ME);
    }

    function _h(uint256 i) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("daily-wager-seed", i));
    }

    // ============================================================== WIN / LOSS

    /// WIN mints 2 x stake (the stake was burned at commit, so the wallet nets
    /// +stake and supply grows by stake). A MAX-stake win (stake = dailyReward)
    /// pays 2 x the daily reward in total, not 3x (owner ruling 2026-10-03).
    /// The race is 2 cars on the settle track.
    function test_win_pays_twice_stake() public {
        (uint32 w,) = _wagerWorld();
        uint256 S = 40; // the cap: stake <= dailyReward
        uint256 b0 = bytesTok.balanceOf(ME);
        uint256 s0 = bytesTok.totalSupply();
        uint256 g0 = gasleft();
        _commit(w, 0, S);
        console.log("commitDailyWager gas (NN clone)", g0 - gasleft());
        assertEq(bytesTok.balanceOf(ME), b0 - S, "stake burned at commit");
        assertEq(bytesTok.totalSupply(), s0 - S, "burned, not escrowed");
        (bool p, uint64 tb,) = _pending(ME);
        assertTrue(p);
        assertEq(tb, TB, "target = commit block + 1");
        g0 = gasleft();
        (bool settled, bool won) = _settle(tb, _h(0), ME);
        console.log("settleDailyWager gas (NN head-to-head, rung)", g0 - gasleft());
        assertTrue(settled);
        assertTrue(won, "raised NN bud beats a blank NN ghost");
        (uint8 rank, uint16[] memory sts) = _lastRace();
        assertEq(sts.length, 2, "head-to-head");
        assertEq(rank, 0, "ahead of the ghost");
        assertEq(bytesTok.balanceOf(ME), b0 - S + 2 * S, "win: 2 x stake");
        assertEq(2 * S, 2 * R, "a max-stake win pays 2 x the daily reward in total");
        assertEq(bytesTok.totalSupply(), s0 + S, "net mint = stake");
        assertEq(wl.wagerBurnedTotal(), S);
        assertEq(wl.wagerMintedTotal(), 2 * S);
        (p,,) = _pending(ME);
        assertFalse(p, "resolved");
        // the solo daily is a separate thing: still claimable (base reward only)
        vm.prank(ME);
        (bool a,) = wl.claimDaily(w, 0);
        assertTrue(a);
        assertEq(bytesTok.balanceOf(ME), b0 + S + R, "solo daily pays R on top");
    }

    /// LOSS: a blank NN bud never finishes -> nothing minted, the stake stays
    /// burned (totalSupply down by exactly the stake: a BYTES sink).
    function test_loss_burns_stake() public {
        (uint32 w,) = _wagerWorld();
        _bud(w, 1, 0); // blank NN bud
        uint256 S = 30;
        uint256 b0 = bytesTok.balanceOf(ME);
        uint256 s0 = bytesTok.totalSupply();
        _commit(w, 1, S);
        (bool settled, bool won) = _settle(TB, _h(1), ME);
        assertTrue(settled);
        assertFalse(won);
        assertEq(bytesTok.balanceOf(ME), b0 - S, "loss: nothing back");
        assertEq(bytesTok.totalSupply(), s0 - S, "supply decreases by the stake");
    }

    // ============================================================ ONE ATTEMPT

    /// One attempt per wallet per world per day: a second commit the same day
    /// reverts (even after settling), another world is its own slot, the next
    /// day is a fresh attempt, and one pending wager per wallet at a time.
    function test_one_attempt_per_world_per_day() public {
        (uint32 w,) = _wagerWorld();
        uint32 w2 = _rungWorld();
        _bud(w2, 0, 0);
        wl.registerDailyGhost(w2, wc.budCarId(ME, w, 8), true);
        _commit(w, 0, 10);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.GhostPending.selector);
        wl.commitDailyWager(w2, 0, 10); // one PENDING wager per wallet
        _settle(TB, _h(2), ME);
        assertTrue(wl.dailyWagered(wl.today(), w, ME));
        vm.prank(ME);
        vm.expectRevert(WorldLoops.WagerUsed.selector);
        wl.commitDailyWager(w, 0, 10);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.WagerUsed.selector);
        wl.commitDailyWager(w, 1, 10); // per WALLET, not per bud slot
        _commit(w2, 0, 10); // another world: its own attempt
        _settle(TB + 1 + 1, _h(3), ME);
        // the next day is a fresh attempt
        vm.warp(T0_TS + 1 days);
        _commit(w, 0, 10);
        (bool p,,) = _pending(ME);
        assertTrue(p, "tomorrow's attempt");
    }

    /// Stake bounds (1..dailyReward), a ghost is required, the daily must be
    /// live, the bud must exist.
    function test_commit_guards() public {
        (uint32 w,) = _wagerWorld();
        vm.startPrank(ME);
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.commitDailyWager(w, 0, 0);
        uint256 maxStake = wl.wagerMaxStake(w);
        assertEq(maxStake, R, "PRIMARY cap: stake <= the world's daily reward");
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.commitDailyWager(w, 0, maxStake + 1);
        vm.expectRevert(WorldLoops.NoBud.selector);
        wl.commitDailyWager(w, 5, 10);
        vm.expectRevert(WorldLoops.BadSlot.selector);
        wl.commitDailyWager(w, 9, 10);
        vm.stopPrank();
        wl.registerDailyGhost(w, 0, false);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.NoGhost.selector);
        wl.commitDailyWager(w, 0, 10);
        wl.registerDailyGhost(w, wc.budCarId(ME, w, 8), true);
        wl.registerDaily(w, R, false);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.DailyClosed.selector);
        wl.commitDailyWager(w, 0, 10);
        wl.registerDaily(w, R, true);
        // a failed commit spends nothing: the day's attempt is still there
        assertFalse(wl.dailyWagered(wl.today(), w, ME));
        _commit(w, 0, maxStake);
        assertEq(wl.WAGER_MIN_STAKE(), 1);
        assertEq(wl.WAGER_WIN_MULT(), 2);
    }

    // ============================================================ SEED

    /// Pre-simulation cannot predict: at commit the seed block is in the
    /// future (settle before it is mined reverts SeedNotReady), and the
    /// outcome is a function of blockhash(target) — for the SAME committed
    /// brains, track and day, different target hashes give different seeds and
    /// both outcomes occur. The solo daily's block-stable seed is not the
    /// wager's seed.
    function test_seed_depends_on_future_blockhash() public {
        uint32 w = _rungWorld();
        uint256 bud = _bud(w, 0, 160);
        // an EVEN matchup: the ghost is the bud's own brain (a frozen clone
        // taken by breedBrains in the test), so only the seed decides
        uint256 ghost = uint256(keccak256("even-ghost"));
        engine.setBrainKind(ghost, 2, 1);
        engine.breedBrains(bud, bud, ghost, 1, 0, 100);
        wl.registerDailyGhost(w, ghost, true);
        _commit(w, 0, 10);
        vm.roll(TB);
        vm.expectRevert(WorldLoops.SeedNotReady.selector);
        wl.settleDailyWager(ME);
        uint256 wins;
        uint256 losses;
        uint32 firstSeed;
        for (uint256 i; i < 12 && (wins == 0 || losses == 0); i++) {
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            (, bool won) = _settle(TB, _h(100 + i), ME);
            uint32 seed = _settledSeed();
            if (i == 0) firstSeed = seed;
            else assertTrue(seed != firstSeed, "the seed moves with the blockhash");
            if (won) wins++;
            else losses++;
            vm.revertToState(snap);
        }
        console.log("even matchup over pinned target hashes: wins / losses", wins, losses);
        assertGt(wins, 0, "some target hash wins");
        assertGt(losses, 0, "some target hash loses: unknowable at commit");
    }

    /// AGED-OUT TARGET = FORFEIT (no re-arm, research/wager-house-edge.md
    /// H-REROLL). Once the target block is mined the outcome is public: on the
    /// base contract a player who saw a LOSING hash waited 256 blocks and the
    /// re-arm drew a fresh seed (the PoC turned a loss into a paid win). Here
    /// the same sequence settles as a loss: no race, no payout, no fresh target,
    /// and the day's attempt stays spent (fail-on-fixed).
    function test_aged_out_target_forfeits_no_reroll() public {
        uint32 w = _rungWorld();
        uint256 bud = _bud(w, 0, 160);
        uint256 ghost = uint256(keccak256("even-ghost")); // an even matchup: the bud's own brain
        engine.setBrainKind(ghost, 2, 1);
        engine.breedBrains(bud, bud, ghost, 1, 0, 100);
        wl.registerDailyGhost(w, ghost, true);
        uint256 b0 = bytesTok.balanceOf(ME);
        uint256 s0 = bytesTok.totalSupply();
        _commit(w, 0, 35);
        // the player reads the mined target hash and simulates: a LOSING one...
        bytes32 lose;
        for (uint256 i; i < 16 && lose == bytes32(0); i++) {
            uint256 snap = vm.snapshotState();
            (, bool won) = _settle(TB, _h(700 + i), ME);
            vm.revertToState(snap);
            if (!won) lose = _h(700 + i);
        }
        assertTrue(lose != bytes32(0), "a losing target hash exists");
        // ...so they do not settle and wait the 256-block window out
        vm.roll(TB + 300);
        assertEq(blockhash(TB), bytes32(0), "aged out");
        vm.recordLogs();
        (bool settled, bool won) = wl.settleDailyWager(ME);
        assertTrue(settled, "settled, not re-armed");
        assertFalse(won, "forfeited: settled as a loss");
        (bool expired, uint32 seed, uint256 track) = _settledExpired();
        assertTrue(expired, "expired flag");
        assertEq(seed, 0, "not raced");
        assertEq(track, 0, "no track drawn");
        (bool p,,) = _pending(ME);
        assertFalse(p, "no fresh target: the commit is closed");
        assertEq(bytesTok.balanceOf(ME), b0 - 35, "no payout, no refund");
        assertEq(bytesTok.totalSupply(), s0 - 35, "the stake stays burned");
        vm.prank(ME);
        vm.expectRevert(WorldLoops.WagerUsed.selector);
        wl.commitDailyWager(w, 0, 35); // the day's attempt is spent: no reroll by recommitting
        vm.expectRevert(WorldLoops.NoGhostCommit.selector);
        wl.settleDailyWager(ME);
    }

    /// Settle is PERMISSIONLESS: a stranger resolves the wager and the payout
    /// lands on the PLAYER (a would-be loser cannot stall it away).
    function test_permissionless_settle_pays_player() public {
        (uint32 w,) = _wagerWorld();
        uint256 b0 = bytesTok.balanceOf(ME);
        uint256 bob0 = bytesTok.balanceOf(BOB);
        _commit(w, 0, 20);
        (bool settled, bool won) = _settle(TB, _h(0), BOB);
        assertTrue(settled && won);
        assertEq(bytesTok.balanceOf(ME), b0 - 20 + 40, "payout (2 x stake) to the player");
        assertEq(bytesTok.balanceOf(BOB), bob0, "the settler gets nothing");
        vm.expectRevert(WorldLoops.NoGhostCommit.selector);
        wl.settleDailyWager(ME);
    }

    // ============================================================ FREEZE

    /// While a wager is pending, what races is FROZEN: the commit snapshots the
    /// bud into a clone (movement NN weights + duel brains, byte-exact); the
    /// player can still retrain / rebirth the bud (an uncertified bud trains;
    /// ANY bud can be reborn — certification alone does not freeze it), but the
    /// clone is untouched, and the settle race writes no brain (training off,
    /// noLearnMask 3 freezes both duel brains — the ghost's and the clone's).
    function test_pending_brain_frozen() public {
        (uint32 w, uint256 ghost) = _wagerWorld();
        uint256 bud = wc.budCarId(ME, w, 0);
        _commit(w, 0, 10);
        (,, uint256 frozen) = _pending(ME);
        assertEq(frozen, wl.dailyWagerCarId(ME, 1));
        bytes32 budNN = _nn(bud);
        bytes32 budDuel = _duel(bud);
        assertEq(_nn(frozen), budNN, "clone == bud (NN weights)");
        assertEq(_duel(frozen), budDuel, "clone == bud (duel brains)");
        // mutate the bud mid-flight: more training, then a rebirth
        vm.startPrank(ME);
        wc.train(w, 0, 0, 16);
        assertTrue(_nn(bud) != budNN, "the bud itself did change");
        wc.budFromPet(w, 0, petId, 0xBEEF);
        vm.stopPrank();
        assertEq(_nn(frozen), budNN, "clone unaffected by retrain + rebirth");
        bytes32 gNN = _nn(ghost);
        bytes32 gDuel = _duel(ghost);
        (bool settled, bool won) = _settle(TB, _h(0), ME);
        assertTrue(settled);
        assertTrue(won, "the FROZEN (raised) brain raced, not the reborn blank bud");
        assertEq(_nn(frozen), budNN, "settle wrote no NN weights");
        assertEq(_duel(frozen), budDuel, "settle wrote no duel brain (noLearnMask bit 0)");
        assertEq(_nn(ghost), gNN, "ghost NN untouched");
        assertEq(_duel(ghost), gDuel, "ghost duel brain untouched (noLearnMask bit 1)");
    }

    /// The owner cannot move the matchup mid-flight (the ghost is snapshotted
    /// at commit), and the payout is 2 x the committed stake whatever the
    /// daily reward becomes before settle.
    function test_commit_snapshots_ghost() public {
        (uint32 w,) = _wagerWorld();
        uint256 b0 = bytesTok.balanceOf(ME);
        _commit(w, 0, 30);
        // the owner swaps in the bud's own raised brain as the ghost + zeroes the reward
        wl.registerDailyGhost(w, wc.budCarId(ME, w, 0), true);
        wl.registerDaily(w, 0, true);
        (bool settled, bool won) = _settle(TB, _h(0), ME);
        assertTrue(settled && won, "raced the committed (blank) ghost");
        assertEq(bytesTok.balanceOf(ME), b0 - 30 + 60, "2 x the committed stake");
    }

    // ============================================================ MODE WORLD

    /// A W5-style DELIVERY world: the wager's win is STRICTLY more deliveries
    /// than the ghost (DailyRaceLib.score), the payout follows the per-car
    /// tallies of the settle race.
    function test_delivery_wager_scores_by_events() public {
        WorldRegistry.ModeSpec memory m;
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = MS_EV_DELIVER;
        m.carryEnabled = true;
        m.deliverReward = 40;
        m.tileClasses = hex"90a0";
        DailyMazeSpec memory s = DailySpecs.delivery();
        uint32 expect = wc.worldCount() + 1;
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = _mazeCopy(expect, s);
        uint32 w = wc.registerWorldMode(rungs, _rookie(), true, 12, 100, s.maxTicks, m);
        wl.registerDaily(w, R, true);
        wl.registerDailyMaze(w, s);
        _bud(w, 0, 160);
        wl.registerDailyGhost(w, _bud(w, 8, 0), true);
        uint256 b0 = bytesTok.balanceOf(ME);
        _commit(w, 0, 10);
        (bool settled, bool won) = _settle(TB, _h(0), ME);
        assertTrue(settled);
        (, uint16[] memory dv) = engine.getLastRaceCarry(ME);
        assertEq(dv.length, 2);
        assertEq(won, dv[0] > dv[1], "won iff strictly more deliveries");
        assertEq(bytesTok.balanceOf(ME), won ? b0 - 10 + 20 : b0 - 10);
    }

    // ============================================================ STAKE / NET FLOW

    /// The max stake IS the world's daily reward (owner ruling 2026-10-03): no
    /// separate multiple, no MAX_STAKE ceiling, no per-world budget. A world
    /// whose daily pays nothing has no wager.
    function test_stake_cap_is_the_daily_reward() public {
        (uint32 w,) = _wagerWorld();
        assertEq(wl.wagerMaxStake(w), R);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.commitDailyWager(w, 0, R + 1);
        wl.registerDaily(w, 600, true);
        assertEq(wl.wagerMaxStake(w), 600, "tracks the reward, no other ceiling");
        wl.registerDaily(w, 0, true);
        assertEq(wl.wagerMaxStake(w), 0, "no reward, no wager");
        vm.prank(ME);
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.commitDailyWager(w, 0, 1);
        wl.registerDaily(w, R, true);
        _commit(w, 0, R);
    }

    /// UNCAPPED double-or-nothing net flow: six wallets wager the same world on
    /// the same day; four hold the raised NN brain (they win), two a blank one
    /// (they lose). Every winner is paid 2 x stake (no budget, no first-come);
    /// the day's net mint is exactly stake x (wins - losses), and the burned /
    /// minted counters reconcile with totalSupply.
    function test_uncapped_double_or_nothing_net_flow() public {
        uint32 w = _rungWorld();
        uint256 raised = _bud(w, 0, 160);
        wl.registerDailyGhost(w, _bud(w, 8, 0), true);
        uint256 S = 15;
        uint256 burned0 = wl.wagerBurnedTotal();
        uint256 minted0 = wl.wagerMintedTotal();
        uint256 wins;
        uint256 losses;
        for (uint256 i; i < 6; i++) {
            address a = address(uint160(0xC0DE00 + i));
            uint256 pid = petNFT.mint(a);
            engine.setBrainKind(pid, 2, uint32(0x5EED + i));
            cdt.mint(a, 10e18);
            bytesTok.mint(a, 100);
            vm.startPrank(a);
            cdt.approve(address(wc), type(uint256).max);
            wc.budFromPet(w, 0, pid, uint32(i));
            vm.stopPrank();
            // winners 0..3 carry an exact copy of the raised brain; 4, 5 stay blank
            if (i < 4) engine.breedBrains(raised, raised, wc.budCarId(a, w, 0), 1, 0, 100);
        }
        uint256 supply0 = bytesTok.totalSupply();
        for (uint256 i; i < 6; i++) {
            address a = address(uint160(0xC0DE00 + i));
            vm.prank(a);
            wl.commitDailyWager(w, 0, S);
            (,,, uint64 tb,,,,,) = wl.dailyWagers(a);
            vm.roll(tb + 1);
            vm.setBlockhash(tb, _h(500 + i));
            uint256 bal = bytesTok.balanceOf(a);
            (, bool won) = wl.settleDailyWager(a);
            uint256 got = bytesTok.balanceOf(a) - bal;
            if (won) {
                wins++;
                assertEq(got, 2 * S, "every win pays 2 x stake (uncapped)");
            } else {
                losses++;
                assertEq(got, 0);
            }
        }
        console.log("wins / losses (stake 15 each)", wins, losses);
        assertEq(wins, 4, "the raised brain wins, the blank one loses");
        uint256 burned = wl.wagerBurnedTotal() - burned0;
        uint256 minted = wl.wagerMintedTotal() - minted0;
        assertEq(burned, 6 * S);
        assertEq(minted, wins * 2 * S);
        assertEq(bytesTok.totalSupply() + burned, supply0 + minted, "counters reconcile with supply");
        assertEq(int256(minted) - int256(burned), int256(wins * S) - int256(losses * S), "net = S x (wins - losses)");
    }

    // ------------------------------------------------------------ readers
    function _lastRace() internal view returns (uint8 rank, uint16[] memory steps) {
        (,,,, rank,,, steps,) = engine.getLastRace(ME);
    }

    function _nn(uint256 id) internal view returns (bytes32) {
        (uint8 k, uint256[] memory words) = engine.getNNBrain(id);
        return keccak256(abi.encode(k, words));
    }

    function _duel(uint256 id) internal view returns (bytes32) {
        (uint256 rps, uint256[3] memory blot) = engine.brainStore().duelBrain(id);
        return keccak256(abi.encode(rps, blot));
    }

    function _settledSeed() internal returns (uint32 seed) {
        (, seed,) = _settledExpired();
    }

    /// The last DailyWagerSettled(player, world, day, stake, won, payout, seed, expired, track).
    function _settledExpired() internal returns (bool expired, uint32 seed, uint256 track) {
        bytes32 t = keccak256("DailyWagerSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == t) {
                (,,,, seed, expired, track) =
                    abi.decode(logs[i].data, (uint32, uint256, bool, uint256, uint32, bool, uint256));
                return (expired, seed, track);
            }
        }
        revert("no DailyWagerSettled");
    }

    function _tilesOf(uint256 id) internal view returns (bytes32) {
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(id);
        return keccak256(abi.encodePacked(w, h, tiles));
    }

    /// The expected settle draw for key `k`: WorldDailyMaze.draw on a private
    /// roller (the same generator, a scratch TrackManager).
    function _expectDraw(DailyMazeSpec memory s, bytes32 k) internal returns (bool ok, bytes32 tiles) {
        TrackManager tmp = new TrackManager();
        WorldDailyMaze pre = new WorldDailyMaze(tmp);
        tmp.setAuthor(address(pre), true);
        pre.setRoller(address(this), true);
        uint256 id;
        (ok, id) = pre.draw(s, k);
        if (ok) {
            (uint8 w, uint8 h,, bytes memory t,,) = tmp.getTrack(id);
            tiles = keccak256(abi.encodePacked(w, h, t));
        }
    }

    // ============================================================ THE DRAW (2026-10-04)

    /// THE TRACK IS DRAWN AT SETTLE (owner ruling 2026-10-04): a maze world's
    /// commit fixes no track (nothing is rolled; the Wager carries the family
    /// and tick budget only); each settle races a FRESH draw of the world's
    /// spec keyed by k = keccak(blockhash(target), player, world, day) —
    /// exactly WorldDailyMaze.draw(spec, k) — so different target hashes give
    /// different tracks, none of them knowable at commit, and not the day's
    /// public maze.
    function test_track_drawn_at_settle_maze_world() public {
        uint32 w = _world();
        _bud(w, 0, 16);
        wl.registerDailyGhost(w, _bud(w, 8, 0), true);
        uint256 n0 = tm.trackCount();
        _commit(w, 0, 10);
        assertEq(tm.trackCount(), n0, "commit draws / rolls no track");
        (,,,, uint16 maxTicks, uint8 family,,,) = wl.dailyWagers(ME);
        assertEq(family, 0, "a generic maze spec");
        assertEq(maxTicks, _small().maxTicks);
        (, bool todayOk, uint256 today) = dm.dailyOf(address(wl), w, wl.today());
        bytes32 todayTiles = todayOk ? _tilesOf(today) : bytes32(0);
        bytes32 first;
        uint256 distinct;
        for (uint256 i; i < 4; i++) {
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            uint256 g0 = gasleft();
            _settle(TB, _h(900 + i), ME);
            if (i == 0) console.log("settleDailyWager gas (7x7 maze draw + NN head-to-head)", g0 - gasleft());
            (,, uint256 track) = _settledExpired();
            bytes32 tiles = _tilesOf(track);
            bytes32 k = keccak256(abi.encodePacked(_h(900 + i), ME, w, wl.today()));
            (bool ok, bytes32 want) = _expectDraw(_small(), k);
            assertTrue(ok, "the spec draws");
            assertEq(tiles, want, "the settle track = WorldDailyMaze.draw(spec, k)");
            assertTrue(tiles != todayTiles, "not the day's public maze");
            if (i == 0) first = tiles;
            else if (tiles != first) distinct++;
            vm.revertToState(snap);
        }
        assertGt(distinct, 0, "the track moves with the target hash");
    }

    /// A FAMILY world (the shipped W1-W6 shape, DailyMazeSpec w == FAMILY_W):
    /// the commit snapshots the family id and its tick budget; the settle
    /// races a fresh family draw keyed by k (owner: "a fresh family draw from
    /// the world's daily family generator, WorldFamilyGen"). The snapshot holds
    /// even if the owner re-registers the spec mid-flight.
    function test_track_drawn_at_settle_family_world() public {
        DailyMazeSpec memory s = DailySpecs.shootingFamily(); // family 4, 40 ticks
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = _rookie();
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        uint32 w = wc.registerWorld(rungs, tm.addTrack(pw, ph, pt), true);
        wl.registerDaily(w, R, true);
        wl.registerDailyMaze(w, s);
        _bud(w, 0, 16);
        wl.registerDailyGhost(w, _bud(w, 8, 0), true);
        _commit(w, 0, 10);
        (,,,, uint16 maxTicks, uint8 family,,,) = wl.dailyWagers(ME);
        assertEq(family, 4, "the world's daily family, snapshotted");
        assertEq(maxTicks, 40);
        wl.registerDailyMaze(w, DailySpecs.movementFamily()); // the owner swaps the family mid-flight
        vm.recordLogs();
        _settle(TB, _h(42), ME);
        (,, uint256 track) = _settledExpired();
        bytes32 k = keccak256(abi.encodePacked(_h(42), ME, w, wl.today()));
        (bool ok, bytes32 want) = _expectDraw(s, k);
        assertTrue(ok);
        assertEq(_tilesOf(track), want, "a fresh draw of the COMMITTED family keyed by k");
    }

    /// draw is roller-only and keyed: the same key draws the same tiles, a
    /// different key (almost surely) different ones; the candidate seeds are
    /// drawSeed(k, attempt), disjoint from the day roll's previewSeed.
    function test_draw_roller_only_and_keyed() public {
        DailyMazeSpec memory s = _small();
        vm.prank(BOB);
        vm.expectRevert(WorldDailyMaze.NotRoller.selector);
        dm.draw(s, bytes32(uint256(1)));
        (bool a, bytes32 ta) = _expectDraw(s, bytes32(uint256(7)));
        (bool b, bytes32 tb) = _expectDraw(s, bytes32(uint256(7)));
        (bool c, bytes32 tc) = _expectDraw(s, bytes32(uint256(8)));
        assertTrue(a && b && c);
        assertEq(ta, tb, "deterministic in the key");
        assertTrue(ta != tc, "the key moves the draw");
        assertTrue(dm.drawSeed(bytes32(uint256(7)), 0) != dm.drawSeed(bytes32(uint256(7)), 1));
        // the demo / twin mirror (demo/engine.js worldMaze.drawSeed) pins this value
        assertEq(dm.drawSeed(bytes32(uint256(7)), 0), 3295315239, "drawSeed == demo/engine.js");
    }
}

