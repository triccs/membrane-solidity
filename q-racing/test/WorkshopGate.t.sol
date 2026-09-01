// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {Learnability} from "../src/MazeGen.sol";
import {TrackData} from "../script/TrackData.sol";

/// RULING 3 pins. The paint-aware, action-compatibility alias metric passes
/// every measured-learnable painted track (QUADSTART family + the TrackForge
/// promotions) at the paint cap (40) while the unpainted symmetric quad
/// (SYMBARE, 0/6 convergence measured) still fails at the strict 25 cap. Plus
/// the Tier-A structural gates (par bounds, single finish, {1,2,4} starts,
/// equidistant-for-4) each revert with their own reason.
contract WorkshopGateTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Workshop shop;
    address alice = address(0xA11CE);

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
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        vm.warp(1_800_000_000);
    }

    // ---- byte-identical char builder (matches TrackForge.ch) --------------
    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11;
        else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18;
        else if (c == "F") v = 0x14;
        else if (c == "g") v = 0x12;
        else if (c == "B") v = 0x30;
        else if (c == "p") v = 0x00;
        else if (c == " ") v = 0x00;
        else revert("bad char");
    }
    function buildN(uint8 side, string[] memory r) internal pure returns (bytes memory tiles) {
        tiles = new bytes(uint256(side) * side);
        for (uint256 y; y < side; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == side, "rowlen");
            for (uint256 x; x < side; x++) tiles[y * side + x] = bytes1(ch(b[x]));
        }
    }

    /// SYMBARE — QUADSTART pinwheel with every paint tile replaced by plain
    /// road: a rotationally-symmetric UNTEXTURED quad, measured 0/6 convergence.
    /// Byte-identical to test_control_SYMBARE in TrackForge.t.sol.
    function symbare() internal pure returns (bytes memory) {
        string[] memory r = new string[](13);
        r[0]  = "#############";
        r[1]  = "#S####.####S#";
        r[2]  = "#.####.####.#";
        r[3]  = "#.####.####.#";
        r[4]  = "#.####.####.#";
        r[5]  = "#.####.####.#";
        r[6]  = "#.....F.....#";
        r[7]  = "#.####.####.#";
        r[8]  = "#.####.####.#";
        r[9]  = "#.####.####.#";
        r[10] = "#.####.####.#";
        r[11] = "#S....#....S#";
        r[12] = "#############";
        return buildN(13, r);
    }

    // ============================ (a)/(b) alias table ======================
    function test_alias_pass_fail_table() public view {
        uint8 w; uint8 h; bytes memory t;
        (w, h, t) = TrackData.QUADSTART();  uint256 aQuad   = Learnability.aliasPct(t, w, h);
        (w, h, t) = TrackData.QUADSTARTM(); uint256 aQuadM  = Learnability.aliasPct(t, w, h);
        (w, h, t) = TrackData.QMGOO();      uint256 aGoo    = Learnability.aliasPct(t, w, h);
        (w, h, t) = TrackData.QMFORK15();   uint256 aFork15 = Learnability.aliasPct(t, w, h);
        (w, h, t) = TrackData.TWINFORK();   uint256 aTwinF  = Learnability.aliasPct(t, w, h);
        bytes memory sym = symbare();       uint256 aSym    = Learnability.aliasPct(sym, 13, 13);

        console2.log("QUADSTART  aliasPct", aQuad);
        console2.log("QUADSTARTM aliasPct", aQuadM);
        console2.log("QMGOO      aliasPct", aGoo);
        console2.log("QMFORK15   aliasPct", aFork15);
        console2.log("TWINFORK   aliasPct", aTwinF);
        console2.log("SYMBARE    aliasPct", aSym);

        // (a) painted tracks (cap 40) all pass.
        (w, h, t) = TrackData.QUADSTART();  assertLe(aQuad,   Learnability.aliasCap(t), "QUADSTART");
        (w, h, t) = TrackData.QUADSTARTM(); assertLe(aQuadM,  Learnability.aliasCap(t), "QUADSTARTM");
        (w, h, t) = TrackData.QMGOO();      assertLe(aGoo,    Learnability.aliasCap(t), "QMGOO");
        (w, h, t) = TrackData.QMFORK15();   assertLe(aFork15, Learnability.aliasCap(t), "QMFORK15");
        (w, h, t) = TrackData.TWINFORK();   assertLe(aTwinF,  Learnability.aliasCap(t), "TWINFORK");
        assertEq(Learnability.aliasCap(t), 40, "painted tracks get the 40 cap");
        // (b) unpainted symmetric quad fails at the strict 25.
        assertEq(Learnability.aliasCap(sym), 25, "SYMBARE unpainted -> 25 cap");
        assertGt(aSym, 25, "SYMBARE must fail");
    }

    // ============================ publish path =============================
    function test_promoted_tracks_publish() public {
        uint8 w; uint8 h; bytes memory t;
        vm.startPrank(alice);
        (w, h, t) = TrackData.QMGOO();    shop.publish(w, h, t, "QMGOO");
        (w, h, t) = TrackData.QMFORK15(); shop.publish(w, h, t, "QMFORK15");
        (w, h, t) = TrackData.TWINFORK(); shop.publish(w, h, t, "TWINFORK");
        vm.stopPrank();
    }

    function test_gate_rejects_symbare() public {
        bytes memory t = symbare();
        uint256 a = Learnability.aliasPct(t, 13, 13);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Workshop.TooAliased.selector, a, uint256(25)));
        shop.publish(13, 13, t, "sym");
    }

    // ============================ Tier-A structural gates ==================
    // Each fixture is a single winding lane (alias-clean, so the alias gate
    // passes and the structural gate under test is the one that fires).

    /// par < 8: a short straight lane, start 3 from finish.
    function test_gate_rejects_short_par() public {
        string[] memory r = new string[](9);
        r[0]="#########"; r[1]="#########"; r[2]="#########"; r[3]="#########";
        r[4]="#SppF####"; // par 3
        r[5]="#########"; r[6]="#########"; r[7]="#########"; r[8]="#########";
        bytes memory t = buildN(9, r);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Workshop.BadPar.selector, uint256(3)));
        shop.publish(9, 9, t, "short");
    }

    /// finishCount != 1: one paint lane with a finish at BOTH ends (par 9,
    /// single start, alias-clean) -> the single-finish gate (H4) fires.
    function test_gate_rejects_double_finish() public {
        string[] memory r = _blank13();
        r[6] = "#SppppppppFF#"; // S at col1, finishes at col10/11 -> par 9, 2 finishes
        bytes memory t = buildN(13, r);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Workshop.BadFinishCount.selector, uint256(2)));
        shop.publish(13, 13, t, "dbl");
    }

    /// startCount 4 but not equidistant: the shipped ROOKIE track (4 clustered
    /// UNEQUAL starts, par 10, one finish, aliasPct 0) is the canonical H2
    /// violation and reverts StartsNotEquidistant through the publish gate.
    function test_gate_rejects_nonequidistant_quad() public {
        (uint8 w, uint8 h, bytes memory t) = TrackData.ROOKIE();
        vm.prank(alice);
        vm.expectRevert(Workshop.StartsNotEquidistant.selector);
        shop.publish(w, h, t, "quad");
    }

    function _blank13() internal pure returns (string[] memory r) {
        r = new string[](13);
        for (uint256 i; i < 13; i++) r[i] = "#############";
    }
}
