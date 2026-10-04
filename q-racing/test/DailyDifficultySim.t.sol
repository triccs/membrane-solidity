// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DAILIES DIFFICULTY SIM — research harness, not a regression test.
// research/dailies-difficulty.md (owner ask 2026-09-29: calibrate every campaign
// world's daily with NEURAL-NET buds raised on the product path; shared-item
// fairness on W5/W6; certified NN daily ghosts).
//
// TWO STAGES (both deterministic):
//   STAGE 1 (test_raise_<line>): the product path per Genesis founder line —
//     line (script/data/genesis-stars.json) -> starter (the Genesis.mintStarter
//     op: kind-matched bud, mutate 15) -> WorldCampaign.budFromPet into W1 ->
//     the "player" protocol (trial first; else train one 40-race block on the
//     next rung round-robin and re-trial) until certified or the budget is
//     spent; each W1-certified bud then branches (budFromBud) into W2/W5/W6 and
//     is raised the same way, and into W3/W4 untrained (kind 2 cannot jump or
//     shoot; no player-facing promote exists). UNTRAINED = the same branch-in
//     with zero world training. Every bud's NN weights are dumped as
//     "BRAIN|<tag>|<kind>|<w0>,<w1>,..." (scripts/dailies-brains.py -> JSON).
//   STAGE 2 (test_race_w<i>): loads the dumped brains (DD_BRAINS json), picks
//     the world's daily ghost on CALIBRATION days (never the measurement days)
//     unless the json fixes one, then races every arm on DD_DAYS generated daily
//     mazes SOLO and HEAD-TO-HEAD vs the ghost with the exact WorldLoops.claimDaily
//     cfg (DailyRaceLib.raceCfg, seed keccak("WL.daily", world, day, track)).
//     W5/W6 also run the shared-item mirror pairs (both car orders).
//     DD_SPEC_<i> (optional "w,h,open,goo,gooOff,boosts,crates,hurdles,items,
//     deposits,plots,maxTicks") overrides a world's DailyMazeSpec for tuning.
//
// Output lines (stage 2):
//   S|w|tag|<hex>   one byte per day: solo score (racing: steps, 0xFF = DNF;
//                   EVENT_COUNT: events)
//   G|w|tag|<hex>   4 bytes per day: mine, ghost, beat(0/1), pickups
//                   (mine<<4 | ghost; 0 on racing worlds)
//   P|w|a|b|<hex>   mirror pair, a is car 0: 4 bytes per day as G
//
// Run: FOUNDRY_PROFILE=sims forge test --match-path test/DailyDifficultySim.t.sol --match-test <t> -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailyMazeSpec} from "../src/DailyMazeSpec.sol";
import {DailyRaceLib} from "../src/DailyRaceLib.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {CurriculumLib} from "../src/CurriculumLib.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "../src/WorldRegistry.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

contract DailyDifficultySim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    MockCDT usdc;
    WorldCampaign wc;
    Bytes bytesTok;
    WorldLoops wl;
    WorldDailyMaze dm;
    WorldBuilder.BuildResult r;
    ContentBuilder.FarmResult farm;
    uint32[6] W;
    uint16[6] TICKS;

    uint32 constant DAY0 = 20_700;     // measurement days DAY0 .. DAY0+DD_DAYS-1
    uint32 constant CAL0 = 20_900;     // ghost-calibration days (disjoint)
    uint256[3] lineCar;
    string[3] LINES = ["ladder", "ring", "balanced"];

    function setUp() public {
        vm.warp(uint256(DAY0) * 1 days + 3_600);
        vm.roll(1000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        r = WorldBuilder.build(tm, wc);
        farm = ContentBuilder.buildFarm(tm, wc, r.world1Id);
        W = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, farm.worldId];
        DailySpecs.registerAll(wl, W);
        for (uint256 i; i < 6; i++) {
            string memory key = string.concat("DD_SPEC_", vm.toString(i + 1));
            string memory sv = vm.envOr(key, string(""));
            if (bytes(sv).length != 0) wl.registerDailyMaze(W[i], _parseSpec(sv));
            wl.registerDaily(W[i], 10, true);
            TICKS[i] = wl.dailyMazeSpecOf(W[i]).maxTicks;
        }
    }

    function _parseSpec(string memory sv) internal pure returns (DailyMazeSpec memory s) {
        string[] memory p = vm.split(sv, ",");
        require(p.length == 12, "DD_SPEC needs 12 fields");
        uint256[] memory v = new uint256[](12);
        for (uint256 i; i < 12; i++) v[i] = vm.parseUint(p[i]);
        s.w = uint8(v[0]); s.h = uint8(v[1]); s.openPct = uint8(v[2]); s.goo = uint8(v[3]);
        s.gooOffLine = v[4] != 0; s.boosts = uint8(v[5]); s.crates = uint8(v[6]); s.hurdles = uint8(v[7]);
        s.items = uint8(v[8]); s.deposits = uint8(v[9]); s.plots = uint8(v[10]); s.maxTicks = uint16(v[11]);
    }

    // ================================================================ STAGE 1
    function _founders() internal {
        string memory json = vm.readFile("script/data/genesis-stars.json");
        for (uint256 l; l < 3; l++) {
            string memory root = string.concat(".", LINES[l]);
            uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
            string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
            uint256[] memory words = new uint256[](raw.length);
            for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
            lineCar[l] = 0x57A00001 + l;
            engine.setBrainKind(lineCar[l], kind, 1);
            engine.setNNBrainWeights(lineCar[l], words);
        }
    }

    function _player(uint256 line) internal pure returns (address) {
        return address(uint160(0xA11CE000 + line));
    }

    /// The Genesis.mintStarter op (kind-matched bud of the line, mutate 15,
    /// inherit 100) onto a PetNFT pet owned by `p`.
    function _starter(uint256 line, address p, uint256 k) internal returns (uint256 petId) {
        petId = petNFT.mint(p);
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked("Genesis.starter", p, petId, line))));
        engine.setBrainKind(petId, engine.brainKind(lineCar[line]), seed);
        engine.breedBrains(lineCar[line], lineCar[line], petId, seed, 15, 100);
        k;
    }

    function _nRungs(uint32 wid) internal view returns (uint256) {
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(wid);
        return rungs.length;
    }

    /// The player protocol: trial (x `tpc`) first — trials are free — else train
    /// one 40-race block on the next rung (round-robin) and re-trial, until
    /// certified or `budget` training races are spent. Caller is pranking `p`.
    struct RaiseRes {
        bool cert;
        uint32 races;
        uint32 mean;
        uint32 trials;
    }

    function _raise(uint32 wid, uint8 slot, uint32 budget, uint256 tpc) internal returns (RaiseRes memory rr) {
        (WorldCampaign.Gate memory g,,,,,) = wc.gateInfo(wid);
        if (g.probeRaces != 0) return _raiseGated(wid, slot, budget);
        uint256 nr = _nRungs(wid);
        while (true) {
            for (uint256 t; t < tpc; t++) {
                (uint32 m, bool c) = wc.trial(wid, slot);
                rr.trials++;
                rr.mean = m;
                if (c) { rr.cert = true; return rr; }
            }
            if (rr.races >= budget) return rr;
            uint256 rung = (rr.races / 40) % nr;
            wc.train(wid, slot, rung, 16);
            wc.train(wid, slot, rung, 16);
            wc.train(wid, slot, rung, 8);
            rr.races += 40;
        }
    }

    /// A PROBE-GATED world (W1-W4 after the 2026-09-30 curriculum): the
    /// documented player protocol (test/CampaignPathSim.t.sol) — per rung in
    /// order train(16) then probe() until the probe graduates it (a rung that
    /// eats `budget` races fails the bud: no rebirth here), then up to 5 Trials.
    function _raiseGated(uint32 wid, uint8 slot, uint32 budget) internal returns (RaiseRes memory rr) {
        uint256 nr = _nRungs(wid);
        for (uint256 rung; rung < nr; rung++) {
            uint32 spent;
            while (true) {
                (uint64 grad,,) = wc.rungState(_pranked, wid, slot);
                if ((grad >> rung) & 1 == 1) break;
                if (spent >= budget) return rr;
                wc.train(wid, slot, rung, 16);
                spent += 16;
                rr.races += 16;
                wc.probe(wid, slot, rung);
            }
        }
        for (uint256 a; a < 5; a++) {
            (uint32 m, bool c) = wc.trial(wid, slot);
            rr.trials++;
            rr.mean = m;
            if (c) { rr.cert = true; return rr; }
        }
    }

    address _pranked;

    function _dump(string memory tag, uint256 carId) internal view {
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(carId);
        string memory s = string.concat("BRAIN|", tag, "|", vm.toString(kind), "|");
        for (uint256 i; i < words.length; i++) {
            s = string.concat(s, vm.toString(words[i]), i + 1 < words.length ? "," : "");
        }
        console2.log(s);
    }

    function _logRaise(string memory tag, RaiseRes memory rr) internal pure {
        console2.log(
            string.concat(
                "RAISE|", tag, "|cert|", rr.cert ? "1" : "0", "|races|", vm.toString(rr.races), "|mean|",
                vm.toString(rr.mean), "|trials|", vm.toString(rr.trials)
            )
        );
    }

    /// Branch W1-certified bud (W1, k) into world index `wi` slot k (raised) and
    /// slot 4+k (untrained).
    function _branch(uint256 line, address p, uint256 k, uint256 wi, uint32 budget, bool raise) internal {
        string memory base = string.concat(".", LINES[line], ".", vm.toString(k));
        uint8 s = uint8(k);
        uint32 sd = uint32(uint256(keccak256(abi.encodePacked("dd.branch", line, k, wi))));
        vm.startPrank(p);
        wc.budFromBud(W[wi], s + 4, W[0], s, sd + 1);
        vm.stopPrank();
        _dump(string.concat("W", vm.toString(wi + 1), ".UNTR", base), wc.budCarId(p, W[wi], s + 4));
        if (!raise) return;
        vm.startPrank(p);
        wc.budFromBud(W[wi], s, W[0], s, sd);
        RaiseRes memory rr = _raise(W[wi], s, budget, 3);
        vm.stopPrank();
        string memory tag = string.concat("W", vm.toString(wi + 1), rr.cert ? ".CERT" : ".FAIL", base);
        _logRaise(tag, rr);
        _dump(tag, wc.budCarId(p, W[wi], s));
    }

    function _raiseLine(uint256 line) internal {
        _founders();
        address p = _player(line);
        _pranked = p;
        usdc.mint(p, 1e30);
        vm.prank(p);
        usdc.approve(address(wc), type(uint256).max);
        uint256 K = vm.envOr("DD_K", uint256(4));
        uint32 b1 = uint32(vm.envOr("DD_B1", uint256(1600)));
        uint32 b2 = uint32(vm.envOr("DD_B2", uint256(1600)));
        uint32 b5 = uint32(vm.envOr("DD_B5", uint256(2400)));
        uint32 b6 = uint32(vm.envOr("DD_B6", uint256(1600)));
        for (uint256 k; k < K; k++) {
            uint256 pet = _starter(line, p, k);
            string memory base = string.concat(".", LINES[line], ".", vm.toString(k));
            uint32 sd = uint32(uint256(keccak256(abi.encodePacked("dd.w1", line, k))));
            vm.startPrank(p);
            wc.budFromPet(W[0], uint8(k + 4), pet, sd + 1); // W1 UNTRAINED twin
            wc.budFromPet(W[0], uint8(k), pet, sd);
            vm.stopPrank();
            _dump(string.concat("W1.UNTR", base), wc.budCarId(p, W[0], uint8(k + 4)));
            vm.startPrank(p);
            RaiseRes memory rr = _raise(W[0], uint8(k), b1, 3);
            vm.stopPrank();
            string memory tag = string.concat(rr.cert ? "W1.CERT" : "W1.FAIL", base);
            _logRaise(tag, rr);
            _dump(tag, wc.budCarId(p, W[0], uint8(k)));
            if (!rr.cert) continue;
            _branch(line, p, k, 1, b2, true);
            _branch(line, p, k, 2, uint32(vm.envOr("DD_B3", uint256(800))), true); // W3: kind-3 promotion + JUMP head (2026-09-30 learner fix)
            _branch(line, p, k, 3, uint32(vm.envOr("DD_B4", uint256(800))), true); // W4: kind-3 promotion + fire heads
            _branch(line, p, k, 4, b5, true);
            _branch(line, p, k, 5, b6, true);
        }
    }

    function test_raise_ladder() public { _raiseLine(0); }
    function test_raise_ring() public { _raiseLine(1); }
    function test_raise_balanced() public { _raiseLine(2); }

    // ================================================================ STAGE 2
    string json;
    uint256 nDays;

    function _load(string memory tag, uint256 carId) internal returns (bool) {
        string memory root = string.concat(".brains[\"", tag, "\"]");
        if (!vm.keyExistsJson(json, root)) return false;
        uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, kind, 1);
        engine.setNNBrainWeights(carId, words);
        return true;
    }

    function _carOf(string memory tag) internal pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("dd.car", tag)));
    }

    function _maze(uint256 wi, uint32 day) internal returns (uint256 track) {
        vm.warp(uint256(day) * 1 days + 3_600);
        (bool ok, uint256 t) = wl.rollDaily(W[wi]);
        require(ok, "maze roll failed");
        return t;
    }

    // ------------------------------------------------ family-draw daily (alt)
    // famMode "" = the registered daily maze; else a FRESH draw of the world's
    // own track family per day (the tuning alternative, research memo §2):
    //   LADDER  WorldBuilder._buildLadder(nJ 6..8, day salt)      (W1 rungs' family)
    //   LEAD    WorldBuilder.buildLeadLadder(nJ 6..8, salt, 4)    (W1 Trial's family)
    //   VENTURI WorldBuilder._buildVenturi(day salt)              (W2 family)
    string famMode;
    mapping(uint32 => uint256) famTrack;

    function _famSalt(uint32 day) internal pure returns (uint8 salt) {
        for (uint256 a;; a++) {
            salt = uint8(uint256(keccak256(abi.encodePacked("dd.fam", day, a))));
            // never a registered W1/W2 rung or trial salt
            bool used = salt == 0xA1 || salt == 0xB2 || salt == 0x0A || salt == 0x0B || salt == 0x0E
                || salt == 0x2D || salt == 0x0C || salt == 0x21;
            for (uint256 i; i < 6; i++) if (salt == 0x60 + i * 7) used = true;
            if (!used) return salt;
        }
    }

    function _track(uint256 wi, uint32 day) internal returns (uint256) {
        if (bytes(famMode).length == 0) return _maze(wi, day);
        if (famTrack[day] != 0) return famTrack[day] - 1;
        uint8 salt = _famSalt(day);
        uint8 nJ = uint8(6 + day % 3);
        bytes32 f = keccak256(bytes(famMode));
        uint256 t;
        if (f == keccak256("LADDER")) t = WorldBuilder._buildLadder(tm, nJ, salt);
        else if (f == keccak256("LEAD")) t = WorldBuilder.buildLeadLadder(tm, nJ, salt, 4);
        else if (f == keccak256("VENTURI")) t = WorldBuilder._buildVenturi(tm, salt);
        else revert("famMode");
        famTrack[day] = t + 1;
        return t;
    }

    /// DD_FAM (LADDER | LEAD | VENTURI) raced under world DD_FAM_W's mode and
    /// arms, label "W<i>" + at-sign + family.
    function test_family() public {
        json = vm.readFile(vm.envOr("DD_BRAINS", string("cache/dd-brains.json")));
        nDays = vm.envOr("DD_DAYS", uint256(20));
        famMode = vm.envString("DD_FAM");
        uint256 wi = vm.envUint("DD_FAM_W") - 1;
        TICKS[wi] = 0; // engine default 100 (the rung/trial budget)
        _raceWorldAt(wi, DAY0, CAL0, string.concat("W", vm.toString(wi + 1), "@", famMode), false);
    }

    struct Out {
        uint8 mine;
        uint8 other;
        bool beat;
        uint8 pk;
    }

    /// One daily race exactly as WorldLoops.claimDaily runs it (a = car 0).
    function _race(uint256 wi, uint32 day, uint256 track, uint256 a, uint256 b) internal returns (Out memory o) {
        uint256[] memory ids = new uint256[](b == 0 ? 1 : 2);
        ids[0] = a;
        if (b != 0) ids[1] = b;
        WorldRegistry.ModeSpec memory m = wc.worldMode(W[wi]);
        bool anyNN = engine.brainKind(a) != 0 || (b != 0 && engine.brainKind(b) != 0);
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked("WL.daily", W[wi], day, track))));
        QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, TICKS[wi], b != 0, anyNN, m);
        (uint8 rank, bool fin,) = CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, track, cfg);
        bool achieved;
        (achieved, o.beat) = DailyRaceLib.score(engine, address(this), m, rank, fin, b != 0);
        if (m.winCondition == MS_WIN_EVENT_COUNT) {
            o.mine = uint8(DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 0));
            o.other = uint8(DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 1));
            if (m.winEventClass == MS_EV_DELIVER) {
                (uint16[] memory pk,) = engine.getLastRaceCarry(address(this));
                uint256 p0 = pk.length > 0 ? pk[0] : 0;
                uint256 p1 = pk.length > 1 ? pk[1] : 0;
                o.pk = uint8((p0 > 15 ? 15 : p0) << 4 | (p1 > 15 ? 15 : p1));
            }
        } else {
            (,,,,,,, uint16[] memory steps, bytes memory ff) = engine.getLastRace(address(this));
            o.mine = uint8(ff[0]) != 0 ? uint8(steps[0] > 254 ? 254 : steps[0]) : 255;
            if (b != 0) o.other = uint8(ff[1]) != 0 ? uint8(steps[1] > 254 ? 254 : steps[1]) : 255;
        }
    }

    /// Solo strength on `n` days from `d0`: racing -> finishes*1000 - mean
    /// steps; EVENT_COUNT -> total events.
    function _soloScore(uint256 wi, uint256 car, uint32 d0, uint256 n) internal returns (uint256 sc) {
        bool ev = wc.worldMode(W[wi]).winCondition == MS_WIN_EVENT_COUNT;
        uint256 fins;
        uint256 stepsSum;
        for (uint256 i; i < n; i++) {
            uint32 d = d0 + uint32(i);
            Out memory o = _race(wi, d, _track(wi, d), car, 0);
            if (ev) sc += o.mine;
            else if (o.mine != 255) { fins++; stepsSum += o.mine; }
        }
        if (!ev) sc = fins * 1000 + (fins == 0 ? 0 : 999 - stepsSum / fins);
    }

    function _raceWorld(uint256 wi) internal {
        json = vm.readFile(vm.envOr("DD_BRAINS", string("cache/dd-brains.json")));
        nDays = vm.envOr("DD_DAYS", uint256(20));
        _raceWorldAt(wi, DAY0, CAL0, string.concat("W", vm.toString(wi + 1)), true);
    }

    /// Race every arm of world `wi` on days d0.. (ghost picked on days c0..);
    /// output lines are keyed by `wk` (the world label, or a sweep label).
    function _raceWorldAt(uint256 wi, uint32 d0, uint32 c0, string memory wk, bool doPairs) internal {
        string memory armKey = string.concat("W", vm.toString(wi + 1));
        string[] memory tags = vm.parseJsonStringArray(json, string.concat(".arms.", armKey));
        // ghost: fixed by the json, else the best certified candidate on calibration days
        uint256 ghost = uint256(keccak256(abi.encodePacked("dd.ghost", wi)));
        string memory gtag = vm.envOr(string.concat("DD_GHOST_", vm.toString(wi + 1)), string(""));
        if (bytes(gtag).length == 0) {
            string[] memory cands = vm.parseJsonStringArray(json, string.concat(".ghostCands.", armKey));
            uint256 best;
            for (uint256 i; i < cands.length; i++) {
                uint256 c = _carOf(cands[i]);
                require(_load(cands[i], c), "cand");
                uint256 sc = _soloScore(wi, c, c0, vm.envOr("DD_CAL", uint256(10)));
                console2.log(string.concat("GCAND|", wk, "|", cands[i], "|", vm.toString(sc)));
                if (sc > best || bytes(gtag).length == 0) { best = sc; gtag = cands[i]; }
            }
        }
        require(_load(gtag, ghost), "ghost brain");
        console2.log(string.concat("GHOST|", wk, "|", gtag));
        // per-day tracks
        uint256[] memory trk = new uint256[](nDays);
        for (uint256 d; d < nDays; d++) trk[d] = _track(wi, d0 + uint32(d));
        for (uint256 i; i < tags.length; i++) {
            uint256 car = _carOf(tags[i]);
            if (!_load(tags[i], car)) {
                // BLANK.<k>: a random-init kind-2 brain
                engine.setBrainKind(car, 2, uint32(uint256(keccak256(bytes(tags[i])))));
            }
            bytes memory s = new bytes(nDays);
            bytes memory g = new bytes(nDays * 4);
            for (uint256 d; d < nDays; d++) {
                uint32 day = d0 + uint32(d);
                vm.warp(uint256(day) * 1 days + 3_600);
                Out memory o = _race(wi, day, trk[d], car, 0);
                s[d] = bytes1(o.mine);
                o = _race(wi, day, trk[d], car, ghost);
                g[d * 4] = bytes1(o.mine);
                g[d * 4 + 1] = bytes1(o.other);
                g[d * 4 + 2] = bytes1(o.beat ? 1 : 0);
                g[d * 4 + 3] = bytes1(o.pk);
            }
            console2.log(string.concat("S|", wk, "|", tags[i], "|", vm.toString(s)));
            console2.log(string.concat("G|", wk, "|", tags[i], "|", vm.toString(g)));
        }
        // mirror pairs (shared-item fairness): both car orders
        string memory pk = string.concat(".pairs.", armKey);
        if (!doPairs || !vm.keyExistsJson(json, pk)) return;
        string[] memory pairs = vm.parseJsonStringArray(json, pk);
        for (uint256 i; i + 1 < pairs.length; i += 2) {
            _pair(wi, trk, d0, wk, pairs[i], pairs[i + 1]);
            _pair(wi, trk, d0, wk, pairs[i + 1], pairs[i]);
        }
    }

    function _pair(uint256 wi, uint256[] memory trk, uint32 d0, string memory wk, string memory ta, string memory tb)
        internal
    {
        uint256 a = _carOf(ta);
        uint256 b = _carOf(tb);
        if (!_load(ta, a)) engine.setBrainKind(a, 2, uint32(uint256(keccak256(bytes(ta)))));
        if (!_load(tb, b)) engine.setBrainKind(b, 2, uint32(uint256(keccak256(bytes(tb)))));
        bytes memory g = new bytes(nDays * 4);
        for (uint256 d; d < nDays; d++) {
            uint32 day = d0 + uint32(d);
            vm.warp(uint256(day) * 1 days + 3_600);
            Out memory o = _race(wi, day, trk[d], a, b);
            g[d * 4] = bytes1(o.mine);
            g[d * 4 + 1] = bytes1(o.other);
            g[d * 4 + 2] = bytes1(o.beat ? 1 : 0);
            g[d * 4 + 3] = bytes1(o.pk);
        }
        console2.log(string.concat("P|", wk, "|", ta, "|", tb, "|", vm.toString(g)));
    }

    /// TUNING SWEEP: DD_SWEEP_W = world index (1..6); DD_SWEEP = ";"-separated
    /// specs (DD_SPEC format). Spec k races on its own fresh days
    /// (DAY0 + 1000*(k+1) ..) with its own ghost pick (CAL0 + 1000*(k+1) ..);
    /// output world label "W<i>#<k>". DD_SWEEP_PAIRS=1 adds the mirror pairs.
    function test_sweep() public {
        json = vm.readFile(vm.envOr("DD_BRAINS", string("cache/dd-brains.json")));
        nDays = vm.envOr("DD_DAYS", uint256(20));
        uint256 wi = vm.envUint("DD_SWEEP_W") - 1;
        string[] memory specs = vm.split(vm.envString("DD_SWEEP"), ";");
        bool pairs = vm.envOr("DD_SWEEP_PAIRS", uint256(0)) != 0;
        for (uint256 k; k < specs.length; k++) {
            DailyMazeSpec memory sp = _parseSpec(specs[k]);
            wl.registerDailyMaze(W[wi], sp);
            TICKS[wi] = sp.maxTicks;
            string memory lbl = string.concat("W", vm.toString(wi + 1), "#", vm.toString(k));
            console2.log(string.concat("SPEC|", lbl, "|", specs[k]));
            _raceWorldAt(wi, DAY0 + uint32(1000 * (k + 1)), CAL0 + uint32(1000 * (k + 1)), lbl, pairs);
        }
    }

    // ============================================== SHARED-ITEM FAIRNESS
    // The daily mazes give no scoring population on W5/W6 (§1), so the sharing
    // question is measured where buds DO score: the world's own never-trained
    // TRIAL track (fixed geometry), raced with the exact daily cfg
    // (DailyRaceLib.raceCfg: contact on, Lane Blotto, eps 4 car 0 / eps 3 car 1,
    // the world's mode, the daily tick budget) over DD_DAYS seeds, both car
    // orders. Solo baselines use the same seeds.
    //   W6: the NN population from stage 1 (W6.CERT / W6.UNTR / BLANK).
    //   W5: NN cannot score (stage 1: 0 of 7 certify), so a TABULAR reference
    //       population raised engine-direct on the W5 rungs (R0 300 / R1 1100 /
    //       R2 1100, CampaignLib.trainCfg + the W5 ModeSpec — the W5DeliverySim
    //       INTENDED split) from blank tabular brains; UNTR = blank tabular.
    // Output: F|w|tag|solo hex (1 B/seed)   P|w|a|b|hex (4 B/seed, as G)
    function _fairTrack(uint256 wi) internal view returns (uint256) {
        (, uint256 trialTrack,,,,,) = wc.worldInfo(W[wi]);
        return trialTrack;
    }

    function _fairSolo(uint256 wi, uint256 trk, string memory tag, uint256 car) internal {
        bytes memory s = new bytes(nDays);
        for (uint256 d; d < nDays; d++) s[d] = bytes1(_race(wi, DAY0 + uint32(d), trk, car, 0).mine);
        console2.log(string.concat("F|W", vm.toString(wi + 1), "|", tag, "|", vm.toString(s)));
    }

    function _fairPair(uint256 wi, uint256 trk, string memory ta, uint256 a, string memory tb, uint256 b) internal {
        for (uint256 o; o < 2; o++) {
            (uint256 x, uint256 y) = o == 0 ? (a, b) : (b, a);
            bytes memory g = new bytes(nDays * 4);
            for (uint256 d; d < nDays; d++) {
                Out memory r0 = _race(wi, DAY0 + uint32(d), trk, x, y);
                g[d * 4] = bytes1(r0.mine);
                g[d * 4 + 1] = bytes1(r0.other);
                g[d * 4 + 2] = bytes1(r0.beat ? 1 : 0);
                g[d * 4 + 3] = bytes1(r0.pk);
            }
            console2.log(string.concat(
                "P|W", vm.toString(wi + 1), "|", o == 0 ? ta : tb, "|", o == 0 ? tb : ta, "|", vm.toString(g)
            ));
        }
    }

    function test_fair_w6() public { _fairNN(5); }
    /// 2026-09-30: W5 with the NN population (the sensor fix makes NN buds
    /// deliver) under PER-CAR items.
    function test_fair_w5nn() public { _fairNN(4); }

    function _fairNN(uint256 wi) internal {
        json = vm.readFile(vm.envOr("DD_BRAINS", string("cache/dd-brains.json")));
        nDays = vm.envOr("DD_DAYS", uint256(20));
        uint256 trk = _fairTrack(wi);
        string memory wk = string.concat("W", vm.toString(wi + 1));
        string[] memory tags = vm.parseJsonStringArray(json, string.concat(".arms.", wk));
        uint256[] memory cars = new uint256[](tags.length);
        for (uint256 i; i < tags.length; i++) {
            cars[i] = _carOf(tags[i]);
            if (!_load(tags[i], cars[i])) engine.setBrainKind(cars[i], 2, uint32(uint256(keccak256(bytes(tags[i])))));
            _fairSolo(wi, trk, tags[i], cars[i]);
        }
        // every certified pair, and each certified vs every untrained / blank
        for (uint256 i; i < tags.length; i++) {
            if (!_isClass(tags[i], string.concat(wk, ".CERT."))) continue;
            // SELF mirror: the same brain as both cars (exactly equal skill)
            if (vm.envOr("DD_SELF", uint256(1)) != 0) {
                string memory tw = string.concat(tags[i], ".twin");
                uint256 twin = _carOf(tw);
                require(_load(tags[i], twin), "twin");
                _fairPair(wi, trk, tags[i], cars[i], tw, twin);
            }
            for (uint256 j; j < tags.length; j++) {
                if (j == i) continue;
                bool cc = _isClass(tags[j], string.concat(wk, ".CERT.")) && j > i;
                bool cu = _isClass(tags[j], string.concat(wk, ".UNTR.")) || _isClass(tags[j], "BLANK.");
                if (cc || cu) _fairPair(wi, trk, tags[i], cars[i], tags[j], cars[j]);
            }
        }
    }

    function _isClass(string memory tag, string memory prefix) internal pure returns (bool) {
        bytes memory t = bytes(tag);
        bytes memory p = bytes(prefix);
        if (t.length < p.length) return false;
        for (uint256 i; i < p.length; i++) if (t[i] != p[i]) return false;
        return true;
    }

    function test_fair_w5() public {
        nDays = vm.envOr("DD_DAYS", uint256(20));
        uint256 wi = 4;
        uint256 trk = _fairTrack(wi);
        WorldRegistry.ModeSpec memory m = wc.worldMode(W[wi]);
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(W[wi]);
        uint256 K = vm.envOr("DD_K", uint256(6));
        uint256[] memory cars = new uint256[](K + 3);
        string[] memory tags = new string[](K + 3);
        uint32[3] memory split = [uint32(300), 1100, 1100];
        for (uint256 k; k < K; k++) {
            uint256 car = uint256(keccak256(abi.encodePacked("dd.tab5", k)));
            uint32 walk = uint32(uint256(keccak256(abi.encodePacked("dd.tab5.walk", k))));
            engine.setBrainKind(car, 0, walk);
            uint256[] memory ids = new uint256[](1);
            ids[0] = car;
            uint32 li;
            for (uint256 rg; rg < 3; rg++) {
                for (uint32 n; n < split[rg]; n++) {
                    engine.runRace(address(this), ids, rungs[rg], CampaignLib.trainCfg(li++, walk, 0, m));
                }
            }
            // trial-equivalent score (8 races, the WorldCampaign trial cfg)
            uint32 tot;
            for (uint32 t; t < 8; t++) {
                engine.runRace(address(this), ids, trk, CampaignLib.trialCfg(44, 0, walk + t * 977, m));
                tot += DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 0);
            }
            cars[k] = car;
            tags[k] = string.concat(tot * 10 / 8 >= 12 ? "TAB.CERT." : "TAB.FAIL.", vm.toString(k));
            console2.log(string.concat("TAB5|", tags[k], "|trialX10|", vm.toString(tot * 10 / 8)));
        }
        for (uint256 u; u < 3; u++) {
            cars[K + u] = uint256(keccak256(abi.encodePacked("dd.tab5.untr", u)));
            engine.setBrainKind(cars[K + u], 0, uint32(u + 1));
            tags[K + u] = string.concat("TAB.UNTR.", vm.toString(u));
        }
        for (uint256 i; i < cars.length; i++) _fairSolo(wi, trk, tags[i], cars[i]);
        for (uint256 i; i < K; i++) {
            for (uint256 j = i + 1; j < cars.length; j++) _fairPair(wi, trk, tags[i], cars[i], tags[j], cars[j]);
        }
        // the same populations on the registered DAILY MAZES (shared items there)
        for (uint256 i; i < K; i++) {
            for (uint256 j = i + 1; j < cars.length; j++) {
                bytes memory g = new bytes(nDays * 4);
                for (uint256 d; d < nDays; d++) {
                    uint32 day = DAY0 + uint32(d);
                    Out memory r0 = _race(wi, day, _maze(wi, day), cars[i], cars[j]);
                    g[d * 4] = bytes1(r0.mine);
                    g[d * 4 + 1] = bytes1(r0.other);
                    g[d * 4 + 2] = bytes1(r0.beat ? 1 : 0);
                    g[d * 4 + 3] = bytes1(r0.pk);
                }
                console2.log(string.concat("P|W5maze|", tags[i], "|", tags[j], "|", vm.toString(g)));
            }
        }
    }

    // ================================================ #32 TRIAL-BAR GRIND (NN)
    // 2026-09-30 (research/dailies-difficulty.md §5): the W5 / W6 bars were
    // measured on TABULAR brains. Each arm runs DD_GRIND (40) WorldCampaign.trial-
    // equivalent attempts (8 races, the exact trial cfg — CampaignLib.trialCfg ==
    // WorldCampaign.trial's inline cfg — seeds rotating per attempt) on the
    // world's never-trained Trial track. Arms: every stage-1 tag of the world
    // (CERT / FAIL / UNTR, W5/W6 cross-world OFF arms, BLANK), plus engine-direct
    // TRAINED arms from each UNTR brain: TRN<n> = n product training races
    // (CampaignLib.trainCfg == WorldCampaign.train's cfg) round-robin over the
    // rungs in 40-race blocks, and MEM<n> = the same n races on rung 0 only.
    // Output: T|W<i>|tag|<hex: 2 bytes per attempt, meanX10 big-endian>
    function _trialX10(uint256 wi, uint256 car, uint32 seedBase) internal returns (uint32) {
        (, uint256 tt,,,, uint16 dnf, uint16 tmt) = wc.worldInfo(W[wi]);
        WorldRegistry.ModeSpec memory m = wc.worldMode(W[wi]);
        bool ev = m.winCondition == MS_WIN_EVENT_COUNT;
        uint8 kind = engine.brainKind(car);
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        uint32 total;
        for (uint256 r; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(tmt, kind, seedBase + uint32(r * 977), m);
            (, bool fin, uint16 steps) = CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, tt, cfg);
            total += ev ? DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 0) : (fin ? steps : dnf);
        }
        return total * 10 / 8;
    }

    function _grind(uint256 wi, string memory tag, uint256 car) internal {
        uint256 n = vm.envOr("DD_GRIND", uint256(40));
        bytes memory out = new bytes(n * 2);
        for (uint256 t; t < n; t++) {
            uint32 v = _trialX10(wi, car, uint32(uint256(keccak256(abi.encodePacked("dd.grind", tag, t)))));
            out[t * 2] = bytes1(uint8(v >> 8));
            out[t * 2 + 1] = bytes1(uint8(v));
        }
        console2.log(string.concat("T|W", vm.toString(wi + 1), "|", tag, "|", vm.toString(out)));
    }

    function _trainDirect(uint256 wi, uint256 car, uint32 n, bool rung0Only, uint32 walk) internal {
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(W[wi]);
        WorldRegistry.ModeSpec memory m = wc.worldMode(W[wi]);
        uint8 kind = engine.brainKind(car);
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        for (uint32 i; i < n; i++) {
            uint256 rung = rung0Only ? rungs[0] : rungs[(i / 40) % rungs.length];
            CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, rung, CampaignLib.trainCfg(i, walk, kind, m));
        }
    }

    function _grindWorld(uint256 wi) internal {
        json = vm.readFile(vm.envOr("DD_BRAINS", string("cache/dd-brains.json")));
        string memory armKey = string.concat("W", vm.toString(wi + 1));
        string[] memory tags = vm.parseJsonStringArray(json, string.concat(".arms.", armKey));
        for (uint256 i; i < tags.length; i++) {
            uint256 car = _carOf(tags[i]);
            if (!_load(tags[i], car)) engine.setBrainKind(car, 2, uint32(uint256(keccak256(bytes(tags[i])))));
            _grind(wi, tags[i], car);
        }
        // trained arms from the untrained branch-ins (DD_TRN, comma list of budgets)
        string[] memory budgets = vm.split(vm.envOr("DD_TRN", string("")), ",");
        string memory up = string.concat(armKey, ".UNTR.");
        for (uint256 i; i < tags.length; i++) {
            if (!_isClass(tags[i], up)) continue;
            for (uint256 b; b < budgets.length; b++) {
                if (bytes(budgets[b]).length == 0) continue;
                uint32 n = uint32(vm.parseUint(budgets[b]));
                for (uint256 mem; mem < (vm.envOr("DD_MEM", uint256(1)) != 0 ? 2 : 1); mem++) {
                    string memory tg = string.concat(mem == 0 ? "TRN" : "MEM", budgets[b], ".", tags[i]);
                    uint256 car = _carOf(tg);
                    require(_load(tags[i], car), "untr");
                    _trainDirect(wi, car, n, mem == 1, uint32(uint256(keccak256(bytes(tg)))));
                    _grind(wi, tg, car);
                    _dump(tg, car);
                }
            }
        }
    }

    function test_grind_w5() public { _grindWorld(4); }
    function test_grind_w6() public { _grindWorld(5); }

    function test_race_w1() public { _raceWorld(0); }
    function test_race_w2() public { _raceWorld(1); }
    function test_race_w3() public { _raceWorld(2); }
    function test_race_w4() public { _raceWorld(3); }
    function test_race_w5() public { _raceWorld(4); }
    function test_race_w6() public { _raceWorld(5); }

    // ================================================ CHAIN CONFIRMATION (§7.5 C1)
    // 2026-10-04 (research/dailies-difficulty.md §7): the twin (scratch gd/,
    // demo/engine.js) carries the lane's statistics; this stage replays a
    // subset of its HELD-OUT races on chain with the twin's car ids and seeds
    // so a node script can diff them race for race. DD_CONFIRM = a json
    // { "worlds": [ { "wid": 1..6, "days": [..], "ghost": {kind, words},
    //   "buds": [ {tag, id, p, kind, words} ] } ] } written by gd/confirm_export.js.
    // Per world and day: TRK|wid|day|worldId|trackId|tileHash; per bud and day:
    //   CS|wid|day|tag|fin|steps|events|achieved  the SOLO claimDaily race (seed
    //      keccak("WL.daily", worldId, day, trackId), the world's skill target)
    //   CH|wid|day|tag|beat|mine|other            the daily-wager race: the bud's
    //      frozen clone (keccak("WL.dwager", p, uint16(1))) vs the ghost at
    //      0x6D6C0000 + wid, seed keccak("DG", uint32 wid, uint32 day, uint256 id)
    function _loadWords(string memory root, uint256 carId, uint32 seed) internal returns (uint8 kind) {
        kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, kind, seed);
        engine.setNNBrainWeights(carId, words);
    }

    function test_confirm() public {
        json = vm.readFile(vm.envOr("DD_CONFIRM", string("cache/dd-confirm.json")));
        uint256 nW = vm.parseJsonUint(json, ".n");
        for (uint256 k; k < nW; k++) _confirmWorld(string.concat(".worlds[", vm.toString(k), "]"));
    }

    function _confirmWorld(string memory wr) internal {
        uint256 wid = vm.parseJsonUint(json, string.concat(wr, ".wid"));
        uint256 wi = wid - 1;
        uint256 ghost = 0x6D6C0000 + wid;
        _loadWords(string.concat(wr, ".ghost"), ghost, uint32(uint256(keccak256(abi.encodePacked("DG", wid)))));
        uint256[] memory dayList = vm.parseJsonUintArray(json, string.concat(wr, ".days"));
        uint256 nB = vm.parseJsonUint(json, string.concat(wr, ".nb"));
        for (uint256 di; di < dayList.length; di++) {
            uint32 day = uint32(dayList[di]);
            uint256 track = _maze(wi, day);
            (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(track);
            console2.log(string.concat("TRK|", vm.toString(wid), "|", vm.toString(day), "|", vm.toString(W[wi]), "|",
                vm.toString(track), "|", vm.toString(keccak256(abi.encodePacked(w, h, tiles)))));
            for (uint256 b; b < nB; b++) _confirmBud(string.concat(wr, ".buds[", vm.toString(b), "]"), wid, day, track, ghost);
        }
    }

    function _confirmBud(string memory br, uint256 wid, uint32 day, uint256 track, uint256 ghost) internal {
        uint256 wi = wid - 1;
        string memory tag = vm.parseJsonString(json, string.concat(br, ".tag"));
        uint256 id = vm.parseUint(vm.parseJsonString(json, string.concat(br, ".id")));
        _loadWords(br, id, 1);
        WorldRegistry.ModeSpec memory m = wc.worldMode(W[wi]);
        bool ev = m.winCondition == MS_WIN_EVENT_COUNT;
        {
            uint256[] memory ids = new uint256[](1);
            ids[0] = id;
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("WL.daily", W[wi], day, track))));
            QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, TICKS[wi], false, true, m);
            (uint8 rank, bool fin, uint16 steps) = CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, track, cfg);
            (bool ach,) = DailyRaceLib.score(engine, address(this), m, rank, fin, false);
            uint32 evs = ev ? DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 0) : 0;
            uint16 tg = wl.dailyTarget(W[wi]);
            if (tg != 0) {
                if (ev) {
                    ach = evs >= tg;
                } else {
                    (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = tm.getTrack(track);
                    uint256 bar = (uint256(CurriculumLib.optimalTicks(w, h, tiles, starts)) * tg + 9_999) / 10_000;
                    ach = ach && steps <= bar;
                }
            }
            console2.log(string.concat("CS|", vm.toString(wid), "|", vm.toString(day), "|", tag, "|", fin ? "1" : "0", "|",
                vm.toString(fin ? steps : 0), "|", vm.toString(evs), "|", ach ? "1" : "0"));
        }
        {
            address p = address(uint160(vm.parseUint(vm.parseJsonString(json, string.concat(br, ".p")))));
            uint256 fz = uint256(keccak256(abi.encodePacked("WL.dwager", p, uint16(1))));
            _loadWords(br, fz, 0);
            uint256[] memory ids = new uint256[](2);
            ids[0] = fz;
            ids[1] = ghost;
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("DG", uint32(wid), day, id))));
            QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, TICKS[wi], true, true, m);
            (uint8 rank, bool fin,) = CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, track, cfg);
            (, bool beat) = DailyRaceLib.score(engine, address(this), m, rank, fin, true);
            uint32 mine = ev ? DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 0) : 0;
            uint32 other = ev ? DailyRaceLib.tallyOf(engine, address(this), m.winEventClass, 1) : 0;
            console2.log(string.concat("CH|", vm.toString(wid), "|", vm.toString(day), "|", tag, "|", beat ? "1" : "0", "|",
                vm.toString(mine), "|", vm.toString(other)));
        }
    }

    /// Parity: the harness race == WorldLoops.claimDaily's race (same maze,
    /// seed, cfg, scoring) for a real bud + registered daily ghost.
    function test_parity_claimDaily() public {
        _founders();
        address p = _player(0);
        usdc.mint(p, 1e30);
        vm.startPrank(p);
        usdc.approve(address(wc), type(uint256).max);
        vm.stopPrank();
        uint256 pet = _starter(0, p, 0);
        vm.prank(p);
        wc.budFromPet(W[0], 0, pet, 7);
        uint256 ghost = uint256(keccak256("parity.ghost"));
        CampaignLib.bud(engine, lineCar[0], ghost, 99);
        {
            uint256 wi = 0;
            wl.registerDailyGhost(W[wi], ghost, true);
            for (uint32 d; d < 4; d++) {
                uint32 day = DAY0 + d;
                uint256 t = _maze(wi, day);
                // claimDaily is SOLO since the ghost race moved into the BYTES
                // daily wager (seeded by a future blockhash, not the daily seed):
                // parity is the solo race; the harness's head-to-head G arm uses
                // the daily seed as a stand-in for the wager's random seed.
                Out memory o = _race(wi, day, t, wc.budCarId(p, W[wi], 0), 0);
                vm.prank(p);
                (bool achieved,) = wl.claimDaily(W[wi], 0);
                assertEq(achieved, o.mine != 255, "base tier parity");
            }
        }
    }
}
