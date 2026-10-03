// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GHOST-WAGER HOUSE EDGE — research harness (sims profile), not a regression
// test. research/wager-house-edge.md.
//
// Both BYTES ghost wagers (src/WorldLoops.sol) are double-or-nothing: the
// stake S (1..dailyReward) is burned at commit, a WIN mints 2S, a LOSS mints
// nothing, so net BYTES per wager = S x (1 - 2p) and the house wins iff the
// bettors' win rate p < 50%.
//
//   test_gate_rational_certified_bettors_burn — the owner's acceptance (A1),
//     re-runnable on any ghost set: reads the measured win counts
//     (script/data/wager-rates.json, scripts/wager-rates.js on the byte-exact
//     twin) and fails if the rates are STALE (measured against other ghosts
//     than script/data/daily-ghosts.json holds) or if any world's certified
//     bettors win >= 50% of either wager (that ghost must be re-picked).
//     Re-run after a ghost re-pick:
//       node scripts/wager-rates.js <w> held   (each world)
//       python3 scripts/wager-house-edge.py --merge 'cache/wager-rates-w*-*.json'
//       node scripts/wager-parity-fixture.js
//       FOUNDRY_PROFILE=sims forge test --match-path test/WagerHouseEdgeSim.t.sol
//   test_twin_parity_on_chain — instrument check I2: every fixture wager
//     (test/fixtures/wager-parity.json: population bettor brains, held-out days,
//     pinned target hashes) replayed through the REAL WorldLoops commit / settle
//     gives the twin's outcome, and the BYTES flow is exactly double-or-nothing.
//
// Stack: the campaign worlds exactly as RegisterWorlds builds them
// (WorldBuilder.build + ContentBuilder.buildFarm + DailySpecs.registerAll), the
// shipped ghosts imported by GhostImport (daily ghost of W1-W6, trial-track
// wager ghost of the racing worlds W1-W4). Bettor buds are pinned through a
// thin IWorldCampaignView shim (budInfo -> a test-written carId; worldInfo /
// worldMode forwarded to the real WorldCampaign), because the fixture brains
// are population buds of every world, not buds raised in this test.

import {Test, Vm, console} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {DailySpecs} from "../script/DailySpecs.sol";
import {GhostImport} from "../script/GhostImport.sol";

/// budInfo answers from a test-written map; the world views are the real campaign's.
contract CampaignShim is IWorldCampaignView {
    WorldCampaign public immutable wc;
    mapping(address => mapping(uint32 => uint256)) public car;

    constructor(WorldCampaign _wc) {
        wc = _wc;
    }

    function setCar(address p, uint32 w, uint256 id) external {
        car[p][w] = id;
    }

    function budInfo(address p, uint32 w, uint8) external view returns (bool, bool, uint32, uint32, uint256) {
        uint256 id = car[p][w];
        return (id != 0, id != 0, 0, 0, id);
    }

    function worldInfo(uint32 w)
        external
        view
        returns (uint256[] memory, uint256, bool, bool, uint32, uint16, uint16)
    {
        return wc.worldInfo(w);
    }

    function worldMode(uint32 w) external view returns (WorldRegistry.ModeSpec memory) {
        return wc.worldMode(w);
    }
}

contract WagerHouseEdgeSimTest is Test {
    string constant RATES = "script/data/wager-rates.json";
    string constant FIXTURE = "test/fixtures/wager-parity.json";
    uint256 constant REWARD = 40; // any dailyReward: the payout is 2 x stake

    TrackManager tm;
    QRaceEngine engine;
    WorldCampaign wc;
    CampaignShim shim;
    WorldLoops wl;
    WorldDailyMaze dm;
    Bytes bytesTok;
    uint32[6] W;

    function setUp() public {
        vm.warp(20_700 days + 3_600);
        vm.roll(1000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        PetNFT petNFT = new PetNFT(address(this));
        MockCDT usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        shim = new CampaignShim(wc);
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(shim)), bytesTok);
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, wc, ContentBuilder.FARM_TRIAL_BAR_X10);
        W = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, f.worldId];
        for (uint256 i; i < 6; i++) assertEq(W[i], i + 1, "world ids == the twin's world indices (the daily roll is seeded by them)");
        DailySpecs.registerAll(wl, W);
        string memory json = vm.readFile(GhostImport.DATA_PATH);
        for (uint256 i = 1; i <= 6; i++) {
            wl.registerDaily(W[i - 1], REWARD, true);
            GhostImport.Ghost memory g = GhostImport.parse(vm, json, i);
            if (!g.present) continue;
            uint256 carId = GhostImport.carIdOf(GhostImport.GHOST_CAR_BASE_DEFAULT, i);
            GhostImport.importGhost(engine, wl, W[i - 1], carId, g, uint32(uint256(keccak256(abi.encodePacked("DG", i)))));
            if (i <= 4) wl.registerWorldGhost(W[i - 1], carId, true); // racing worlds: the trial-track wager ghost
        }
    }

    // ======================================================== A1: the gate
    function test_gate_rational_certified_bettors_burn() public view {
        string memory rates = vm.readFile(RATES);
        string memory ghosts = vm.readFile(GhostImport.DATA_PATH);
        uint256 fails;
        for (uint256 i = 1; i <= 6; i++) {
            string memory w = string.concat("w", vm.toString(i));
            string memory base = string.concat(".phases.held.", w, ".summary.CERT");
            if (!vm.keyExistsJson(ghosts, string.concat(".", w))) continue;
            assertTrue(vm.keyExistsJson(rates, base), string.concat("no measured rates for ", w));
            assertEq(
                vm.parseJsonString(rates, string.concat(".ghosts.", w)),
                vm.parseJsonString(ghosts, string.concat(".", w, ".source")),
                string.concat("STALE rates for ", w, ": re-run scripts/wager-rates.js on the current ghosts")
            );
            fails += _check(w, "daily", vm.parseJsonUintArray(rates, string.concat(base, ".daily")));
            if (vm.keyExistsJson(rates, string.concat(base, ".trial"))) {
                fails += _check(w, "trial", vm.parseJsonUintArray(rates, string.concat(base, ".trial")));
            }
        }
        assertEq(fails, 0, "a world's certified bettors win >= 50%: the house loses there, re-pick that ghost");
    }

    /// Certified win rate and the net burn per wager (bps of the stake).
    function _check(string memory w, string memory wager, uint256[] memory wn) internal pure returns (uint256 fail) {
        uint256 pBps = wn[0] * 10_000 / wn[1];
        int256 netBps = 10_000 - 2 * int256(pBps);
        console.log(string.concat(w, " ", wager, ": certified win rate (bps) / races"), pBps, wn[1]);
        console.log("  net BYTES burned per wager, bps of the stake:", vm.toString(netBps));
        if (2 * wn[0] >= wn[1]) {
            console.log("  FLAG: >= 50%, the house LOSES to certified bettors: re-pick the ghost");
            return 1;
        }
    }

    // ======================================================== I2: parity
    function test_twin_parity_on_chain() public {
        string memory fx = vm.readFile(FIXTURE);
        uint256 nWorlds = _len(fx, ".worlds");
        uint256 n;
        uint256 match_;
        uint256 wins;
        uint256 burned;
        uint256 minted;
        uint256 supply0 = bytesTok.totalSupply();
        uint256 seeded;
        for (uint256 wi; wi < nWorlds; wi++) {
            string memory wp = string.concat(".worlds[", vm.toString(wi), "]");
            uint32 world = uint32(vm.parseJsonUint(fx, string.concat(wp, ".world")));
            assertEq(
                vm.parseJsonString(fx, string.concat(wp, ".ghost")),
                vm.parseJsonString(vm.readFile(GhostImport.DATA_PATH), string.concat(".w", vm.toString(world), ".source")),
                "fixture ghost == shipped ghost (regenerate the fixture after a re-pick)"
            );
            uint256 nb = _len(fx, string.concat(wp, ".bettors"));
            for (uint256 bi; bi < nb; bi++) {
                string memory bp = string.concat(wp, ".bettors[", vm.toString(bi), "]");
                uint256 car = uint256(keccak256(abi.encodePacked("WagerHouseEdgeSim.bettor", world, bi)));
                engine.setBrainKind(car, uint8(vm.parseJsonUint(fx, string.concat(bp, ".kind"))), 1);
                string[] memory raw = vm.parseJsonStringArray(fx, string.concat(bp, ".words"));
                uint256[] memory words = new uint256[](raw.length);
                for (uint256 k; k < raw.length; k++) words[k] = vm.parseUint(raw[k]);
                engine.setNNBrainWeights(car, words);
                for (uint256 kind; kind < 2; kind++) {
                    string memory lp = string.concat(bp, kind == 0 ? ".daily" : ".trial");
                    uint256 nl = _len(fx, lp);
                    for (uint256 j; j < nl; j++) {
                        string memory ep = string.concat(lp, "[", vm.toString(j), "]");
                        uint256 stake = 1 + (j * 13 + bi * 7) % REWARD; // stakes across 1..R
                        // one wallet per wager (a wallet has one attempt per world per day), all on the bettor's brain
                        address player = vm.parseJsonAddress(fx, string.concat(ep, ".player"));
                        shim.setCar(player, world, car);
                        bytesTok.mint(player, stake);
                        seeded += stake;
                        bool won = _wager(
                            kind == 1,
                            player,
                            world,
                            uint32(vm.parseJsonUint(fx, string.concat(ep, ".day"))),
                            vm.parseJsonBytes32(fx, string.concat(ep, ".hash")),
                            stake
                        );
                        bool want = vm.parseJsonBool(fx, string.concat(ep, ".won"));
                        n++;
                        if (won == want) match_++;
                        else _explain(world, bi, j, kind == 1);
                        burned += stake;
                        if (won) {
                            wins++;
                            minted += 2 * stake;
                        }
                    }
                }
            }
        }
        console.log("parity: wagers / twin-matching / wins", n, match_, wins);
        assertEq(match_, n, "every on-chain wager outcome == the twin's");
        assertEq(bytesTok.totalSupply() + burned, supply0 + seeded + minted, "double-or-nothing flow reconciles with supply");
        assertEq(wl.wagerBurnedTotal(), burned);
        assertEq(wl.wagerMintedTotal(), minted);
        console.log("fixture BYTES: burned / minted", burned, minted);
    }

    /// A mismatch: the settle seed, the raced track's tile hash and the last
    /// race (rank, finished, steps) so the twin can be diffed.
    function _explain(uint32 world, uint256 bi, uint256 j, bool trial) internal view {
        console.log(trial ? "MISMATCH trial world / bettor / entry" : "MISMATCH daily world / bettor / entry", world, bi, j);
        console.log("  seed", _lastSeed);
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(_lastTrack);
        console.log("  track id / w*h / tiles hash", _lastTrack, uint256(w) * 256 + h, uint256(keccak256(tiles)));
        (,,,, uint8 rank,,, uint16[] memory steps,) = engine.getLastRace(address(this));
        console.log("  rank / steps0 / steps1", rank, steps.length > 0 ? steps[0] : 0, steps.length > 1 ? steps[1] : 0);
    }

    uint32 internal _lastSeed;
    uint256 internal _lastTrack;

    /// The length of the JSON array at `path`.
    function _len(string memory json, string memory path) internal view returns (uint256 n) {
        while (vm.keyExistsJson(json, string.concat(path, "[", vm.toString(n), "]"))) n++;
    }

    /// Commit at `day` (the bettor's fresh attempt), pin blockhash(target) = h,
    /// settle. Returns the outcome and checks the payout (2 x stake / 0).
    function _wager(bool trial, address player, uint32 world, uint32 day, bytes32 h, uint256 stake)
        internal
        returns (bool won)
    {
        vm.warp(uint256(day) * 1 days + 3_600);
        uint256 bal = bytesTok.balanceOf(player);
        vm.prank(player);
        if (trial) wl.challengeWorldGhost(world, 0, stake);
        else wl.commitDailyWager(world, 0, stake);
        (,,, uint64 tb,,,,, uint256 track) = trial ? wl.ghostCommits(player) : wl.dailyWagers(player);
        vm.roll(uint256(tb) + 1);
        vm.setBlockhash(tb, h);
        vm.recordLogs();
        (, won) = trial ? wl.settleWorldGhost(player) : wl.settleDailyWager(player);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(wl) && logs[i].topics.length == 3) {
                (,,,, uint32 seed,) = abi.decode(logs[i].data, (uint32, uint256, bool, uint256, uint32, bool));
                _lastSeed = seed;
            }
        }
        _lastTrack = track;
        assertEq(bytesTok.balanceOf(player), won ? bal + stake : bal - stake, "double-or-nothing payout");
        vm.roll(uint256(tb) + 2); // never re-read block.number across vm.roll (via_ir)
    }
}
