// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {OpenFieldGate} from "./OpenFieldGate.sol";

/// Minimal Workshop.publisherOf stand-in — lets each test control which trackId
/// has a creator (published) vs is base/protocol content (creatorless). Same ABI
/// as Workshop.publisherOf(uint256) -> (address, uint64, bool).
contract MockPublisher is IWorkshopPublisher {
    mapping(uint256 => address) internal a;
    mapping(uint256 => bool) internal f;
    function set(uint256 trackId, address author) external { a[trackId] = author; f[trackId] = true; }
    function publisherOf(uint256 trackId) external view returns (address, uint64, bool) {
        return (a[trackId], 0, f[trackId]);
    }
}

/// Minimal WorldRegistry.worldSpec stand-in returning just the creator (the
/// first return of the real worldSpec). Reverts on an unknown world, like the
/// real NoWorld guard.
contract MockWorldReg is IWorldRegistryView {
    mapping(uint32 => address) internal c;
    function set(uint32 worldId, address creator) external { c[worldId] = creator; }
    function worldSpec(uint32 worldId) external view returns (address) {
        require(c[worldId] != address(0), "NoWorld");
        return c[worldId];
    }
    /// WorldRegistry.worldRules: the world's pinned rules version (1 here).
    function worldRules(uint32 worldId) external view returns (uint16) {
        require(c[worldId] != address(0), "NoWorld");
        return 1;
    }
}

contract WagerEscrowTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    Bytes token;      // BYTES; this test contract is its `game` (mint + setMinter)
    MockCDT cdt;
    MockPublisher pub;
    MockWorldReg reg;
    WagerEscrow escrow;

    address constant REV = address(0xD15);
    address constant WORLD_CREATOR = address(0x3011D);
    address constant TRACK_CREATOR = address(0x74ACC);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    uint256 rung;        // ROOKIE — curriculum rung AND the race track
    uint32 w1;
    uint256 petId;
    uint256 strongCar;   // raised bud (reliable finisher)
    uint256 emptyCar;    // never-trained bud (DNF-prone)

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        token = new Bytes(address(this));
        pub = new MockPublisher();
        reg = new MockWorldReg();
        escrow = new WagerEscrow(engine, token, IWorkshopPublisher(address(pub)), IWorldRegistryView(address(reg)), new OpenFieldGate());

        engine.setCaller(address(wc), true);
        engine.setCaller(address(escrow), true);
        engine.setCaller(address(this), true);   // so a test can wipe an original brain
        token.setMinter(address(escrow), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        w1 = wc.registerWorld(rungs, tm.addTrack(pw, ph, pt), true); // trial track: distinct tiles

        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);

        // strong bud (slot 0, raised) + empty bud (slot 2)
        _raise(0, 240);
        _budOnly(2);
        strongCar = wc.budCarId(address(this), w1, 0);
        emptyCar = wc.budCarId(address(this), w1, 2);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    function _raise(uint8 slot, uint32 races) internal {
        wc.budFromPet(w1, slot, petId, uint32(0x4242 + slot));
        for (uint32 done; done < races; done += 16) wc.train(w1, slot, 0, 16);
    }

    function _budOnly(uint8 slot) internal {
        wc.budFromPet(w1, slot, petId, uint32(0x9000 + slot));
    }

    // -- content builders ----------------------------------------------------
    function _finishOrder(uint32 worldId) internal view returns (WagerEscrow.Content memory c) {
        c.trackId = rung;
        c.worldId = worldId;
        c.duelGame = 1; // Lane Blotto (2-car precedent)
        // everything else zero => FINISH_ORDER
    }

    // -- 1v1 driver ----------------------------------------------------------
    function _propose(address who, uint256 car, address opp, uint256 stake, WagerEscrow.Content memory c, bytes32 secret)
        internal
        returns (uint256 id)
    {
        vm.prank(who);
        id = escrow.propose(c, stake, opp, car, keccak256(abi.encodePacked(secret)));
    }

    function _acceptAndReveal(uint256 id, address who, uint256 car, bytes32 secretB, address proposer, bytes32 secretA)
        internal
        returns (uint64 tb)
    {
        vm.prank(who);
        escrow.accept(id, car, keccak256(abi.encodePacked(secretB)));
        (,,,,,,, tb,,) = escrow.getWager(id);
        vm.prank(proposer);
        escrow.reveal(id, secretA);
        vm.prank(who);
        escrow.reveal(id, secretB);
    }

    // ================================================== 1v1 happy path
    function test_1v1_finish_order_proposer_strong_wins() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("sa");
        bytes32 sb = keccak256("sb");

        uint256 id = _propose(alice, strongCar, bob, 50, _finishOrder(0), sa);
        assertEq(token.balanceOf(alice), 950, "stake burned at propose");
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        assertEq(token.balanceOf(bob), 950, "stake burned at accept");

        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        (,,,,WagerEscrow.Status status, bool tie, uint8 widx,,,) = escrow.getWager(id);
        assertEq(uint8(status), uint8(WagerEscrow.Status.Settled));
        assertFalse(tie);
        assertEq(widx, 0, "strong proposer (car A) wins FINISH_ORDER");
        // pot 100, creatorless content -> rake 0 (owner ruling 2026-09-27)
        assertEq(token.balanceOf(alice), 950 + 100, "winner takes the whole pot");
        assertEq(token.balanceOf(bob), 950, "loser down their stake");
        assertEq(token.balanceOf(REV), 0, "no protocol sink");
    }

    // ================================================== freeze invariant
    /// The raced brain is the frozen CLONE (the proposer's snapshotted at
    /// propose, the acceptor's at accept — 2026-10-03), not the live car.
    /// Proof: after accept we WIPE the proposer's original strong brain to
    /// empty; the clone still wins, so settle raced the snapshot, not the
    /// mutated original. This is WorldLoops' load-bearing lesson (seed hiding
    /// alone is insufficient) carried over. (Fielding authority — whose car
    /// may be fielded — is test/WagerEscrowFielding.t.sol; this suite uses the
    /// OpenFieldGate test double.)
    function test_freeze_clone_races_snapshot_not_mutated_original() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("fa");
        bytes32 sb = keccak256("fb");

        uint256 id = _propose(alice, strongCar, bob, 50, _finishOrder(0), sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);

        // clone exists and mirrors the source kind
        (,, uint256 frozenA,) = _cars(id);
        assertEq(engine.brainKind(frozenA), engine.brainKind(strongCar), "clone mirrors source kind");
        assertTrue(frozenA != strongCar, "clone is a distinct carId");

        // WIPE the live original to an empty brain — the snapshot must be immune
        engine.setBrainKind(strongCar, 0, 0xDEAD);

        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        (,,,,,, uint8 widx,,,) = escrow.getWager(id);
        assertEq(widx, 0, "frozen clone (still strong) beat empty despite the original being wiped");
    }

    function _cars(uint256 id) internal view returns (uint256 a, uint256 b, uint256 fa, uint256 fb) {
        (a, b, fa, fb) = escrow.getWagerCars(id);
    }

    // ================================================== commit-reveal flow
    function test_commit_reveal_seed_hardening() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("ca");
        bytes32 sb = keccak256("cb");

        uint256 id = _propose(alice, strongCar, bob, 20, _finishOrder(0), sa);
        vm.prank(bob);
        escrow.accept(id, emptyCar, keccak256(abi.encodePacked(sb)));
        (,,,,,,, uint64 tb,,) = escrow.getWager(id);

        // seed block is in the future and unknowable at accept
        assertGt(uint256(tb), block.number, "seed block is future");
        assertEq(blockhash(uint256(tb)), bytes32(0), "seed unknowable at accept");

        // cannot settle without both reveals
        vm.roll(uint256(tb) + 1);
        vm.expectRevert(WagerEscrow.NotRevealed.selector);
        escrow.settle(id);

        // a wrong reveal cannot pass
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.BadReveal.selector);
        escrow.reveal(id, keccak256("wrong"));

        // both reveal; settling before the seed block is impossible (roll back)
        vm.prank(alice); escrow.reveal(id, sa);
        vm.prank(bob); escrow.reveal(id, sb);

        // settle succeeds, and a second settle reverts (single settlement)
        escrow.settle(id);
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.settle(id);
    }

    function test_settle_before_seed_block_reverts() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("s1");
        bytes32 sb = keccak256("s2");
        uint256 id = _propose(alice, strongCar, bob, 20, _finishOrder(0), sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb)); // exactly at target, not past
        vm.expectRevert(WagerEscrow.SeedNotReady.selector);
        escrow.settle(id);
    }

    // ================================================== re-arm past window
    function test_rearms_past_blockhash_window() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("r1");
        bytes32 sb = keccak256("r2");
        uint256 id = _propose(alice, strongCar, bob, 20, _finishOrder(0), sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);

        vm.roll(uint256(tb) + 300);      // blockhash aged out
        assertEq(blockhash(uint256(tb)), bytes32(0), "hash aged out");
        escrow.settle(id);               // -> re-arm, not settle
        (,,,,WagerEscrow.Status st,,, uint64 tb2,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Locked), "still locked");
        assertGt(tb2, tb + 300, "re-armed to a fresh future block");

        vm.roll(uint256(tb2) + 1);
        escrow.settle(id);
        (,,,,WagerEscrow.Status st2,,,,,) = escrow.getWager(id);
        assertEq(uint8(st2), uint8(WagerEscrow.Status.Settled), "settles on re-armed block");
    }

    // ================================================== timeout / refund paths
    function test_forfeit_revealer_wins_when_opponent_never_reveals() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("fo1");
        bytes32 sb = keccak256("fo2");
        pub.set(rung, TRACK_CREATOR); // a creator side, so the forfeit takes rake
        uint256 id = _propose(alice, strongCar, bob, 50, _finishOrder(0), sa);
        vm.prank(bob);
        escrow.accept(id, emptyCar, keccak256(abi.encodePacked(sb)));
        (,,,,,,, uint64 tb,,) = escrow.getWager(id);

        // only alice reveals; bob never does
        vm.prank(alice);
        escrow.reveal(id, sa);

        vm.roll(uint256(tb) + escrow.COMMIT_TTL() + 1);
        escrow.claimForfeit(id);

        (,,,,WagerEscrow.Status st,, uint8 widx,,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
        assertEq(widx, 0, "the revealer (alice) wins by forfeit");
        assertEq(token.balanceOf(alice), 950 + 98, "forfeit pays pot minus the track half to the revealer");
        assertEq(token.balanceOf(TRACK_CREATOR), 2, "rake still taken on a forfeit (creator half only)");
        assertEq(token.balanceOf(REV), 0, "no protocol sink");
    }

    function test_void_refund_when_neither_reveals() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        bytes32 sa = keccak256("v1");
        bytes32 sb = keccak256("v2");
        uint256 id = _propose(alice, strongCar, bob, 50, _finishOrder(0), sa);
        vm.prank(bob);
        escrow.accept(id, emptyCar, keccak256(abi.encodePacked(sb)));
        (,,,,,,, uint64 tb,,) = escrow.getWager(id);

        vm.roll(uint256(tb) + escrow.COMMIT_TTL() + 1);
        escrow.claimForfeit(id);   // neither revealed -> void + refund both

        (,,,,WagerEscrow.Status st,,,,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Void));
        assertEq(token.balanceOf(alice), 1000, "stake refunded");
        assertEq(token.balanceOf(bob), 1000, "stake refunded");
        assertEq(token.balanceOf(REV), 0, "no rake on a void");
    }

    function test_cancel_open_proposal_refunds() public {
        token.mint(alice, 1000);
        uint256 id = _propose(alice, strongCar, address(0), 30, _finishOrder(0), keccak256("c"));
        assertEq(token.balanceOf(alice), 970);
        vm.prank(alice);
        escrow.cancel(id);
        assertEq(token.balanceOf(alice), 1000, "cancel refunds the proposer");
    }

    function test_expire_open_proposal_refunds() public {
        token.mint(alice, 1000);
        uint256 id = _propose(alice, strongCar, bob, 30, _finishOrder(0), keccak256("e"));
        vm.roll(block.number + escrow.PROPOSAL_TTL() + 1);
        escrow.expire(id);   // permissionless
        assertEq(token.balanceOf(alice), 1000, "expiry refunds the proposer");
    }

    // ================================================== tie rule (mode accessors)
    /// EVENT_COUNT on a plotless track: both tally 0 harvests -> tie -> stakes
    /// returned, no rake. Exercises the getLastRaceHarvest winner read.
    function test_tie_event_count_returns_stakes() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        WagerEscrow.Content memory c = _finishOrder(0);
        c.winCond = 2;            // EVENT_COUNT
        c.winEventClass = 2;      // EV_HARVEST
        c.harvestReward = 25;     // armed (required), but no plots exist -> 0 tally each
        bytes32 sa = keccak256("t1");
        bytes32 sb = keccak256("t2");
        uint256 id = _propose(alice, strongCar, bob, 40, c, sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        (,,,,WagerEscrow.Status st, bool tie,,,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
        assertTrue(tie, "equal harvest tallies -> tie");
        assertEq(token.balanceOf(alice), 1000, "tie returns the stake");
        assertEq(token.balanceOf(bob), 1000, "tie returns the stake");
        assertEq(token.balanceOf(REV), 0, "no rake on a tie");
    }

    /// ELIMINATION with two non-firing tabular brains: both survive to maxTicks
    /// -> both alive, equal hits -> tie. Exercises the getLastRaceDm winner read.
    function test_tie_elimination_both_survive_returns_stakes() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        WagerEscrow.Content memory c = _finishOrder(0);
        c.dmHp = 40;              // ELIMINATION (deathmatch)
        c.maxTicks = 60;
        bytes32 sa = keccak256("e1");
        bytes32 sb = keccak256("e2");
        uint256 id = _propose(alice, emptyCar, bob, 40, c, sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        (,,,,WagerEscrow.Status st, bool tie,,,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
        assertTrue(tie, "no eliminations, equal hits -> tie");
        assertEq(token.balanceOf(alice), 1000, "tie returns the stake");
        assertEq(token.balanceOf(bob), 1000, "tie returns the stake");
    }

    // ================================================== rake split
    function test_rake_split_both_creators() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        reg.set(5, WORLD_CREATOR);
        pub.set(rung, TRACK_CREATOR);
        WagerEscrow.Content memory c = _finishOrder(5); // worldId 5

        // snapshot resolved at propose
        bytes32 sa = keccak256("k1");
        bytes32 sb = keccak256("k2");
        uint256 id = _propose(alice, strongCar, bob, 50, c, sa);
        (address wCr, address tCr) = escrow.getWagerCreators(id);
        assertEq(wCr, WORLD_CREATOR);
        assertEq(tCr, TRACK_CREATOR);

        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        // pot 100, rake 3, split evenly: world 1, track 2 (track absorbs odd unit)
        assertEq(token.balanceOf(WORLD_CREATOR), 1, "world creator half");
        assertEq(token.balanceOf(TRACK_CREATOR), 2, "track creator half + odd unit");
        assertEq(token.balanceOf(REV), 0, "no protocol share, ever (owner ruling 2026-09-27)");
        assertEq(token.balanceOf(alice), 950 + 97, "winner still gets pot minus rake");
    }

    /// Owner ruling 2026-09-27: the rake goes ONLY to creators. A creatorless
    /// world's half is NOT taken — it stays in the pot for the winner.
    function test_rake_split_creatorless_world_half_stays_in_pot() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        pub.set(rung, TRACK_CREATOR);         // track has a creator
        WagerEscrow.Content memory c = _finishOrder(0); // worldId 0 -> creatorless world
        bytes32 sa = keccak256("m1");
        bytes32 sb = keccak256("m2");
        uint256 id = _propose(alice, strongCar, bob, 50, c, sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);

        assertEq(token.balanceOf(TRACK_CREATOR), 2, "track creator earns its half");
        assertEq(token.balanceOf(REV), 0, "no protocol sink");
        assertEq(token.balanceOf(WORLD_CREATOR), 0);
        assertEq(token.balanceOf(alice), 950 + 98, "winner keeps the untaken world half");
    }

    /// Both sides creatorless (base content) => rake 0, the whole pot pays out.
    function test_rake_split_both_creatorless_no_rake() public {
        token.mint(alice, 1000);
        token.mint(bob, 1000);
        WagerEscrow.Content memory c = _finishOrder(0); // no world, base track (unset in pub)
        bytes32 sa = keccak256("b1");
        bytes32 sb = keccak256("b2");
        uint256 id = _propose(alice, strongCar, bob, 50, c, sa);
        uint64 tb = _acceptAndReveal(id, bob, emptyCar, sb, alice, sa);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);
        assertEq(token.balanceOf(REV), 0, "no protocol sink");
        assertEq(token.balanceOf(alice), 950 + 100, "base content: rake 0, winner takes the whole pot");
    }

    // ================================================== rake bounds / admin
    function test_rake_bounds_and_owner_gate() public {
        assertEq(escrow.rakeBps(), 300);
        escrow.setRakeBps(1000);
        assertEq(escrow.rakeBps(), 1000);
        vm.expectRevert(WagerEscrow.BadRake.selector);
        escrow.setRakeBps(1001);   // > MAX_RAKE_BPS
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.NotOwner.selector);
        escrow.setRakeBps(100);
    }

    function test_content_validation() public {
        token.mint(alice, 1000);
        WagerEscrow.Content memory c = _finishOrder(0);
        c.winCond = 1;   // engine-internal, rejected
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.BadContent.selector);
        escrow.propose(c, 10, bob, strongCar, keccak256("x"));

        c.winCond = 2;   // EVENT_COUNT but harvestReward 0 -> undecidable
        c.harvestReward = 0;
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.BadContent.selector);
        escrow.propose(c, 10, bob, strongCar, keccak256("x"));

        WagerEscrow.Content memory bad = _finishOrder(0);
        bad.trackId = 9999;  // out of range
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.BadTrack.selector);
        escrow.propose(bad, 10, bob, strongCar, keccak256("x"));
    }

    // ================================================== tournament
    /// Run an n-entrant tournament, all fielding identical strong brains on
    /// creatorless content, and settle it. Returns the rake routed to REV, the
    /// total minted to entrants, and how many distinct entrants were paid.
    /// Owner ruling 2026-09-06 (research/l2-rules-as-data.md): paid places by
    /// field size — n>=7 top 3, n in 5..6 top 2, n in 2..4 winner-take-all.
    function _runTournament(uint8 n, uint256 stake)
        internal
        returns (uint256 rakeToRev, uint256 totalPaid, uint256 paidCount)
    {
        uint256 revBefore = token.balanceOf(REV);
        address[] memory es = new address[](n);
        for (uint256 i; i < n; i++) {
            es[i] = address(uint160(0xE000 + i));
            token.mint(es[i], 1000);
        }

        WagerEscrow.Content memory c = _finishOrder(0);
        uint256 tid = escrow.createTournament(c, stake, n);
        for (uint256 i; i < n; i++) {
            vm.prank(es[i]);
            escrow.enterTournament(tid, strongCar, keccak256(abi.encodePacked("t", tid, i)));
            assertEq(token.balanceOf(es[i]), 1000 - stake, "entry stake burned");
        }

        escrow.startTournament(tid);
        _settleBracket(tid);

        rakeToRev = token.balanceOf(REV) - revBefore;
        for (uint256 i; i < n; i++) {
            uint256 gain = token.balanceOf(es[i]) - (1000 - stake);
            totalPaid += gain;
            if (gain > 0) paidCount++;
        }
    }

    /// Settle a bracket round by round (permissionless settleMatch per match).
    function _settleBracket(uint256 tid) internal {
        for (uint256 guard; guard < 8; guard++) {
            (,,,, WagerEscrow.Status st, uint64 tb,,) = escrow.getTournament(tid);
            if (st != WagerEscrow.Status.Locked) return;
            vm.roll(uint256(tb) + 1);
            WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
            for (uint8 k; k < ms.length; k++) if (!ms[k].done) escrow.settleMatch(tid, k);
        }
        revert("bracket did not finish");
    }

    /// n=8 pays EXACTLY the top 3 (weights 3/2/1); 4th..8th get nothing.
    /// pot 80, creatorless content -> rake 0 (owner ruling 2026-09-27),
    /// distributable 80 -> 40 + 26 + 13 = 79, 1 unit dust unminted.
    function test_tournament_n8_pays_top3() public {
        (uint256 rake, uint256 totalPaid, uint256 paidCount) = _runTournament(8, 10);
        assertEq(rake, 0, "creatorless content takes no rake");
        assertEq(paidCount, 3, "n>=7 pays exactly top 3 (4th gets 0)");
        assertEq(totalPaid, 79, "40+26+13; 1 unit dust unminted");
    }

    /// n=6 pays the top 2 (weights 2/1). pot 60, rake 0, distributable 60 ->
    /// 40 + 20 = 60, no dust.
    function test_tournament_n6_pays_top2() public {
        (uint256 rake, uint256 totalPaid, uint256 paidCount) = _runTournament(6, 10);
        assertEq(rake, 0, "creatorless content takes no rake");
        assertEq(paidCount, 2, "n in 5..6 pays exactly top 2");
        assertEq(totalPaid, 60, "top 2 paid 40+20");
    }

    /// n=5 (odd) also pays the top 2. pot 50, rake 0, distributable 50 ->
    /// 33 + 16 = 49, 1 unit of dust unminted.
    function test_tournament_n5_pays_top2() public {
        (uint256 rake, uint256 totalPaid, uint256 paidCount) = _runTournament(5, 10);
        assertEq(rake, 0, "creatorless content takes no rake");
        assertEq(paidCount, 2, "n in 5..6 pays exactly top 2 (odd size)");
        assertEq(totalPaid, 49, "top 2 paid 33+16; 1 unit dust unminted");
    }

    /// n=4 is winner-take-all. pot 40, rake 0 -> winner 40.
    function test_tournament_n4_winner_take_all() public {
        (uint256 rake, uint256 totalPaid, uint256 paidCount) = _runTournament(4, 10);
        assertEq(rake, 0, "creatorless content takes no rake");
        assertEq(paidCount, 1, "n in 2..4 is winner-take-all");
        assertEq(totalPaid, 40, "winner takes the whole pot");
    }

    /// n=2 is winner-take-all. stake 20 -> pot 40, rake 0 -> winner 40.
    function test_tournament_n2_winner_take_all() public {
        (uint256 rake, uint256 totalPaid, uint256 paidCount) = _runTournament(2, 20);
        assertEq(rake, 0, "creatorless content takes no rake");
        assertEq(paidCount, 1, "n in 2..4 is winner-take-all");
        assertEq(totalPaid, 40, "winner takes the whole pot");
    }

    function test_tournament_cancel_refunds_all() public {
        address[2] memory es = [address(0xF1), address(0xF2)];
        for (uint256 i; i < 2; i++) token.mint(es[i], 1000);
        WagerEscrow.Content memory c = _finishOrder(0);
        uint256 tid = escrow.createTournament(c, 25, 4);
        for (uint256 i; i < 2; i++) {
            vm.prank(es[i]);
            escrow.enterTournament(tid, strongCar, keccak256(abi.encodePacked("f", i)));
        }
        escrow.cancelTournament(tid);
        for (uint256 i; i < 2; i++) assertEq(token.balanceOf(es[i]), 1000, "entry refunded on cancel");
    }

    function test_tournament_guards() public {
        WagerEscrow.Content memory c = _finishOrder(0);
        // maxEntrants bounds
        vm.expectRevert(WagerEscrow.TourFull.selector);
        escrow.createTournament(c, 10, 9);   // > MAX_ENTRANTS
        vm.expectRevert(WagerEscrow.TourFull.selector);
        escrow.createTournament(c, 10, 1);   // < MIN_ENTRANTS

        uint256 tid = escrow.createTournament(c, 10, 2);
        // start with too few entrants
        vm.expectRevert(WagerEscrow.TourNotEnough.selector);
        escrow.startTournament(tid);

        token.mint(alice, 1000);
        vm.prank(alice);
        escrow.enterTournament(tid, strongCar, keccak256("a"));
        // one wallet, one entry
        vm.prank(alice);
        vm.expectRevert(WagerEscrow.AlreadyEntered.selector);
        escrow.enterTournament(tid, strongCar, keccak256("a2"));

        token.mint(bob, 1000);
        vm.prank(bob);
        escrow.enterTournament(tid, emptyCar, keccak256("b"));
        // field full at maxEntrants 2
        token.mint(address(0xCC), 1000);
        vm.prank(address(0xCC));
        vm.expectRevert(WagerEscrow.TourFull.selector);
        escrow.enterTournament(tid, strongCar, keccak256("c"));
    }
}
