// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W1 STARTER-LINE SIM — research harness, not a regression test.
//
// Owner ruling 2026-09-29: "all three Genesis starter lines must be able to
// certify W1" — a player who picks the ring-ace or balanced starter must not
// be stuck at the first world. Priority: NEURAL-NET brains, measured on the
// REAL PRODUCT PATH:
//   founder (script/data/genesis-stars.json, kind 2)
//     -> Genesis.mintStarter      (a bud of the line: mutate 15, inherit 100)
//     -> WorldCampaign.budFromPet (a bud of the starter: same op)
//     -> WorldCampaign.train      (CampaignLib.trainCfg from lifetime race 0:
//                                  the eps-90 -> 15 GRR arc, NN alpha 6_250)
//     -> WorldCampaign.trial      (8 races, eps 4, DNF 100, bar <= W1 bar)
// (engine-direct: the exact cfgs the contracts build; CampaignLib pins them).
//
// PLAYER PROTOCOL (the "trial-as-you-go" player; trials are free forever):
//   attempt 1 = the frozen bud. Then the registered curriculum ROOKIE / 1J /
//   3J, each trained in 40-race blocks until it all-finishes (mean < 100,
//   cap 360/360/1200), a Trial after each rung; then the later rungs
//   round-robin in 40-race blocks with a Trial after every sweep. Stops at the
//   first certification or at MAX_ATT attempts / MAX_RACES training races.
//
// Arms: the three lines (ladder / ring / balanced) x seeds; MEM (a blank NN
// trained only on one rung) and BLIND (a blank NN) run through the same
// Trial-attempt budget as the luck controls.
//
// Output lines:
//   CK|<arm>|<seed>|<races>|<att>|<cand>|<meanX10>|<dnf of 8>
//   CERT|<arm>|<seed>|<cand>|<attempt or 0>|<races>
//   FZ|<arm>|<seed>|<track>|<meanX10>   (frozen profile)

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";

contract W1StarterLineSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    WorldCampaign wc;
    WorldBuilder.BuildResult r;
    WorldBuilder.Legacy L;
    uint256[] cands;
    string[] candName;
    uint32[] candBar;
    bool[] candDone;
    uint32 maxAtt;
    uint32 maxRaces;
    string json;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        PetNFT petNFT = new PetNFT(address(this));
        MockCDT usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        L = WorldBuilder.legacyW1(tm);
        maxAtt = uint32(vm.envOr("W1S_ATT", uint256(40)));
        maxRaces = uint32(vm.envOr("W1S_RACES", uint256(6000)));
        json = vm.readFile("script/data/genesis-stars.json");
        _cand(L.trial1, "T6", WorldBuilder.W1_TRIAL_BAR_X10);
        if (vm.envOr("W1S_T0", uint256(0)) == 1) _cand(WorldBuilder._buildLadder(tm, 7, 0x21), "T0", 700);
    }

    function _cand(uint256 id, string memory name, uint32 bar) internal {
        cands.push(id);
        candName.push(name);
        candBar.push(bar);
        candDone.push(false);
    }

    // ------------------------------------------------------------ product ops
    function _founder(string memory name, uint256 carId) internal {
        string memory root = string.concat(".", name);
        uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, kind, 1);
        engine.setNNBrainWeights(carId, words);
    }

    /// Genesis.mintStarter then WorldCampaign.budFromPet: two self-buds.
    function _productBud(uint256 line, uint256 s) internal returns (uint256 bud, uint32 walk) {
        string[3] memory names = ["ladder", "ring", "balanced"];
        uint256 founder = 0x57A00001 + line;
        if (engine.brainKind(founder) == 0) _founder(names[line], founder);
        uint256 starter = uint256(keccak256(abi.encodePacked("W1S.starter", line, s)));
        CampaignLib.bud(engine, founder, starter, uint32(uint256(keccak256(abi.encodePacked("Genesis.starter", line, s)))));
        bud = uint256(keccak256(abi.encodePacked("W1S.bud", line, s)));
        walk = uint32(uint256(keccak256(abi.encodePacked("W1S.walk", line, s))));
        CampaignLib.bud(engine, starter, bud, walk);
    }

    // ------------------------------------------------------------ racing
    function trainOn(uint256 car, uint256 trk, uint32 walk, uint32 from, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        for (uint32 i; i < n; i++) {
            engine.runRace(address(this), ids, trk, CampaignLib.trainCfg(from + i, walk, kind, m));
        }
    }

    /// 8 eval races (the Trial cfg); returns meanX10 and DNF count.
    function evalOn(uint256 car, uint256 trk, uint32 base) public returns (uint32 mx10, uint32 dnf) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        uint32 total;
        for (uint32 i; i < 8; i++) {
            uint32 seed;
            unchecked {
                seed = base + i * 977;
            }
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, CampaignLib.trialCfg(0, kind, seed, m));
            total += fin ? steps : 100;
            if (!fin) dnf++;
        }
        mx10 = total * 10 / 8;
    }

    function allFinish(uint256 car, uint256 trk) public returns (bool) {
        (uint32 m,) = this.evalOn(car, trk, 70_000);
        return m < 1000;
    }

    // ------------------------------------------------------------ protocol
    struct Run {
        string arm;
        uint256 seed;
        uint256 car;
        uint32 walk;
        uint32 races;
        uint32 att;
        uint256 open; // candidates not yet certified
    }

    /// Offline-emulator aid: the bud's packed NN words at this checkpoint.
    function _dumpW(Run memory u) internal view {
        if (vm.envOr("W1S_DUMP", uint256(0)) == 0) return;
        (, uint256[] memory w) = engine.getNNBrain(u.car);
        console2.log(
            string.concat("NNW|", u.arm, "|", vm.toString(u.seed), "|", vm.toString(u.races), "|", vm.toString(abi.encodePacked(w)))
        );
    }

    /// One Trial attempt on every still-open candidate.
    function _trial(Run memory u) internal {
        _dumpW(u);
        u.att++;
        for (uint256 c; c < cands.length; c++) {
            if (candDone[c]) continue;
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("W1S.trial", u.arm, u.seed, u.att, c))));
            (uint32 m, uint32 d) = this.evalOn(u.car, cands[c], base);
            console2.log(
                string.concat(
                    "CK|", u.arm, "|", vm.toString(u.seed), "|", vm.toString(u.races), "|", vm.toString(u.att), "|",
                    candName[c], "|", vm.toString(m), "|", vm.toString(d)
                )
            );
            if (m <= candBar[c]) {
                candDone[c] = true;
                u.open--;
                console2.log(
                    string.concat(
                        "CERT|", u.arm, "|", vm.toString(u.seed), "|", candName[c], "|", vm.toString(u.att), "|",
                        vm.toString(u.races)
                    )
                );
            }
        }
    }

    function _stop(Run memory u) internal view returns (bool) {
        return u.open == 0 || u.att >= maxAtt || u.races >= maxRaces;
    }

    function _block(Run memory u, uint256 trk) internal {
        this.trainOn(u.car, trk, u.walk, u.races, 40);
        u.races += 40;
        if (vm.envOr("W1S_DUMP", uint256(0)) == 2) _dumpW(u);
    }

    function _gated(Run memory u, uint256 trk, uint32 cap) internal {
        uint32 end = u.races + cap;
        while (u.races < end && !_stop(u)) {
            _block(u, trk);
            if (allFinish(u.car, trk)) break;
        }
    }

    function _later(uint256 i) internal view returns (uint256) {
        if (i < 6) return L.pool[i];
        return i == 6 ? L.venturiA : L.venturiB;
    }

    /// The trial-as-you-go player on the registered W1 curriculum.
    function _player(Run memory u) internal {
        for (uint256 c; c < cands.length; c++) candDone[c] = false;
        u.open = cands.length;
        _trial(u); // frozen
        if (_stop(u)) return _done(u);
        _gated(u, L.rookie, 360);
        if (!_stop(u)) _trial(u);
        _gated(u, L.t1j, 360);
        if (!_stop(u)) _trial(u);
        _gated(u, L.t3j, 1200);
        if (!_stop(u)) _trial(u);
        while (!_stop(u)) {
            for (uint256 i; i < 8 && u.races < maxRaces; i++) _block(u, _later(i));
            _trial(u);
        }
        _done(u);
    }

    function _done(Run memory u) internal view {
        for (uint256 c; c < cands.length; c++) {
            if (!candDone[c]) {
                console2.log(
                    string.concat(
                        "CERT|", u.arm, "|", vm.toString(u.seed), "|", candName[c], "|0|", vm.toString(u.races)
                    )
                );
            }
        }
    }

    function _line(uint256 line, uint256 s) internal {
        string[3] memory names = ["ladder", "ring", "balanced"];
        (uint256 car, uint32 walk) = _productBud(line, s);
        Run memory u = Run(names[line], s, car, walk, 0, 0, 0);
        _player(u);
    }

    /// Luck control: a blank NN (kind 2, as the Genesis lines) trained only on
    /// one rung (MEM) or untrained (BLIND), given the same Trial budget.
    function _control(uint256 which, uint256 s) internal {
        uint256 car = uint256(keccak256(abi.encodePacked("W1S.ctl", which, s)));
        uint32 walk = uint32(uint256(keccak256(abi.encodePacked("W1S.ctlwalk", which, s))));
        engine.setBrainKind(car, 2, walk);
        string[6] memory arms = ["BLIND", "MEM_3J", "MEM_P8J", "MEM_VA", "MEM_ROOK", "MEM_1J"];
        uint256[6] memory trks = [0, L.t3j, L.pool[2], L.venturiA, L.rookie, L.t1j];
        string memory arm = arms[which];
        uint256 line = vm.envOr("W1S_MEMLINE", uint256(9));
        if (line < 3 && which != 0) {
            // a STARTER-LINE bud (the product path) trained on one rung only
            (car, walk) = _productBud(line, 100 + s);
            string[3] memory ln = ["ladder", "ring", "balanced"];
            arm = string.concat(arm, "_", ln[line]);
        }
        Run memory u = Run(arm, s, car, walk, 0, 0, 0);
        for (uint256 c; c < cands.length; c++) candDone[c] = false;
        u.open = cands.length;
        if (which != 0) {
            uint256 trk = trks[which];
            uint32 n = uint32(vm.envOr("W1S_MEM", uint256(2400)));
            while (u.races < n) _block(u, trk);
        }
        while (!_stop(u)) _trial(u);
        _done(u);
    }

    /// Frozen profile of a product bud on every W1 rung + the trial.
    function _frozen(uint256 line, uint256 s) internal {
        string[3] memory names = ["ladder", "ring", "balanced"];
        (uint256 car,) = _productBud(line, s);
        uint256[12] memory t = [L.rookie, L.t1j, L.t3j, L.pool[0], L.pool[1], L.pool[2], L.pool[3], L.pool[4], L.pool[5], L.venturiA, L.venturiB, L.trial1];
        string memory line_ = string.concat("FZ|", names[line], "|", vm.toString(s), "|");
        for (uint256 i; i < 12; i++) {
            (uint32 m,) = this.evalOn(car, t[i], 90_000 + uint32(i));
            line_ = string.concat(line_, vm.toString(m), i == 11 ? "" : ",");
        }
        console2.log(line_);
    }

    function test_frozen() public {
        for (uint256 l; l < 3; l++) for (uint256 s; s < 3; s++) _frozen(l, s);
    }

    function _seeds(uint256 line) internal {
        uint256 s0 = vm.envOr("W1S_SEED0", uint256(0));
        uint256 n = vm.envOr("W1S_NSEED", uint256(1));
        for (uint256 s = s0; s < s0 + n; s++) {
            if (line < 3) _line(line, s);
            else _control(line - 3, s);
        }
    }

    function _rung(uint256 i) internal view returns (uint256) {
        if (i == 0) return L.rookie;
        if (i == 1) return L.t1j;
        if (i == 2) return L.t3j;
        if (i < 9) return L.pool[i - 3];
        return i == 9 ? L.venturiA : L.venturiB;
    }

    /// Exploration: product bud of line W1S_LINE trained block-by-block on the
    /// rung sequence W1S_SEQ (indices: 0 rookie 1 1J 2 3J 3-8 pool 9 vA 10 vB),
    /// repeated W1S_REP times, dumping weights after every block (offline
    /// emulator screens the dumps).
    function test_x() public {
        uint256 line = vm.envOr("W1S_LINE", uint256(1));
        uint256[] memory seq = vm.envUint("W1S_SEQ", ",");
        uint256 rep = vm.envOr("W1S_REP", uint256(1));
        uint256 s0 = vm.envOr("W1S_SEED0", uint256(0));
        uint256 n = vm.envOr("W1S_NSEED", uint256(1));
        string[4] memory names = ["ladder", "ring", "balanced", "blank"];
        for (uint256 s = s0; s < s0 + n; s++) {
            uint256 car;
            uint32 walk;
            if (line < 3) {
                (car, walk) = _productBud(line, s);
            } else {
                car = uint256(keccak256(abi.encodePacked("W1S.blank", s)));
                walk = uint32(uint256(keccak256(abi.encodePacked("W1S.blankwalk", s))));
                engine.setBrainKind(car, 2, walk);
            }
            Run memory u = Run(names[line], s, car, walk, 0, 0, 1);
            _dumpW(u);
            uint32 blk = uint32(vm.envOr("W1S_BLK", uint256(40)));
            uint32 every = uint32(vm.envOr("W1S_DUMPEVERY", uint256(40)));
            for (uint256 k; k < rep; k++) {
                for (uint256 i; i < seq.length; i++) {
                    this.trainOn(u.car, _rung(seq[i]), u.walk, u.races, blk);
                    u.races += blk;
                    if (u.races % every == 0) {
                        _dumpW(u);
                        if (vm.envOr("W1S_EV", uint256(0)) == 1) {
                            (uint32 m0,) = this.evalOn(u.car, _rung(seq[i]), 70_000);
                            (uint32 m1,) = this.evalOn(u.car, L.trial1, 70_000);
                            console2.log(string.concat("EV|", u.arm, "|", vm.toString(u.races), "|", vm.toString(m0), "|", vm.toString(m1)));
                        }
                    }
                }
            }
        }
    }

    /// Strict graduation probe (the research recipe, CurriculumSim): all 8
    /// greedy races finish.
    function strictFinish(uint256 car, uint256 trk) public returns (bool ok) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        ok = true;
        for (uint32 p; p < 8; p++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(0, kind, 70_000 + p * 977, m);
            cfg.raceEps[0] = 0;
            (, bool fin,) = engine.runRace(address(this), ids, trk, cfg);
            if (!fin) return false;
        }
    }

    function _strictGated(Run memory u, uint256 trk, uint32 cap) internal returns (bool) {
        uint32 end = u.races + cap;
        while (u.races < end && !_stop(u)) {
            _block(u, trk);
            if (this.strictFinish(u.car, trk)) return true;
        }
        return false;
    }

    /// RESEARCH-RECIPE PLAYER (neural-brain-v1 #11-#13): strict gates
    /// ROOKIE / 1J / 3J (caps 600/600/800), rebirth (a fresh bud of the same
    /// starter, new walk = re-imprint) when rookie+1J do not gate within 480
    /// races, <= W1S_LIVES lives; then the later rungs round-robin (40-race
    /// blocks) with a Trial after every LADDER block.
    function _research(uint256 line, uint256 s) internal {
        string[4] memory names = ["ladder", "ring", "balanced", "blank"];
        uint256 lives = vm.envOr("W1S_LIVES", uint256(4));
        for (uint256 c; c < cands.length; c++) candDone[c] = false;
        Run memory u = Run(names[line], s, 0, 0, 0, 0, cands.length);
        uint32 total;
        for (uint256 life; life < lives && !_stop(u); life++) {
            if (line < 3) {
                (u.car, u.walk) = _productBud(line, s * 16 + life);
            } else {
                u.car = uint256(keccak256(abi.encodePacked("W1S.blank", s, life)));
                u.walk = uint32(uint256(keccak256(abi.encodePacked("W1S.blankwalk", s, life))));
                engine.setBrainKind(u.car, 2, u.walk);
            }
            total += u.races;
            u.races = 0;
            if (life == 0) _trial(u);
            bool ok = _strictGated(u, L.rookie, 600) && u.races <= 480;
            ok = ok && _strictGated(u, L.t1j, 600) && u.races <= 480;
            console2.log(string.concat("LIFE|", u.arm, "|", vm.toString(s), "|", vm.toString(life), "|early|", ok ? "1" : "0", "|", vm.toString(u.races)));
            if (!ok) continue;
            ok = _strictGated(u, L.t3j, 800);
            console2.log(string.concat("LIFE|", u.arm, "|", vm.toString(s), "|", vm.toString(life), "|3J|", ok ? "1" : "0", "|", vm.toString(u.races)));
            if (!_stop(u)) _trial(u);
            // up to W1S_EXTRA more rounds: one more 40-race 3J block, re-Trial
            uint256 extra = vm.envOr("W1S_EXTRA", uint256(3));
            for (uint256 x; x < extra && !_stop(u); x++) {
                _block(u, L.t3j);
                _trial(u);
            }
            uint32 end = u.races + uint32(vm.envOr("W1S_POOL", uint256(0)));
            while (!_stop(u) && u.races < end) {
                for (uint256 i; i < 8 && !_stop(u); i++) {
                    _block(u, _later(i));
                    if (i < 6) _trial(u);
                }
            }
        }
        u.races += total;
        _done(u);
    }

    function test_r_ladder() public { _rseeds(0); }
    function test_r_ring() public { _rseeds(1); }
    function test_r_balanced() public { _rseeds(2); }
    function test_r_blank() public { _rseeds(3); }

    function _rseeds(uint256 line) internal {
        uint256 s0 = vm.envOr("W1S_SEED0", uint256(0));
        uint256 n = vm.envOr("W1S_NSEED", uint256(1));
        for (uint256 s = s0; s < s0 + n; s++) _research(line, s);
    }

    function test_p_ladder() public { _seeds(0); }
    function test_p_ring() public { _seeds(1); }
    function test_p_balanced() public { _seeds(2); }
    function test_c_blind() public { _seeds(3); }
    function test_c_mem3j() public { _seeds(4); }
    function test_c_memp8j() public { _seeds(5); }
    function test_c_memva() public { _seeds(6); }
    function test_c_memrook() public { _seeds(7); }
    function test_c_mem1j() public { _seeds(8); }
}
