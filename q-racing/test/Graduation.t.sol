// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Regression coverage for the "tutor retirement" / graduation surface added to
// PocketGP (owner ruling 2026-09-03). Fast, deterministic — runs in the DEFAULT
// suite (NOT a *Sim.t.sol research harness).
//
// The surface under test:
//   - _trainOnce picks alpha by engine.brainKind(id): TABULAR_ALPHA_PPM (0) vs
//     NN_ALPHA_PPM (NN). The retired ALPHA_PPM tutor table is gone.
//   - trainBatch greedy-probes NN pets every PROBE_EVERY[tutorLvl] races; a
//     FINISHING probe sets graduated[id], emits Graduated, and stops the batch.
//   - Graduated NN pets revert PetGraduated on train/trainBatch; racing still
//     works (graduation freezes TRAINING only).
//   - resumeTraining is owner-gated and REFUSED for graduated NN pets (2026-10-02).
//   - Tabular pets never probe and never graduate.

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract GraduationTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PocketGP game;
    MockCDT cdt;
    Bytes token;
    PetNFT petNFT;
    uint256 rookieTrack;

    // keccak256("Graduated(uint256,uint32)") — the graduation event topic0.
    bytes32 constant GRADUATED_SIG = keccak256("Graduated(uint256,uint32)");

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);

        // Authorize the GAME to drive runRace (training + probes + races), and
        // authorize the TEST itself to poke engine.setBrainKind directly (the
        // brain-kind surface is engine-side and callers-gated).
        engine.setGame(address(game));
        engine.setCaller(address(this), true);

        // Free minting keeps the fixture CDT-free — createPet just mints the NFT.
        game.setPetPrice(0);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookieTrack = tm.addTrack(w, h, tiles);

        // Tier 0 = the easy rookie circuit (the graduation probe track).
        PocketGP.Tier memory t;
        t.trackId = rookieTrack;
        t.par = 0;
        t.entry = 0;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 4;
        t.rivalIds = [uint256(0x100001), 0x100002, 0x100003];
        game.setTier(0, t);
    }

    // --- helpers ---------------------------------------------------------

    /// Mint a tabular pet (default brainKind 0) owned by this test contract.
    function _mintTabular() internal returns (uint256 id) {
        id = game.createPet("Tab");
    }

    /// Mint an NN pet: mint, then flip its engine brainKind to 2 (MLP).
    function _mintNN(uint32 seed) internal returns (uint256 id) {
        id = game.createPet("Net");
        engine.setBrainKind(id, 2, seed);
    }

    /// Drive trainBatch(20) on tier 0 until the NN pet graduates. Bounded so a
    /// stubborn brain fails loudly instead of looping forever.
    function _drillUntilGraduated(uint256 id) internal returns (bool grad) {
        for (uint256 i; i < 30 && !grad; i++) {
            game.trainBatch(id, 0, 20);
            grad = game.graduated(id);
        }
    }

    // --- 1. Tabular pets never probe and never graduate ------------------

    function test_tabularNeverGraduates() public {
        uint256 id = _mintTabular();
        uint16 finishes = game.trainBatch(id, 0, 20);

        // All 20 races ran (no early stop) and the flag is untouched.
        assertEq(game.getPetByToken(id).trainRaces, 20, "all 20 races must run");
        assertFalse(game.graduated(id), "tabular pet must never graduate");
        // finishes is bounded by the batch; the point is the batch completed.
        assertLe(finishes, 20);

        // A tabular pet can keep training forever — no PetGraduated wall.
        game.trainBatch(id, 0, 20);
        assertEq(game.getPetByToken(id).trainRaces, 40, "tabular keeps training");
    }

    // --- 2. NN pets graduate and the batch stops early -------------------

    function test_nnGraduatesAndStopsBatch() public {
        uint256 id = _mintNN(0x11);

        vm.recordLogs();
        bool grad = _drillUntilGraduated(id);
        assertTrue(grad, "NN pet must graduate off the easy tier");

        // The graduating batch emitted Graduated(id, ...).
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawEvent;
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].topics.length >= 2 &&
                logs[i].topics[0] == GRADUATED_SIG &&
                uint256(logs[i].topics[1]) == id
            ) sawEvent = true;
        }
        assertTrue(sawEvent, "Graduated event must fire for the pet id");

        // Batch stopped EARLY: a graduated NN pet reverts on further training.
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.trainBatch(id, 0, 20);
    }

    // --- 3. Graduation freezes TRAINING only; racing still works ---------

    function test_graduatedTrainsRevertRacingWorks() public {
        uint256 id = _mintNN(0x22);
        assertTrue(_drillUntilGraduated(id), "precondition: pet graduates");

        // Both training entrypoints are walled off.
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.train(id, 0);
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.trainBatch(id, 0, 20);

        // But a real tier race still runs — the frozen brain competes fine.
        uint32 racesBefore = game.getPetByToken(id).races;
        game.race(id, 0, 909);
        assertEq(game.getPetByToken(id).races, racesBefore + 1, "graduated pet still races");
    }

    // --- 4. resumeTraining is owner-gated and refused for graduated NN pets -------------------

    function test_resumeTrainingRefusedForGraduatedNN() public {
        uint256 id = _mintNN(0x33);
        assertTrue(_drillUntilGraduated(id), "precondition: pet graduates");

        // A stranger cannot resume someone else's pet — reverts like every
        // other _own()-guarded entrypoint (NotOwner).
        address stranger = address(0xBAD);
        vm.prank(stranger);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.resumeTraining(id);
        assertTrue(game.graduated(id), "flag unchanged after failed resume");

        // 2026-10-02 (design audit #5): graduation is FINAL for NN brains —
        // even the owner cannot reopen the tap (budFromPet copies this brain).
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.resumeTraining(id);
        assertTrue(game.graduated(id), "still frozen");
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.train(id, 0);
    }

    // --- 5. Alpha routing smoke: both brainKinds train post-change -------

    function test_alphaRoutingSmokeBothKindsTrain() public {
        uint256 tab = _mintTabular();
        uint256 nn = _mintNN(0x44);

        // Tabular path: alpha = TABULAR_ALPHA_PPM.
        game.train(tab, 0);
        assertEq(game.getPetByToken(tab).trainRaces, 1, "tabular training race ran");

        // NN path: alpha = NN_ALPHA_PPM (one race is well below the probe cadence
        // so this cannot graduate — pure routing smoke).
        game.train(nn, 0);
        assertEq(game.getPetByToken(nn).trainRaces, 1, "NN training race ran");
        assertFalse(game.graduated(nn), "single race can't graduate");
    }
}
