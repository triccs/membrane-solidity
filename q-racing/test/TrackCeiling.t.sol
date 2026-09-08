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

/// Enforcement of the derived track-size ceiling (TrackManager.MAX_TRACK_CELLS).
/// Basis (script/GasProbe.s.sol): addTrack/publish is the size-dominant cost
/// (O(cells) BFS + SSTORE, ~4.4-4.6K gas/cell), crossing the 24M budget near
/// ~5,400 cells; a race
/// is ~flat ~9-14M vs size. 4096 (64x64) keeps publish (18.1M) and race (12.7M)
/// under 24M with margin. Oversized tracks are rejected in BOTH the addTrack and
/// Workshop.publish paths; the largest allowed track is accepted and a
/// worst-case race on it is asserted under 24M.
contract TrackCeilingTest is Test {
    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FINISH = 0x14;

    TrackManager tm;
    QRaceEngine engine;
    Workshop shop;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        // full Workshop wiring (mirrors WorkshopGate.t.sol)
        MockCDT cdt = new MockCDT();
        PocketGP game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        Bytes token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        PetLens lens = new PetLens(game, petNFT);
        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        engine.setGame(address(this)); // this test also drives runRace directly
        vm.warp(1_800_000_000);
    }

    /// open room (border walls, road interior), 4 corner starts, center finish.
    function _openTrack(uint8 w, uint8 h) internal pure returns (bytes memory t) {
        uint256 W = w; uint256 H = h;
        t = new bytes(W * H);
        for (uint256 y; y < H; y++)
            for (uint256 x; x < W; x++) {
                bool border = x == 0 || y == 0 || x == W - 1 || y == H - 1;
                t[y * W + x] = bytes1(border ? WALL : ROAD);
            }
        t[(H / 2) * W + (W / 2)] = bytes1(FINISH);
        t[1 * W + 1] = bytes1(START);
        t[1 * W + (W - 2)] = bytes1(START);
        t[(H - 2) * W + 1] = bytes1(START);
        t[(H - 2) * W + (W - 2)] = bytes1(START);
    }

    // ---- oversized rejected in BOTH paths --------------------------------

    function test_oversized_rejected_addTrack() public {
        // 65x65 = 4225 > 4096. All-wall tiles of the right length: the size gate
        // fires before the BFS, so the layout need not be solvable.
        bytes memory tiles = new bytes(uint256(65) * 65);
        for (uint256 i; i < tiles.length; i++) tiles[i] = bytes1(WALL);
        vm.expectRevert(abi.encodeWithSelector(TrackManager.BadTrack.selector, "track too large"));
        tm.addTrack(65, 65, tiles);
    }

    function test_oversized_rejected_publish() public {
        // publish rejects on cell count before touching tiles/BFS.
        bytes memory tiles = new bytes(uint256(65) * 65);
        vm.expectRevert(abi.encodeWithSelector(Workshop.TrackTooLarge.selector, uint256(4225), uint256(4096)));
        shop.publish(65, 65, tiles, bytes32("big"));
    }

    function test_largest_square_boundary() public {
        // 64x64 = 4096 == MAX_TRACK_CELLS is admissible (solvable open room).
        uint256 id = tm.addTrack(64, 64, _openTrack(64, 64));
        (uint8 w, uint8 h,,,,) = tm.getTrack(id);
        assertEq(uint256(w) * h, 4096);
    }

    // ---- largest allowed track: a worst-case race stays under 24M ---------

    function test_max_cells_race_under_budget() public {
        uint256 id = tm.addTrack(64, 64, _openTrack(64, 64));
        uint256 worst;
        for (uint32 sd = 1; sd <= 4; sd++) {
            uint256[] memory ids = new uint256[](4);
            for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("pet", i, sd)));
            uint8[] memory eps = new uint8[](4);
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;         // heavier path (Q-writes)
            cfg.epsPct = 50;
            cfg.raceEps = eps;
            cfg.maxTicks = 100;
            cfg.seed = sd * 7919;
            cfg.contentionMode = 1;
            cfg.duelGame = 1;
            cfg.alphaPpm = 100_000;
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, id, cfg);
            uint256 used = g0 - gasleft();
            if (used > worst) worst = used;
        }
        console2.log("64x64 worst 4-car cold-train gas", worst);
        assertLt(worst, 24_000_000, "worst-case race on the largest allowed track must be < 24M");
    }
}
