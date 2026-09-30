// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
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
import {Treasury, ITreasurySink} from "../src/Treasury.sol";
import {ITreasuryRecorder} from "../src/WorldLoops.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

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

    // DETERMINISM PINS (deflake 2026-09-27, DEV-NOTES "Known flakes"). Every
    // block/time input a test consumes is an ABSOLUTE constant set by a
    // cheatcode — never the runner's ambient env, never a value read back off
    // the moving block:
    //   - setUp pins block/time FIRST, so registration + every commit's
    //     targetBlock derive from T0_BLOCK (was: pinned at the END of setUp,
    //     after registration ran at the ambient default block/time).
    //   - ghost commits land at exactly GHOST_TB = T0_BLOCK + GHOST_SETTLE_DELAY
    //     (asserted), and every vm.roll target is an absolute function of it.
    //   - the settle seed's blockhash(targetBlock) is PINNED via vm.setBlockhash
    //     (_mineSeed) instead of trusting the backend's synthesized blockhash,
    //     so the ghost race seed — hence win/loss — is a pure function of the
    //     test, not of how the executor fills unset block hashes.
    uint256 constant T0_BLOCK = 1000;
    uint256 constant T0_TS = 1_800_000_000;
    uint256 constant GHOST_TB = T0_BLOCK + 4; // T0_BLOCK + WorldLoops.GHOST_SETTLE_DELAY

    function setUp() public {
        vm.warp(T0_TS);
        vm.roll(T0_BLOCK);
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
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        trialTrack = tm.addTrack(pw, ph, pt); // tile-distinct trial
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, trialTrack, true);

        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);

        wl.registerDaily(w1, DAILY_REWARD, true);

        // re-pin (setUp deploys/registers above; the env must enter every test
        // at exactly these values) and sanity-check the ghost timing constant.
        vm.warp(T0_TS);
        vm.roll(T0_BLOCK);
        assertEq(GHOST_TB, T0_BLOCK + wl.GHOST_SETTLE_DELAY(), "GHOST_TB pin matches the contract delay");
    }

    /// Pin blockhash(tb) to a fixed per-block value and mine past it (roll to
    /// tb + 1), so a settle's seed never depends on the executor's ambient
    /// blockhash synthesis.
    function _mineSeed(uint256 tb) internal {
        vm.roll(tb + 1); // setBlockhash only accepts a block <= the current one
        vm.setBlockhash(tb, keccak256(abi.encodePacked("worldloops-seed", tb)));
    }

    /// The commit's targetBlock, asserted equal to the pinned expectation.
    function _tb(uint256 expected) internal view returns (uint64 tb) {
        (,,,,, tb) = wl.ghostCommitOf(address(this));
        assertEq(uint256(tb), expected, "targetBlock pinned");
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
        vm.warp(T0_TS + 1 days);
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

        _mineSeed(_tb(GHOST_TB));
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
        _mineSeed(_tb(GHOST_TB));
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
        uint64 tb = _tb(GHOST_TB);

        // unknowable at commit time (future block)
        assertGt(uint256(tb), T0_BLOCK, "seed block is in the future");
        assertEq(blockhash(uint256(tb)), bytes32(0), "seed unknowable at commit");

        // cannot settle before the seed block is mined
        vm.expectRevert(WorldLoops.SeedNotReady.selector);
        wl.settleWorldGhost(secret);
        vm.roll(GHOST_TB);
        vm.expectRevert(WorldLoops.SeedNotReady.selector);
        wl.settleWorldGhost(secret);

        // seed block mined: a WRONG reveal cannot settle
        _mineSeed(GHOST_TB);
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
        uint64 tb0 = _tb(GHOST_TB);
        vm.roll(GHOST_TB + 300);
        assertEq(blockhash(uint256(tb0)), bytes32(0), "hash aged out");

        (bool settled,) = wl.settleWorldGhost(secret);
        assertFalse(settled, "re-armed, not raced");
        (bool pending,,, uint64 tb1,,) = _commitTuple();
        assertTrue(pending, "commit still live");
        assertEq(uint256(tb1), GHOST_TB + 300 + wl.GHOST_SETTLE_DELAY(), "fresh future seed block");

        _mineSeed(GHOST_TB + 300 + wl.GHOST_SETTLE_DELAY());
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
        _tb(GHOST_TB);

        // not yet stale
        vm.roll(GHOST_TB + 1);
        vm.expectRevert(WorldLoops.NotStale.selector);
        wl.cancelStaleCommit(address(this));

        // past targetBlock + COMMIT_TTL: permissionless cancel frees the slot
        vm.roll(GHOST_TB + wl.COMMIT_TTL() + 1);
        wl.cancelStaleCommit(address(this));
        (bool pending,,,,,) = wl.ghostCommitOf(address(this));
        assertFalse(pending, "stale commit cleared");

        // slot freed: a new commit is accepted
        wl.challengeWorldGhost(w1, 0, 10, _commit(_secret(10)));
    }

    // ================================================= MODE WORLDS (W5 shape)
    // The W5 "Delivery" go-live wiring (campaign-launch-runbook.md step 4):
    // dailies are mode-aware (EVENT_COUNT pays on >=1 delivery, never on `fin`
    // — finish tiles are disarmed under EVENT_COUNT), wagered ghosts are
    // racing-only in code. Content here is this file's bespoke-minimal idiom
    // (a micro porter corridor, not the real W5 geometry — that needs the
    // sims-profile budgets, see W5DeliverySim.t.sol).

    uint8 constant M_WALL = 0x11;
    uint8 constant M_ROAD = 0x10;
    uint8 constant M_START = 0x18;
    uint8 constant M_FIN = 0x14;
    uint8 constant M_ITEM = 0x90;  // TileTable.PICKUP_ITEM
    uint8 constant M_DEPOT = 0xA0; // TileTable.BELT (deposit)

    function _setTile(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// The smallest track where the CARRY loop closes: a 1-wide corridor
    /// START -> ITEM -> ROAD -> DEPOT -> FIN. The FIN tile is the BFS anchor
    /// only — inert under EVENT_COUNT (noFinish).
    function _addCarryCorridor() internal returns (uint256 id) {
        uint256 w = 7;
        uint256 h = 3;
        bytes memory t = new bytes(w * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(M_WALL);
        _setTile(t, w, 1, 1, M_START);
        _setTile(t, w, 2, 1, M_ITEM);
        _setTile(t, w, 3, 1, M_ROAD);
        _setTile(t, w, 4, 1, M_DEPOT);
        _setTile(t, w, 5, 1, M_FIN);
        id = tm.addTrack(uint8(w), uint8(h), t);
    }

    /// The carry corridor one road tile longer: a tile-distinct Trial track.
    function _addCarryCorridorLong() internal returns (uint256 id) {
        uint256 w = 8;
        uint256 h = 3;
        bytes memory t = new bytes(w * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(M_WALL);
        _setTile(t, w, 1, 1, M_START);
        _setTile(t, w, 2, 1, M_ITEM);
        _setTile(t, w, 3, 1, M_ROAD);
        _setTile(t, w, 4, 1, M_ROAD);
        _setTile(t, w, 5, 1, M_DEPOT);
        _setTile(t, w, 6, 1, M_FIN);
        id = tm.addTrack(uint8(w), uint8(h), t);
    }

    /// W5's ModeSpec shape (WorldBuilder.sol's w5Mode): EVENT_COUNT over
    /// EV_DELIVER with the carry mechanic armed at CarrySim's measured DREWARD.
    function _w5Spec() internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = MS_EV_DELIVER;
        m.carryEnabled = true;
        m.deliverReward = 40;
        m.tileClasses = hex"90a0";
    }

    /// Registers a rootable micro-delivery world running W5's ModeSpec on
    /// `rungTrack`, opens its daily, and buds+trains slot 0 for `races` races
    /// (wc.train applies the mode, so the bud trains with carry armed).
    function _makeEventWorld(uint256 rungTrack, uint32 races) internal returns (uint32 wid) {
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rungTrack;
        uint256 trial = _addCarryCorridorLong(); // tile-distinct: never a rung
        wid = wc.registerWorldMode(rungs, trial, true, 12, 100, 44, _w5Spec());
        wl.registerDaily(wid, DAILY_REWARD, true);
        wc.budFromPet(wid, 0, petId, 0x7777);
        for (uint32 done; done < races; done += 16) {
            wc.train(wid, 0, 0, 16);
        }
    }

    function test_daily_event_count_pays_on_delivery() public {
        uint32 w5 = _makeEventWorld(_addCarryCorridor(), 64);
        uint256 before = bytesTok.balanceOf(address(this));
        (bool achieved,) = wl.claimDaily(w5, 0);
        assertTrue(achieved, "trained micro-porter delivers the daily");
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD, "EVENT_COUNT daily pays on delivery");
        assertTrue(wl.dailyClaimed(wl.today(), w5, address(this)));
        // once-a-day slot holds across the mode branch too
        wl.claimDaily(w5, 0);
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD, "no second payout same day");
    }

    function test_daily_event_count_no_delivery_no_pay() public {
        // Carry armed but the rung (ROOKIE) has NO item tiles: delivers is
        // structurally 0, and under EVENT_COUNT `fin` can never substitute
        // (noFinish disarms finish tiles) -> the daily must not pay.
        uint256 rookieCopy = _addRookieCopy();
        uint32 wNo = _makeEventWorld(rookieCopy, 0);
        uint256 before = bytesTok.balanceOf(address(this));
        (bool achieved,) = wl.claimDaily(wNo, 0);
        assertFalse(achieved, "no delivery possible, daily not achieved");
        assertEq(bytesTok.balanceOf(address(this)), before, "no delivery, no BYTES");
        assertFalse(wl.dailyClaimed(wl.today(), wNo, address(this)));
    }

    function _addRookieCopy() internal returns (uint256 id) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        id = tm.addTrack(w, h, tiles);
    }

    function test_ghost_register_reverts_on_mode_world() public {
        // A wrong-scoring wagered ghost must not ship: the settle duel ranks
        // FINISH_ORDER only, so mode worlds are refused at registration.
        uint32 w5 = _makeEventWorld(_addCarryCorridor(), 0);
        vm.expectRevert(WorldLoops.ModeGhostUnsupported.selector);
        wl.registerWorldGhost(w5, 12345, true);
        assertFalse(wl.worldGhostLive(w5), "mode world wagering stays closed");
        // a plain racing world still registers fine
        wl.registerWorldGhost(w1, 12345, true);
        assertTrue(wl.worldGhostLive(w1));
    }

    // ====================================================== TREASURY HOOK
    // 2027-01-04 00:00 UTC is a Monday.
    uint256 constant MONDAY = 20822 days;

    function _treasury() internal returns (Treasury tr) {
        tr = new Treasury(IERC20(address(cdt)));
        tr.setRecorder(address(wl));
        wl.setTreasury(ITreasuryRecorder(address(tr)));
    }

    function test_treasury_setOnce_ownerOnly() public {
        Treasury tr = _treasury();
        vm.expectRevert(WorldLoops.TreasuryAlreadySet.selector);
        wl.setTreasury(ITreasuryRecorder(address(tr)));
        vm.prank(address(0xBEEF));
        vm.expectRevert(WorldLoops.NotOwner.selector);
        wl.setTreasury(ITreasuryRecorder(address(0x1)));
    }

    function test_monday_daily_enters_pot_once_per_bud() public {
        Treasury tr = _treasury();
        _raise(0, 240);
        vm.warp(MONDAY + 3 hours);
        (bool ok,) = wl.claimDaily(w1, 0);
        assertTrue(ok);
        uint32 wk = tr.weekOf(block.timestamp);
        (,,,, uint256 carId) = wc.budInfo(address(this), w1, 0);
        assertEq(tr.entryOf(wk, carId), address(this), "Monday finisher entered");
        wl.claimDaily(w1, 0); // same bud again: no double count
        (uint32 n,,) = tr.weekInfo(wk);
        assertEq(n, 1, "one entry per bud per week");
    }

    function test_nonMonday_or_dnf_daily_no_entry() public {
        Treasury tr = _treasury();
        _raise(0, 240);
        _budOnly(3);
        vm.warp(MONDAY + 1 days + 3 hours); // Tuesday
        wl.claimDaily(w1, 0);
        (uint32 n,,) = tr.weekInfo(tr.weekOf(block.timestamp));
        assertEq(n, 0, "Tuesday: no pot entry");
        vm.warp(MONDAY + 7 days + 3 hours); // next Monday, empty bud
        (bool ok,) = wl.claimDaily(w1, 3);
        if (!ok) {
            (uint32 n2,,) = tr.weekInfo(tr.weekOf(block.timestamp));
            assertEq(n2, 0, "a non-achieved daily never enters");
        }
    }

    /// W6 Farm daily: scored on the world's OWN event class (EV_HARVEST).
    function test_farm_daily_scores_harvests() public {
        uint256 field = tm.addTrack(11, 8, ContentBuilder.farmFieldTiles());
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = field;
        uint32 farm = wc.registerWorldMode(rungs, _addRookieCopy(), true, 15, 100, 30, ContentBuilder.farmMode());
        wl.registerDaily(farm, DAILY_REWARD, true);
        wc.budFromPet(farm, 0, petId, 0xFA);
        for (uint32 d; d < 400; d += 16) wc.train(farm, 0, 0, 16);
        uint256 before = bytesTok.balanceOf(address(this));
        (bool ok,) = wl.claimDaily(farm, 0);
        assertTrue(ok, "a raised farm bud harvests on its daily");
        assertEq(bytesTok.balanceOf(address(this)), before + DAILY_REWARD, "farm daily pays");
    }
}
