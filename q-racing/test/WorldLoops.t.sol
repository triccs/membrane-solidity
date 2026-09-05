// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// The UNIFICATION layer: per-world DAILY + wagerable GHOST (owner ruling
/// 2026-09-05). Mirrors PocketGP's daily/ghost loops on the WorldCampaign world
/// layer. Reuses the WorldCampaign/GhostChallenge test wiring (TrackData.ROOKIE
/// rung + a distinct trial-track id, a raised tabular bud certifies ~240 races).
contract WorldLoopsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    WorldLoops wl;
    Bytes bytesTok; // the BYTES reward token (this test contract is its `game`)
    MockCDT cdt;

    address constant REV = address(0xD15);
    uint256 rung;       // ROOKIE — the world's curriculum rung
    uint256 trialTrack; // ROOKIE re-added under a fresh id: the world's trial track
    uint32 w1;          // rootable world
    uint256 petId;

    uint256 constant DAILY_REWARD = 40;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        bytesTok = new Bytes(address(this)); // test contract == game (can mint & add minters)
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);

        // wiring the coordinator must add: engine caller + BYTES minter
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        trialTrack = tm.addTrack(w, h, tiles);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, trialTrack, true);

        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);

        wl.registerDaily(w1, DAILY_REWARD, true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // Bud + raise a slot to (near-)certification (a reliable finisher).
    function _raise(uint8 slot, uint32 races) internal {
        wc.budFromPet(w1, slot, petId, uint32(0x4242 + slot));
        for (uint32 done; done < races; done += 16) {
            wc.train(w1, slot, 0, 16);
        }
    }

    // Bud a slot with no training (an empty-brain, DNF-prone bud).
    function _budOnly(uint8 slot) internal {
        wc.budFromPet(w1, slot, petId, uint32(0x9000 + slot));
    }

    // ============================================================== DAILY

    function test_daily_happy_pays_bytes() public {
        _raise(0, 240);
        uint256 before = bytesTok.balanceOf(address(this));
        (bool finished,) = wl.claimDaily(w1, 0);
        assertTrue(finished, "raised bud finishes the daily");
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD, "daily pays the flat reward");
        assertTrue(wl.dailyClaimed(wl.today(), w1, address(this)));
    }

    function test_daily_once_per_day_guard() public {
        _raise(0, 240);
        uint256 before = bytesTok.balanceOf(address(this));
        wl.claimDaily(w1, 0);
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD);
        // second claim same day: finishes again but pays NOTHING (once-a-day slot)
        wl.claimDaily(w1, 0);
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD, "no second payout same day");
        // next day: pays again
        vm.warp(block.timestamp + 1 days);
        wl.claimDaily(w1, 0);
        assertEq(bytesTok.balanceOf(address(this)), before + 2 * DAILY_REWARD, "new day, new reward");
    }

    function test_daily_guards() public {
        // closed daily reverts
        wl.registerDaily(w1, DAILY_REWARD, false);
        _raise(0, 16);
        vm.expectRevert(WorldLoops.DailyClosed.selector);
        wl.claimDaily(w1, 0);

        // reopen; missing bud reverts NoBud
        wl.registerDaily(w1, DAILY_REWARD, true);
        vm.expectRevert(WorldLoops.NoBud.selector);
        wl.claimDaily(w1, 5);
    }

    // ============================================================== GHOST

    // secret/commit helpers
    function _secret(uint256 n) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("secret", n));
    }

    function _commit(bytes32 secret) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(secret));
    }

    function test_ghost_wager_win_pays_out() public {
        _raise(0, 240);       // strong player bud
        _budOnly(2);          // empty-brain ghost
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);

        bytesTok.mint(address(this), 1000);
        uint256 before = bytesTok.balanceOf(address(this));
        uint256 stake = 50;
        uint16 mult = wl.ghostMultPct(w1, address(this));
        assertEq(mult, 180, "first attempt pays the full multiplier");

        bytes32 secret = _secret(1);
        wl.challengeWorldGhost(w1, 0, stake, _commit(secret));
        assertEq(bytesTok.balanceOf(address(this)), before - stake, "stake burned at commit");

        (,,,,, uint64 tb) = wl.ghostCommitOf(address(this));
        vm.roll(uint256(tb) + 1);
        (bool settled, bool won) = wl.settleWorldGhost(secret);
        assertTrue(settled);
        assertTrue(won, "strong bud beats the empty-brain ghost");
        assertEq(bytesTok.balanceOf(address(this)), before - stake + stake * mult / 100, "win pays stake*mult/100");
        assertEq(wl.ghostWins(address(this)), 1);
    }

    function test_ghost_wager_loss_pays_nothing() public {
        _budOnly(1);          // empty-brain player bud
        _raise(3, 240);       // strong ghost
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 3), true);

        bytesTok.mint(address(this), 1000);
        uint256 before = bytesTok.balanceOf(address(this));
        uint256 stake = 50;

        bytes32 secret = _secret(2);
        wl.challengeWorldGhost(w1, 1, stake, _commit(secret));
        (,,,,, uint64 tb) = wl.ghostCommitOf(address(this));
        vm.roll(uint256(tb) + 1);
        (bool settled, bool won) = wl.settleWorldGhost(secret);
        assertTrue(settled);
        assertFalse(won, "empty-brain bud loses to the strong ghost");
        assertEq(bytesTok.balanceOf(address(this)), before - stake, "loss forfeits the burned stake, pays nothing");
        assertEq(wl.ghostLosses(address(this)), 1);
    }

    /// The load-bearing seed hardening (money race): the seed does not exist at
    /// commit, settle needs the reveal, and a commit settles exactly once.
    function test_ghost_seed_hardening() public {
        _budOnly(0);
        _budOnly(2);
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);
        bytesTok.mint(address(this), 1000);

        bytes32 secret = _secret(3);
        wl.challengeWorldGhost(w1, 0, 50, _commit(secret));
        (,,,,, uint64 tb) = wl.ghostCommitOf(address(this));

        // unknowable at commit time (future block)
        assertGt(uint256(tb), block.number, "seed block is in the future");
        assertEq(blockhash(uint256(tb)), bytes32(0), "seed unknowable at commit");

        // cannot settle before the seed block is mined
        vm.expectRevert(WorldLoops.SeedNotReady.selector);
        wl.settleWorldGhost(secret);
        vm.roll(uint256(tb));
        vm.expectRevert(WorldLoops.SeedNotReady.selector);
        wl.settleWorldGhost(secret);

        // seed block mined: a WRONG reveal cannot settle
        vm.roll(uint256(tb) + 1);
        vm.expectRevert(WorldLoops.BadReveal.selector);
        wl.settleWorldGhost(_secret(999));

        // correct reveal settles, and it cannot be settled twice
        (bool settled,) = wl.settleWorldGhost(secret);
        assertTrue(settled);
        vm.expectRevert(WorldLoops.NoGhostCommit.selector);
        wl.settleWorldGhost(secret);
    }

    /// Past the 256-block blockhash horizon the seed reads as zero — settle must
    /// RE-ARM to a fresh future block, not race on a constant seed.
    function test_ghost_rearms_past_window() public {
        _raise(0, 240);
        _budOnly(2);
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);
        bytesTok.mint(address(this), 1000);

        bytes32 secret = _secret(4);
        wl.challengeWorldGhost(w1, 0, 50, _commit(secret));
        (,,,,, uint64 tb0) = wl.ghostCommitOf(address(this));
        vm.roll(uint256(tb0) + 300);
        assertEq(blockhash(uint256(tb0)), bytes32(0), "hash aged out");

        (bool settled,) = wl.settleWorldGhost(secret);
        assertFalse(settled, "re-armed, not raced");
        (bool pending,,, uint64 tb1,,) = _commitTuple();
        assertTrue(pending, "commit still live");
        assertEq(uint256(tb1), block.number + wl.GHOST_SETTLE_DELAY(), "fresh future seed block");

        vm.roll(uint256(tb1) + 1);
        (settled,) = wl.settleWorldGhost(secret);
        assertTrue(settled, "settles normally on the re-armed block");
    }

    // ghostCommitOf returns (pending, worldId, slot, stake, multPct, targetBlock)
    function _commitTuple()
        internal
        view
        returns (bool pending, uint32 worldId, uint8 slot, uint64 targetBlock, uint256 stake, uint16 multPct)
    {
        (pending, worldId, slot, stake, multPct, targetBlock) = wl.ghostCommitOf(address(this));
    }

    function test_ghost_decay_charged_at_commit() public {
        _budOnly(0);
        _budOnly(2);
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);
        bytesTok.mint(address(this), 1000);

        assertEq(wl.ghostMultPct(w1, address(this)), 180);
        bytes32 secret = _secret(5);
        wl.challengeWorldGhost(w1, 0, 5, _commit(secret));
        assertEq(wl.ghostMultPct(w1, address(this)), 160, "one decay step per commit, before any outcome");
    }

    function test_ghost_stake_bounds_and_one_at_a_time() public {
        _budOnly(0);
        _budOnly(2);
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);
        bytesTok.mint(address(this), 1000);

        uint256 overMax = wl.MAX_STAKE() + 1;
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.challengeWorldGhost(w1, 0, 0, _commit(_secret(6)));
        vm.expectRevert(WorldLoops.BadStake.selector);
        wl.challengeWorldGhost(w1, 0, overMax, _commit(_secret(6)));

        // no ghost registered on a fresh world path
        vm.expectRevert(WorldLoops.NoGhost.selector);
        wl.challengeWorldGhost(999, 0, 10, _commit(_secret(6)));

        // one commit at a time
        wl.challengeWorldGhost(w1, 0, 10, _commit(_secret(7)));
        vm.expectRevert(WorldLoops.GhostPending.selector);
        wl.challengeWorldGhost(w1, 0, 10, _commit(_secret(8)));
    }

    function test_cancel_stale_commit_frees_slot() public {
        _budOnly(0);
        _budOnly(2);
        wl.registerWorldGhost(w1, wc.budCarId(address(this), w1, 2), true);
        bytesTok.mint(address(this), 1000);

        wl.challengeWorldGhost(w1, 0, 10, _commit(_secret(9)));
        (,,,,, uint64 tb) = wl.ghostCommitOf(address(this));

        // not yet stale
        vm.roll(uint256(tb) + 1);
        vm.expectRevert(WorldLoops.NotStale.selector);
        wl.cancelStaleCommit(address(this));

        // past targetBlock + COMMIT_TTL: permissionless cancel frees the slot
        vm.roll(uint256(tb) + wl.COMMIT_TTL() + 1);
        wl.cancelStaleCommit(address(this));
        (bool pending,,,,,) = wl.ghostCommitOf(address(this));
        assertFalse(pending, "stale commit cleared");

        // slot freed: a new commit is accepted
        wl.challengeWorldGhost(w1, 0, 10, _commit(_secret(10)));
    }
}
