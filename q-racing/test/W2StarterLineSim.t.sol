// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W2 STARTER-LINE SIM — research harness, not a regression test.
//
// Owner ruling 2026-09-29 #2: "fix W2 Venturi's luck hole" (one-rung venturi
// memorizers passed W2's 600 bar 40/40 on 9/10 seeds). Root cause found here:
// the registered W2 Trial (venturi salt 0x0C) is BYTE-IDENTICAL to rungs 0x0A
// and 0x0B (the venturi builder has only 2 x 3 layouts: goo-top/-bottom x start
// row 5/6/7, and 0x0A/0x0B/0x0C all draw goo-top, start row 6). The Trial was a
// trained rung under a different id.
//
// NN arms, real product path: W1-CERTIFIED buds of each Genesis line (their
// certified weights, captured by test/W1StarterLineSim.t.sol at the moment of
// W1 certification, stored in test/fixtures/w1-cert-nn.json) ->
// WorldCampaign.budFromBud (CampaignLib.bud: mutate 15, inherit 100) ->
// WorldCampaign.train on the W2 rungs (CampaignLib.trainCfg from lifetime 0)
// -> WorldCampaign.trial (8 races, eps 4, DNF 100).
//
// PLAYER (the strict-gate player of research/campaign-trials.md): per life,
// the W2 rungs in order, each trained in 40-race blocks until the strict
// probe (8/8 greedy finishes, cap W2S_CAP), then a Trial; up to W2S_EXTRA more
// rounds of one 40-race block on the LAST rung + Trial; else rebirth (a fresh
// bud of the same W1-certified parent). <= 40 Trial attempts in all.
// Controls: FROZEN (the W1-certified bud, no W2 training), MEM (a W1-certified
// bud trained on ONE W2 rung only, W2S_MEM races), BLANK_MEM (a blank NN
// trained on one rung), BLIND (blank NN).
//
// Output: CK|arm|seed|races|att|cand|mean|dnf, CERT|arm|seed|cand|att|races,
//         NNW|arm|seed|races|hex (W2S_DUMP=1).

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

contract W2StarterLineSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    WorldCampaign wc;
    WorldBuilder.BuildResult r;
    WorldBuilder.Legacy L;
    uint256[] cands;
    string[] candName;
    uint32[] candBar;
    bool[] candDone;
    uint256[] rungs;
    uint32 maxAtt;
    string json;

    struct Run {
        string arm;
        uint256 seed;
        uint256 car;
        uint32 walk;
        uint32 races;
        uint32 att;
        uint256 open;
    }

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
        maxAtt = uint32(vm.envOr("W2S_ATT", uint256(40)));
        rungs.push(L.venturiA);
        rungs.push(L.venturiB);
        rungs.push(r.venturiE);
        rungs.push(L.venturi2D);
        uint32 bar = uint32(vm.envOr("W2S_BAR", uint256(600)));
        _cand(L.trial2, "OLD", bar);
        _extraCands(bar);
    }

    /// Candidate W2 trials (research/campaign-trials.md §W2).
    function _extraCands(uint32 bar) internal {
        uint256 mask = vm.envOr("W2S_CANDS", uint256(0));
        // east-goo row mask: bit k = east inner lane row 2 + k
        if (mask & 1 != 0) _cand(WorldBuilder.buildVenturiRows(tm, 0x183, 6), "MIX", bar); // goo rows 2-3 + 9-10
        if (mask & 2 != 0) _cand(WorldBuilder.buildVenturiRows(tm, 0x1EF, 6), "BOTH", bar); // goo rows 2-5 + 7-10
        if (mask & 4 != 0) _cand(WorldBuilder.buildVenturiRows(tm, 0x000, 6), "NONE", bar); // no east goo
        if (mask & 8 != 0) _cand(WorldBuilder.buildVenturiRows(tm, 0x00F, 7), "TOP7", bar); // goo 2-5, start row 7
    }

    function _cand(uint256 id, string memory name, uint32 bar) internal {
        cands.push(id);
        candName.push(name);
        candBar.push(bar);
        candDone.push(false);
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

    function strictFinish(uint256 car, uint256 trk) public returns (bool) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        for (uint32 p; p < 8; p++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(0, kind, 70_000 + p * 977, m);
            cfg.raceEps[0] = 0;
            (, bool fin,) = engine.runRace(address(this), ids, trk, cfg);
            if (!fin) return false;
        }
        return true;
    }

    // ------------------------------------------------------------ protocol
    function _dumpW(Run memory u) internal view {
        if (vm.envOr("W2S_DUMP", uint256(0)) == 0) return;
        if (engine.brainKind(u.car) == 0) {
            // tabular: every SEEN Q row (the W1TrialGrindSim._dump format)
            uint8[6] memory fl = [0, 1, 2, 3, 4, 6];
            string memory line = string.concat("Q|", u.arm, "|", vm.toString(u.seed), "|", vm.toString(u.races), "|");
            for (uint256 k; k < 1296; k++) {
                uint32 key = uint32(fl[k % 6]) | (uint32(fl[(k / 6) % 6]) << 4) | (uint32(fl[(k / 36) % 6]) << 8)
                    | (uint32(fl[k / 216]) << 12);
                uint256 w = engine.brainStore().qWord(u.car, key);
                if (w & (1 << 32) != 0) line = string.concat(line, vm.toString(key), ":", vm.toString(w & 0xFFFFFFFF), ",");
            }
            console2.log(line);
            return;
        }
        (, uint256[] memory w) = engine.getNNBrain(u.car);
        console2.log(
            string.concat("NNW|", u.arm, "|", vm.toString(u.seed), "|", vm.toString(u.races), "|", vm.toString(abi.encodePacked(w)))
        );
    }

    function _trial(Run memory u) internal {
        _dumpW(u);
        u.att++;
        for (uint256 c; c < cands.length; c++) {
            if (candDone[c]) continue;
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("W2S.trial", u.arm, u.seed, u.att, c))));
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
                    string.concat("CERT|", u.arm, "|", vm.toString(u.seed), "|", candName[c], "|", vm.toString(u.att), "|", vm.toString(u.races))
                );
            }
        }
    }

    function _stop(Run memory u) internal view returns (bool) {
        return u.open == 0 || u.att >= maxAtt;
    }

    function _done(Run memory u) internal view {
        for (uint256 c; c < cands.length; c++) {
            if (!candDone[c]) {
                console2.log(string.concat("CERT|", u.arm, "|", vm.toString(u.seed), "|", candName[c], "|0|", vm.toString(u.races)));
            }
        }
    }

    function _reset(Run memory u) internal {
        for (uint256 c; c < cands.length; c++) candDone[c] = false;
        u.open = cands.length;
    }

    function _block(Run memory u, uint256 trk) internal {
        this.trainOn(u.car, trk, u.walk, u.races, 40);
        u.races += 40;
    }

    function _strictGated(Run memory u, uint256 trk, uint32 cap) internal returns (bool) {
        uint32 end = u.races + cap;
        while (u.races < end) {
            _block(u, trk);
            if (this.strictFinish(u.car, trk)) return true;
        }
        return false;
    }

    // ------------------------------------------------------------ parents
    /// The W1-certified parent of line `line`, index `k` in the fixture.
    function _parent(uint256 line, uint256 k) internal returns (uint256 car, bool ok) {
        string[3] memory ln = ["ladder", "ring", "balanced"];
        string memory key = string.concat(".", ln[line], "_", vm.toString(k));
        if (!vm.keyExistsJson(json, key)) return (0, false);
        string[] memory raw = vm.parseJsonStringArray(json, key);
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        car = uint256(keccak256(abi.encodePacked("W2S.parent", line, k)));
        engine.setBrainKind(car, 2, 1);
        engine.setNNBrainWeights(car, words);
        ok = true;
    }

    function _budOf(uint256 parent, uint256 line, uint256 s, uint256 life) internal returns (uint256 car, uint32 walk) {
        car = uint256(keccak256(abi.encodePacked("W2S.bud", line, s, life)));
        walk = uint32(uint256(keccak256(abi.encodePacked("W2S.walk", line, s, life))));
        CampaignLib.bud(engine, parent, car, walk);
    }

    /// The strict-gate player on the W2 rungs.
    function _player(uint256 line, uint256 s) internal {
        string[4] memory ln = ["ladder", "ring", "balanced", "tabular"];
        uint256 parent;
        bool ok = true;
        if (line == 3) {
            // TABULAR arm (createPet pets): a blank tabular parent (its W1
            // corridor/ladder states never alias the venturi ring's)
            parent = uint256(keccak256(abi.encodePacked("W2S.tabparent", s)));
            engine.setBrainKind(parent, 0, uint32(s));
        } else {
            (parent, ok) = _parent(line, s);
        }
        if (!ok) return;
        Run memory u = Run(ln[line], s, 0, 0, 0, 0, 0);
        _reset(u);
        uint32 cap = uint32(vm.envOr("W2S_CAP", uint256(600)));
        uint256 lives = vm.envOr("W2S_LIVES", uint256(9));
        uint256 extra = vm.envOr("W2S_EXTRA", uint256(3));
        uint32 total;
        for (uint256 life; life < lives && !_stop(u); life++) {
            total += u.races;
            u.races = 0;
            (u.car, u.walk) = _budOf(parent, line, s, life);
            if (life == 0) _trial(u); // the frozen bud
            if (_stop(u)) break;
            uint256 last;
            for (uint256 i; i < rungs.length; i++) {
                _strictGated(u, rungs[i], cap);
                last = rungs[i];
            }
            _trial(u);
            for (uint256 x; x < extra && !_stop(u); x++) {
                _block(u, last);
                _trial(u);
            }
        }
        u.races += total;
        _done(u);
    }

    /// Controls: which 0 BLIND (blank NN), 1..4 MEM on rung i-1 from the
    /// W1-certified parent, 5..8 BLANK_MEM on rung i-5, 9 FROZEN (the
    /// W1-certified bud, untrained in W2).
    function _control(uint256 which, uint256 line, uint256 s) internal {
        string[3] memory ln = ["ladder", "ring", "balanced"];
        string[4] memory rn = ["VA", "VB", "VE", "V2D"];
        Run memory u;
        u.seed = s;
        if (which == 0 || (which >= 5 && which <= 8)) {
            u.car = uint256(keccak256(abi.encodePacked("W2S.blank", which, s)));
            u.walk = uint32(uint256(keccak256(abi.encodePacked("W2S.blankwalk", which, s))));
            uint8 bk = uint8(vm.envOr("W2S_BLANKKIND", uint256(2)));
            engine.setBrainKind(u.car, bk, u.walk);
            u.arm = which == 0 ? "BLIND" : string.concat(bk == 0 ? "TABMEM_" : "BLANKMEM_", rn[which - 5]);
        } else {
            (uint256 parent, bool ok) = _parent(line, s);
            if (!ok) return;
            (u.car, u.walk) = _budOf(parent, line, s, 99);
            u.arm = which == 9 ? string.concat("FROZEN_", ln[line]) : string.concat("MEM_", rn[which - 1], "_", ln[line]);
        }
        _reset(u);
        if (which != 0 && which != 9) {
            uint256 trk = rungs[which >= 5 ? which - 5 : which - 1];
            uint32 n = uint32(vm.envOr("W2S_MEM", uint256(1200)));
            while (u.races < n) _block(u, trk);
        }
        while (!_stop(u)) _trial(u);
        _done(u);
    }

    function _load() internal {
        json = vm.readFile(vm.envOr("W2S_FIXTURE", string("test/fixtures/w1-cert-nn.json")));
    }

    function _pseeds(uint256 line) internal {
        _load();
        uint256 s0 = vm.envOr("W2S_SEED0", uint256(0));
        uint256 n = vm.envOr("W2S_NSEED", uint256(5));
        for (uint256 s = s0; s < s0 + n; s++) _player(line, s);
    }

    function _cseeds(uint256 which) internal {
        _load();
        uint256 s0 = vm.envOr("W2S_SEED0", uint256(0));
        uint256 n = vm.envOr("W2S_NSEED", uint256(5));
        uint256 line = vm.envOr("W2S_LINE", uint256(0));
        for (uint256 s = s0; s < s0 + n; s++) _control(which, line, s);
    }

    function test_p_ladder() public { _pseeds(0); }
    function test_p_ring() public { _pseeds(1); }
    function test_p_balanced() public { _pseeds(2); }
    function test_p_tabular() public { _pseeds(3); }
    function test_c_blind() public { _cseeds(0); }
    function test_c_blankv2d() public { _cseeds(8); }
    function test_c_memva() public { _cseeds(1); }
    function test_c_memvb() public { _cseeds(2); }
    function test_c_memve() public { _cseeds(3); }
    function test_c_memv2d() public { _cseeds(4); }
    function test_c_blankva() public { _cseeds(5); }
    function test_c_blankve() public { _cseeds(7); }
    function test_c_frozen() public { _cseeds(9); }
}
