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

/// The campaign DAILY GHOST WAGER (owner ruling 2026-09-29): a BYTES wager on
/// the day's maze vs the world's daily ghost, separate from the solo daily.
/// commitDailyWager burns the stake and fixes a future block; the
/// permissionless settleDailyWager races with seed keccak(blockhash(target),
/// player, world, day). WIN mints 2 x stake + dailyReward; LOSS mints nothing
/// (the stake stays burned). One attempt per wallet per world per day.
///
/// NN brains (kind 2 MLP) are the product path: the pet is flipped to kind 2
/// before budding, so every bud and the frozen commit clone are NN cars. The
/// win path needs a bud that can finish the day's maze: an NN bud raised on a
/// copy of TODAY'S 7x7 maze finishes it at 160 races here (8 of 8 target
/// hashes vs a blank ghost; measured, DEV-NOTES "Daily ghost wager" — NN
/// finishing is FRAGILE: the same bud raised by a different wallet address
/// never finished in 480 races, and this one fails at the 240-race level);
/// a blank NN bud never finishes (the loss path).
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
    uint256 constant TB = T0_BLOCK + 4; // T0_BLOCK + GHOST_SETTLE_DELAY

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

    /// A world with a raised NN bud in slot 0 and a BLANK NN ghost (slot 8).
    function _wagerWorld() internal returns (uint32 w, uint256 ghost) {
        w = _world();
        _bud(w, 0, 160);
        ghost = _bud(w, 8, 0);
        wl.registerDailyGhost(w, ghost, true);
    }

    function _commit(uint32 w, uint8 slot, uint256 stake) internal {
        vm.prank(ME);
        wl.commitDailyWager(w, slot, stake);
    }

    function _pending(address p) internal view returns (bool pending, uint64 tb, uint256 frozen) {
        (pending,,, tb,,,,, frozen,) = wl.dailyWagers(p);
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

    /// WIN mints 2 x stake + dailyReward (the stake was burned at commit, so
    /// the wallet nets stake + R and supply grows by stake + R). The race is 2
    /// cars on today's maze and the loser pays nothing extra.
    function test_win_pays_twice_stake_plus_reward() public {
        (uint32 w,) = _wagerWorld();
        uint256 S = 40; // the cap: stake <= dailyReward
        uint256 b0 = bytesTok.balanceOf(ME);
        uint256 s0 = bytesTok.totalSupply();
        uint256 g0 = gasleft();
        _commit(w, 0, S);
        console.log("commitDailyWager gas (NN clone + maze roll)", g0 - gasleft());
        assertEq(bytesTok.balanceOf(ME), b0 - S, "stake burned at commit");
        assertEq(bytesTok.totalSupply(), s0 - S, "burned, not escrowed");
        (bool p, uint64 tb,) = _pending(ME);
        assertTrue(p);
        assertEq(tb, TB, "target = commit block + 4");
        g0 = gasleft();
        (bool settled, bool won) = _settle(tb, _h(0), ME);
        console.log("settleDailyWager gas (NN head-to-head, 7x7)", g0 - gasleft());
        assertTrue(settled);
        assertTrue(won, "raised NN bud beats a blank NN ghost");
        (uint8 rank, uint16[] memory sts) = _lastRace();
        assertEq(sts.length, 2, "head-to-head");
        assertEq(rank, 0, "ahead of the ghost");
        assertEq(bytesTok.balanceOf(ME), b0 - S + 2 * S + R, "win: 2 x stake + dailyReward");
        assertEq(bytesTok.totalSupply(), s0 + S + R, "net mint = stake + reward");
        (p,,) = _pending(ME);
        assertFalse(p, "resolved");
        // the solo daily is a separate thing: still claimable (base reward only)
        vm.prank(ME);
        (bool a,) = wl.claimDaily(w, 0);
        assertTrue(a);
        assertEq(bytesTok.balanceOf(ME), b0 + S + 2 * R, "solo daily pays R on top");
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
        uint32 w2 = _world();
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
        _settle(TB + 1 + 4, _h(3), ME);
        // the next day is a fresh attempt
        vm.warp(T0_TS + 1 days);
        _commit(w, 0, 10);
        (bool p,,) = _pending(ME);
        assertTrue(p, "tomorrow's attempt");
    }

    /// Stake bounds (1..MAX_STAKE), a ghost is required, the daily must be live,
    /// the bud must exist.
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
        assertEq(wl.MAX_STAKE(), 500);
    }

    // ============================================================ SEED

    /// Pre-simulation cannot predict: at commit the seed block is in the
    /// future (settle before it is mined reverts SeedNotReady), and the
    /// outcome is a function of blockhash(target) — for the SAME committed
    /// brains, maze and day, different target hashes give different seeds and
    /// both outcomes occur. The solo daily's block-stable seed is not the
    /// wager's seed.
    function test_seed_depends_on_future_blockhash() public {
        uint32 w = _world();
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

    /// Re-arm: if the target block ages out of the 256-block window the commit
    /// is re-armed to a fresh future block (never voided, never raced on a
    /// zero hash, no refund), and settles normally afterwards.
    function test_rearm_when_target_ages_out() public {
        (uint32 w,) = _wagerWorld();
        uint256 b0 = bytesTok.balanceOf(ME);
        _commit(w, 0, 35);
        uint256 late = TB + 300;
        vm.roll(late); // blockhash(TB) == 0 now
        (bool settled, bool won) = wl.settleDailyWager(ME);
        assertFalse(settled);
        assertFalse(won);
        (bool p, uint64 tb,) = _pending(ME);
        assertTrue(p, "never voided");
        assertEq(uint256(tb), late + 4, "re-armed to a fresh future block");
        assertEq(bytesTok.balanceOf(ME), b0 - 35, "no refund on re-arm");
        (settled, won) = _settle(tb, _h(0), ME);
        assertTrue(settled);
        assertTrue(won);
        assertEq(bytesTok.balanceOf(ME), b0 - 35 + 70 + R);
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
        assertEq(bytesTok.balanceOf(ME), b0 - 20 + 40 + R, "payout to the player");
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

    /// The owner cannot move the matchup or the reward mid-flight: ghost and
    /// dailyReward are snapshotted at commit.
    function test_commit_snapshots_ghost_and_reward() public {
        (uint32 w,) = _wagerWorld();
        uint256 b0 = bytesTok.balanceOf(ME);
        _commit(w, 0, 30);
        // the owner swaps in the bud's own raised brain as the ghost + zeroes the reward
        wl.registerDailyGhost(w, wc.budCarId(ME, w, 0), true);
        wl.registerDaily(w, 0, true);
        (bool settled, bool won) = _settle(TB, _h(0), ME);
        assertTrue(settled && won, "raced the committed (blank) ghost");
        assertEq(bytesTok.balanceOf(ME), b0 - 30 + 60 + R, "committed reward");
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
        assertEq(bytesTok.balanceOf(ME), won ? b0 - 10 + 20 + R : b0 - 10);
    }

    // ============================================================ INFLATION CAPS

    /// PRIMARY cap: stake <= dailyReward x stakeMultPct/100 (default 100%),
    /// owner-tunable within the code cap (500%), never above MAX_STAKE; the
    /// double budget multiple is code-capped too.
    function test_stake_cap_tied_to_daily_reward() public {
        (uint32 w,) = _wagerWorld();
        assertEq(wl.wagerMaxStake(w), R);
        vm.prank(ME);
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.commitDailyWager(w, 0, R + 1);
        wl.setWagerTerms(w, 250, 0);
        assertEq(wl.wagerMaxStake(w), R * 5 / 2);
        vm.expectRevert(WorldLoops.BadWagerTerms.selector);
        wl.setWagerTerms(w, 501, 0);
        vm.expectRevert(WorldLoops.BadWagerTerms.selector);
        wl.setWagerTerms(w, 0, 1001);
        vm.prank(address(0xBAD));
        vm.expectRevert(WorldLoops.NotOwner.selector);
        wl.setWagerTerms(w, 100, 1);
        wl.registerDaily(w, 400, true);
        wl.setWagerTerms(w, 500, 0);
        assertEq(wl.wagerMaxStake(w), 500, "never above MAX_STAKE");
        wl.registerDaily(w, 0, true);
        assertEq(wl.wagerMaxStake(w), 0, "no reward, no wager");
        wl.registerDaily(w, R, true);
        wl.setWagerTerms(w, 0, 0);
        assertEq(wl.wagerBudgetLeft(w, wl.today()), R * wl.DEFAULT_WAGER_BUDGET_MULT(), "generous default budget");
    }

    /// SAFETY VALVE + net flow: six wallets wager the same world on the same
    /// day — four hold the raised NN brain (they win), two a blank one (they
    /// lose) — under a deliberately TIGHT double budget (1 x dailyReward). The
    /// doubles are paid first-come at settle until the budget is spent (the
    /// third winner gets the remainder, the fourth only stake + reward). The
    /// wager system's net mint that day is exactly sum(doubles) + wins x R -
    /// lost stakes, so for ANY win-rate p the inflation above the
    /// (solo-daily-sized) reward is bounded by the budget. The burned / minted
    /// totals track it and reconcile with totalSupply.
    function test_double_budget_bounds_daily_net_mint() public {
        uint32 w = _world();
        uint256 raised = _bud(w, 0, 160);
        wl.registerDailyGhost(w, _bud(w, 8, 0), true);
        wl.setWagerTerms(w, 0, 1); // budget = 1 x R = 40 BYTES of doubles today
        uint32 d = wl.today();
        assertEq(wl.wagerBudgetLeft(w, d), R);
        uint256 S = 15;
        uint256 burned0 = wl.wagerBurnedTotal();
        uint256 minted0 = wl.wagerMintedTotal();
        uint256 wins;
        uint256 losses;
        uint256 doubles;
        uint256 supply0;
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
        supply0 = bytesTok.totalSupply();
        for (uint256 i; i < 6; i++) {
            address a = address(uint160(0xC0DE00 + i));
            vm.prank(a);
            wl.commitDailyWager(w, 0, S);
            (,,, uint64 tb,,,,,,) = wl.dailyWagers(a);
            vm.roll(tb + 1);
            vm.setBlockhash(tb, _h(500 + i));
            uint256 left = wl.wagerBudgetLeft(w, d);
            uint256 bal = bytesTok.balanceOf(a);
            (, bool won) = wl.settleDailyWager(a);
            uint256 got = bytesTok.balanceOf(a) - bal;
            if (won) {
                wins++;
                uint256 dbl = got - S - R;
                assertEq(dbl, S < left ? S : left, "double = min(stake, budget left)");
                doubles += dbl;
            } else {
                losses++;
                assertEq(got, 0);
            }
        }
        console.log("wins / losses / doubles paid (budget 40)", wins, losses, doubles);
        assertEq(wins, 4, "the raised brain wins, the blank one loses");
        assertEq(doubles, R, "the budget binds: 15 + 15 + 10 + 0");
        assertEq(wl.wagerBudgetLeft(w, d), 0);
        assertEq(wl.wagerDoubleMinted(d, w), R);
        uint256 burned = wl.wagerBurnedTotal() - burned0;
        uint256 minted = wl.wagerMintedTotal() - minted0;
        assertEq(burned, 6 * S);
        assertEq(minted, wins * (S + R) + doubles);
        assertEq(bytesTok.totalSupply() + burned, supply0 + minted, "counters reconcile with supply");
        // inflation above the daily reward (net of the winners' returned stakes) <= the budget
        assertLe(minted - wins * S - wins * R, R);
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
        bytes32 t = keccak256("DailyWagerSettled(address,uint32,uint32,uint256,bool,uint256,uint256,uint32)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == t) {
                (,,,,, seed) = abi.decode(logs[i].data, (uint32, uint256, bool, uint256, uint256, uint32));
                return seed;
            }
        }
        revert("no DailyWagerSettled");
    }
}

