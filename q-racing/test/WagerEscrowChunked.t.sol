// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// WagerEscrow CHUNKED SETTLEMENT + REFUND TIMELINE (owner ruling 2026-09-27).
// QRaceEngine does not yet expose a resumable race (IResumableRace is the spec
// handed to the engine-split lane), so the escrow side is tested against a
// MOCK resumable that wraps the REAL engine: begin/step only book-keep ticks,
// finish runs engine.runRace with the exact begun inputs. This pins the
// escrow's state machine (Locked -> Racing -> Settled over several cranks,
// outcome identical to the single-tx settle, refund of a stalled race) — not
// the engine's chunking itself.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Bytes} from "../src/Bytes.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView, IResumableRace} from "../src/WagerEscrow.sol";
import {TrackData} from "../script/TrackData.sol";

contract NoPub {
    function publisherOf(uint256) external pure returns (address, uint64, bool) { return (address(0), 0, false); }
}

contract NoReg {
    function worldSpec(uint32) external pure returns (address) { return address(0); }
}

contract MockResumable is IResumableRace {
    QRaceEngine public immutable engine;
    struct R { address player; address owner; uint256 trackId; uint16 ticks; uint16 cap; bool done; bytes ids; bytes cfg; }
    mapping(uint256 => R) public races;
    uint256 public count;
    uint256 public steps;

    constructor(QRaceEngine e) { engine = e; }

    function beginRace(address player, uint256[] calldata carIds, uint256 trackId, QRaceEngine.RaceCfg calldata cfg)
        external returns (uint256 raceId)
    {
        raceId = ++count;
        R storage r = races[raceId];
        r.player = player;
        r.owner = msg.sender;
        r.trackId = trackId;
        r.cap = cfg.maxTicks == 0 ? 100 : cfg.maxTicks;
        r.ids = abi.encode(carIds);
        r.cfg = abi.encode(cfg);
    }

    function stepRace(uint256 raceId, uint16 maxTicks) external returns (bool) {
        R storage r = races[raceId];
        require(msg.sender == r.owner, "owner");
        steps++;
        r.ticks += maxTicks;
        if (r.ticks >= r.cap) r.done = true;
        return r.done;
    }

    function finishRace(uint256 raceId) external returns (uint8, bool, uint16) {
        R storage r = races[raceId];
        require(msg.sender == r.owner && r.done, "not done");
        uint256[] memory ids = abi.decode(r.ids, (uint256[]));
        QRaceEngine.RaceCfg memory cfg = abi.decode(r.cfg, (QRaceEngine.RaceCfg));
        return this.run(r.player, ids, r.trackId, cfg);
    }

    // runRace takes calldata args — route through an external self-call.
    function run(address p, uint256[] calldata ids, uint256 trk, QRaceEngine.RaceCfg calldata cfg)
        external returns (uint8, bool, uint16)
    {
        require(msg.sender == address(this));
        return engine.runRace(p, ids, trk, cfg);
    }
}

contract WagerEscrowChunkedTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    Bytes token;
    WagerEscrow escrow;
    MockResumable mr;
    uint256 track;

    function setUp() public {
        vm.roll(1000);
        vm.warp(1_800_000_000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        token = new Bytes(address(this));
        escrow = new WagerEscrow(engine, token, IWorkshopPublisher(address(new NoPub())), IWorldRegistryView(address(new NoReg())));
        mr = new MockResumable(engine);
        engine.setCaller(address(escrow), true);
        engine.setCaller(address(mr), true);
        engine.setCaller(address(this), true);
        token.setMinter(address(escrow), true);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.QUADSTART();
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

    function _field(uint64 refundAfter) internal returns (uint256 tid, address[4] memory es) {
        WagerEscrow.Content memory c;
        c.trackId = track;
        c.duelGame = 1;
        tid = refundAfter == 0 ? escrow.createTournament(c, 10, 4) : escrow.createTournament(c, 10, 4, refundAfter);
        for (uint256 i; i < 4; i++) {
            es[i] = address(uint160(0xAB00 + i));
            token.mint(es[i], 100);
            uint256 car = uint256(keccak256(abi.encodePacked("chunk-car", i)));
            if (i == 2) _train(car, 160); // one real racer so the order is decisive
            vm.prank(es[i]);
            escrow.enterTournament(tid, car, bytes32(i));
        }
        escrow.startTournament(tid);
    }

    function test_chunked_settles_over_many_cranks_same_outcome_as_single_tx() public {
        escrow.setResumable(mr);
        (uint256 tid, address[4] memory es) = _field(0);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        vm.setBlockhash(tb, keccak256("chunk-seed"));

        assertFalse(escrow.crankTournament(tid, 25), "begin: no ticks yet");
        (,,,, WagerEscrow.Status st,,,) = escrow.getTournament(tid);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Racing));
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.settleTournament(tid); // single-tx path refuses a racing pot
        uint256 cranks;
        vm.prank(address(0xC0FFEE)); // permissionless
        while (!escrow.crankTournament(tid, 25)) cranks++;
        assertEq(mr.steps(), 4, "100-tick race in 4 chunks of 25");
        (,,,, st,,,) = escrow.getTournament(tid);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
        uint256[4] memory chunkBal;
        for (uint256 i; i < 4; i++) chunkBal[i] = token.balanceOf(es[i]);

        // identical field settled in ONE tx on a fresh escrow + same seed
        WagerEscrow e2 = new WagerEscrow(engine, token, IWorkshopPublisher(address(new NoPub())), IWorldRegistryView(address(new NoReg())));
        engine.setCaller(address(e2), true);
        token.setMinter(address(e2), true);
        // replicate the tournament id (0) and entrants on e2
        WagerEscrow.Content memory c;
        c.trackId = track;
        c.duelGame = 1;
        uint256 t2 = e2.createTournament(c, 10, 4);
        assertEq(t2, tid, "same tournament id -> same seed + clone ids");
        for (uint256 i; i < 4; i++) {
            token.mint(es[i], 10);
            vm.prank(es[i]);
            e2.enterTournament(t2, uint256(keccak256(abi.encodePacked("chunk-car", i))), bytes32(i));
        }
        e2.startTournament(t2);
        (,,,,, uint64 tb2,,) = e2.getTournament(t2);
        vm.roll(uint256(tb2) + 1);
        vm.setBlockhash(tb2, keccak256("chunk-seed"));
        e2.settleTournament(t2);
        // winner-take-all (n=4): the same entrant wins both ways
        uint256 w1 = 9;
        uint256 w2 = 9;
        for (uint256 i; i < 4; i++) {
            if (chunkBal[i] > 90) w1 = i;
            if (token.balanceOf(es[i]) > chunkBal[i]) w2 = i;
            // the payout itself matches: chunked gain == single-tx gain
            assertEq(chunkBal[i] - 90, token.balanceOf(es[i]) - chunkBal[i], "identical payout per entrant");
        }
        assertTrue(w1 < 4, "someone won");
        assertEq(w1, w2, "chunked and single-tx settlement crown the same winner");
    }

    function test_crank_requires_resumable_and_seed() public {
        (uint256 tid,) = _field(0);
        vm.expectRevert(WagerEscrow.NoResumable.selector);
        escrow.crankTournament(tid, 10);
        escrow.setResumable(mr);
        vm.expectRevert(WagerEscrow.ResumableSet.selector);
        escrow.setResumable(mr);
        vm.expectRevert(WagerEscrow.SeedNotReady.selector);
        escrow.crankTournament(tid, 10);
    }

    function test_refund_timeline_default_7d_refunds_stalled_race() public {
        escrow.setResumable(mr);
        (uint256 tid, address[4] memory es) = _field(0);
        assertEq(escrow.tourRefundAt(tid), uint64(block.timestamp) + 7 days, "default 7 days");
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        escrow.crankTournament(tid, 10); // begin
        escrow.crankTournament(tid, 10); // one chunk, then everyone walks away
        vm.expectRevert(WagerEscrow.NotRefundable.selector);
        escrow.refundTournament(tid);
        vm.warp(block.timestamp + 7 days);
        vm.prank(address(0xD00D)); // anyone
        escrow.refundTournament(tid);
        for (uint256 i; i < 4; i++) assertEq(token.balanceOf(es[i]), 100, "full stake back, no rake");
        (,,,, WagerEscrow.Status st,,,) = escrow.getTournament(tid);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Void));
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.crankTournament(tid, 10);
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.refundTournament(tid);
    }

    function test_refund_timeline_creator_set_and_bounds() public {
        WagerEscrow.Content memory c;
        c.trackId = track;
        vm.expectRevert(WagerEscrow.BadRefundWindow.selector);
        escrow.createTournament(c, 10, 4, 1 hours);
        vm.expectRevert(WagerEscrow.BadRefundWindow.selector);
        escrow.createTournament(c, 10, 4, 91 days);
        (uint256 tid, address[4] memory es) = _field(2 days);
        assertEq(escrow.tourRefundAt(tid), uint64(block.timestamp) + 2 days);
        // Locked (never settled) -> refundable after the creator's window
        vm.warp(block.timestamp + 2 days);
        escrow.refundTournament(tid);
        for (uint256 i; i < 4; i++) assertEq(token.balanceOf(es[i]), 100);
    }

    function test_settled_tournament_not_refundable() public {
        (uint256 tid,) = _field(0);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        escrow.settleTournament(tid);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(WagerEscrow.BadState.selector);
        escrow.refundTournament(tid);
    }
}
