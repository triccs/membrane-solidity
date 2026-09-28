// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {TrackData} from "../script/TrackData.sol";

/// @title CalibrateTrialSim — the TIME_BAR DIFFICULTY-RANGE tool (research harness)
/// @notice Owner 2026-09-27: "a floor would need to be simulated against so we
///         can provide a range of difficulty". A poster runs this OFF-CHAIN for
///         their trial track + ModeSpec and picks a bar from the printed bands;
///         on-chain, InvertedGhost only enforces the cheap sanity band
///         (CampaignLib.barSane). Sims profile only (heavy):
///
///   FOUNDRY_PROFILE=sims forge test --match-path test/CalibrateTrialSim.t.sol -vv
///
/// It runs the finding-#32 GRIND protocol (research/neural-brain-v1.md): every
/// arm takes CAL_ATTEMPTS full Trials (8 eval races at eps 4, the exact
/// CampaignLib.trialCfg the live trial uses, seeds rotating per attempt — the
/// adversarial grinder's view) and records the distribution of meanX10:
///   BLIND     — an untrained brain (the "stuck car" floor);
///   MEMORIZER — a brain trained hard on ONE non-trial track (the first rung):
///               the #32 memorizer whose luck tail defeats a naive bar;
///   INTENDED  — the reference learner: round-robin through the curriculum rungs
///               (swap in your own curriculum via CAL_RUNGS_HEX);
///   ORACLE    — trained directly ON the trial layout: the practical best any
///               curriculum can approach (bars beyond it are near-impossible).
///
/// MULTIPLE-OF-BEST-TIME BANDS (owner ruling 2026-09-28; research/inverted-
/// ghost.md §5b — the LIVE InvertedGhost difficulty for TIME_BAR and SCRIPTED
/// ghosts on racing worlds). The knob is a multiple M (bps) of a BEST time;
/// scoring is PER RACE: an attempt passes iff EVERY one of its 8 races
/// finishes within ceil(best * M). Each attempt therefore has a REQUIRED
/// multiple (its slowest race / best; any DNF = never), and the bands are read
/// off each arm's best/worst required multiple, for two bests:
///   OPT     the trial's time-optimal finish (CampaignLib.optimalTicks — what
///           a TIME_BAR post uses on-chain; the "par-based" best)
///   SCRIPT  a poster script's validated solo time (engine.validateScript —
///           what a SCRIPTED post uses): CAL_SCRIPT_HEX, else the sim's own
///           time-optimal BFS script (a "near-perfect posted script"); the
///           speed-1 (boost-free) BFS script is printed as a mediocre script.
///   IMPOSSIBLE  M < 1.00x of OPT (rejected on-chain: InsaneMultiple)
///   BRUTAL    [oracle best, reference best)
///   HARD      [reference best, min(reference worst, memorizer best))
///   MEDIUM    [reference worst, memorizer best)   — GRIND-PROOF
///   EASY      [memorizer best, blind best)        — a memorizer can grind
///   TRIVIAL   >= blind best                        (usually none: a blind car
///             never finishes 8 of 8)
///
/// Legacy MEAN bands (the registered-bar worlds: WorldCampaign / BRAIN /
/// EVENT_COUNT; racing: lower meanX10 is better; EVENT_COUNT is mirrored):
///   TRIVIAL   bar >= blindBest         — an untrained car can pass by luck: reject
///   EASY      [memBest, blindBest)     — a memorizer can grind through
///   MEDIUM    [refWorst, memBest)      — GRIND-PROOF: memorizer 0/N, reference N/N
///             (empty if refWorst >= memBest — no clean separation found)
///   HARD      [refBest, min(refWorst,memBest)) — the reference passes sometimes
///   BRUTAL    [oracleBest, refBest)    — beyond the reference curriculum
///   (below oracleBest: practically impossible; below par*10/vmax: rejected on-chain)
///
/// Inputs (env, all optional; defaults = QMGOO-family tracks):
///   CAL_TRIAL_HEX, CAL_W, CAL_H   trial track tiles + dims
///   CAL_RUNGS_HEX                 comma-separated rung tiles (same dims as the trial)
///   CAL_DNF (100) CAL_MAXTICKS (60) CAL_KIND (0 tabular) CAL_ATTEMPTS (16)
///   CAL_MEM_RACES (320) CAL_REF_RACES (320)
///   ModeSpec: edit _mode() below for mode worlds.
contract CalibrateTrialSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 trial;
    uint256[] rungs;
    uint16 dnf;
    uint16 maxTicks;
    uint8 kind;
    uint32 attempts;
    uint256 nextCar = 0xCA11B000;
    uint16 constant NEVER = type(uint16).max;

    function _mode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        // all-zero = FINISH_ORDER racing. Set fields here to calibrate a mode world.
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        tm.setAuthor(address(this), true);
        engine.setCaller(address(this), true);

        (uint8 w, uint8 h, bytes memory q) = TrackData.QMGOO();
        bytes memory trialTiles = vm.envOr("CAL_TRIAL_HEX", _flip(q, 20));
        w = uint8(vm.envOr("CAL_W", uint256(w)));
        h = uint8(vm.envOr("CAL_H", uint256(h)));
        trial = tm.addTrack(w, h, trialTiles);

        bytes[] memory def = new bytes[](3);
        def[0] = q;
        def[1] = _flip(q, 21);
        def[2] = _flip(q, 150);
        bytes[] memory rt = vm.envOr("CAL_RUNGS_HEX", ",", def);
        for (uint256 i; i < rt.length; i++) rungs.push(tm.addTrack(w, h, rt[i]));

        dnf = uint16(vm.envOr("CAL_DNF", uint256(100)));
        maxTicks = uint16(vm.envOr("CAL_MAXTICKS", uint256(60)));
        kind = uint8(vm.envOr("CAL_KIND", uint256(0)));
        attempts = uint32(vm.envOr("CAL_ATTEMPTS", uint256(16)));
    }

    function _flip(bytes memory t, uint256 i) internal pure returns (bytes memory c) {
        c = bytes.concat(t);
        c[i] = 0x10;
    }

    function _newCar() internal returns (uint256 id) {
        id = nextCar++;
        engine.setBrainKind(id, kind, uint32(id));
    }

    function _trainOn(uint256 car, uint256 track, uint32 from, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint32 i; i < n; i++) {
            engine.runRace(address(this), ids, track, CampaignLib.trainCfg(from + i, uint32(car), kind, m));
        }
    }

    /// One arm's grind distribution: `attempts` Trials, rotating seeds. `req`
    /// = each attempt's slowest finish (NEVER if any race DNFs): the per-race
    /// multiple rule passes the attempt iff barTicks >= req.
    function _grind(uint256 car, uint32 salt) internal returns (uint32[] memory means, uint16[] memory req) {
        means = new uint32[](attempts);
        req = new uint16[](attempts);
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint32 a; a < attempts; a++) {
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("CAL", salt, a))));
            uint32 total;
            for (uint256 r; r < 8; r++) {
                uint32 seed;
                unchecked {
                    seed = base + uint32(r * 977);
                }
                (, bool fin, uint16 steps) =
                    engine.runRace(address(this), ids, trial, CampaignLib.trialCfg(maxTicks, kind, seed, m));
                total += CampaignLib.raceScore(engine, address(this), m, fin, steps, dnf);
                if (!fin) req[a] = NEVER;
                else if (req[a] != NEVER && steps > req[a]) req[a] = steps;
            }
            means[a] = total * 10 / 8;
        }
    }

    /// Racing: best = min, worst = max. EVENT_COUNT: mirrored.
    function _bestWorst(uint32[] memory xs) internal pure returns (uint32 best, uint32 worst) {
        bool more = _mode().winCondition == 2;
        best = xs[0];
        worst = xs[0];
        for (uint256 i = 1; i < xs.length; i++) {
            if (more ? xs[i] > best : xs[i] < best) best = xs[i];
            if (more ? xs[i] < worst : xs[i] > worst) worst = xs[i];
        }
    }

    function _log(string memory arm, uint32[] memory xs) internal pure returns (uint32 best, uint32 worst) {
        (best, worst) = _bestWorst(xs);
        console2.log(arm, "best/worst meanX10", best, worst);
    }

    function test_calibrate() public {
        uint32 memRaces = uint32(vm.envOr("CAL_MEM_RACES", uint256(320)));
        uint32 refRaces = uint32(vm.envOr("CAL_REF_RACES", uint256(320)));

        uint16[][4] memory req;
        uint32[] memory blindXs;
        (blindXs, req[0]) = _grind(_newCar(), 1);
        (uint32 blindBest,) = _log("BLIND    ", blindXs);

        uint256 mem = _newCar();
        _trainOn(mem, rungs[0], 0, memRaces);
        uint32[] memory memXs;
        (memXs, req[1]) = _grind(mem, 2);
        (uint32 memBest,) = _log("MEMORIZER", memXs);

        uint256 ref = _newCar();
        uint32 done;
        uint32 per = refRaces / uint32(rungs.length);
        for (uint256 i; i < rungs.length; i++) {
            _trainOn(ref, rungs[i], done, per);
            done += per;
        }
        uint32[] memory refXs;
        (refXs, req[2]) = _grind(ref, 3);
        (uint32 refBest, uint32 refWorst) = _log("INTENDED ", refXs);

        uint256 orc = _newCar();
        _trainOn(orc, trial, 0, refRaces);
        uint32[] memory orcXs;
        (orcXs, req[3]) = _grind(orc, 4);
        (uint32 orcBest,) = _log("ORACLE   ", orcXs);

        (, , uint16 par, bytes memory tiles,,) = tm.getTrack(trial);
        uint256 vmax = CampaignLib.maxTileSpeed(tiles);
        console2.log("on-chain sanity band: bar >=", (uint256(par) * 10 + vmax - 1) / vmax, "and <", uint256(dnf) * 10);
        if (_mode().winCondition == 2) {
            console2.log("EVENT_COUNT world: bands are mirrored (bar is a MINIMUM tally*10)");
        }
        console2.log("TRIVIAL (reject)  bar >=", blindBest);
        console2.log("EASY              from", memBest, "to", blindBest);
        if (refWorst < memBest) console2.log("MEDIUM grind-proof from", refWorst, "to", memBest);
        else console2.log("MEDIUM grind-proof: EMPTY (reference worst", refWorst, ">= memorizer best)");
        uint32 hardTop = refWorst < memBest ? refWorst : memBest;
        if (refBest < hardTop) console2.log("HARD              from", refBest, "to", hardTop);
        else console2.log("HARD: EMPTY (the memorizer is at least as good as the reference learner)");
        console2.log("BRUTAL            from", orcBest, "to", refBest);

        // PASS-RATE GRID (the grind view): for bars from the on-chain floor to the
        // DNF ceiling, how many of N attempts each arm passes. A bar is grind-
        // proof against an arm only if that arm passes 0/N.
        uint256 lo = (uint256(par) * 10 + vmax - 1) / vmax;
        uint256 hi = uint256(dnf) * 10;
        console2.log("PASS RATES of", attempts, "attempts: bar | blind | memorizer | intended | oracle");
        for (uint256 i; i <= 10; i++) {
            uint32 bar = uint32(lo + (hi - 1 - lo) * i / 10);
            console2.log(
                string.concat(
                    vm.toString(bar), " | ", vm.toString(_passes(blindXs, bar)), " | ",
                    vm.toString(_passes(memXs, bar)), " | ", vm.toString(_passes(refXs, bar)), " | ",
                    vm.toString(_passes(orcXs, bar))
                )
            );
        }
        if (_mode().winCondition != 2) _multipleBands(req);
        assertGt(uint256(1), 0, "apparatus");
    }

    // ------------------------------------------------ multiple-of-best bands
    /// Smallest multiple (bps) at which an attempt with slowest finish `r`
    /// passes: ceil(best * M / 1e4) >= r  <=>  M > (r - 1) * 1e4 / best.
    function _minBps(uint16 r, uint256 best) internal pure returns (uint256) {
        if (r == NEVER) return type(uint256).max;
        return (uint256(r) - 1) * 10_000 / best + 1;
    }

    function _bpsStr(uint256 b) internal view returns (string memory) {
        if (b == type(uint256).max) return "never";
        return string.concat(vm.toString(b / 10_000), ".", b % 10_000 < 1000 ? "0" : "", vm.toString((b % 10_000) / 100), "x");
    }

    /// best (lowest) / worst (highest) required multiple of an arm.
    function _reqRange(uint16[] memory r, uint256 best) internal pure returns (uint256 lo, uint256 hi) {
        lo = type(uint256).max;
        for (uint256 i; i < r.length; i++) {
            uint256 b = _minBps(r[i], best);
            if (b < lo) lo = b;
            if (b > hi) hi = b;
        }
    }

    function _bandsFor(string memory label, uint256 best, uint16[][4] memory req) internal view {
        console2.log(string.concat("== MULTIPLE BANDS, best = ", label, " = ", vm.toString(best), " ticks (per race, 8/8)"));
        string[4] memory arm = ["BLIND", "MEMORIZER", "INTENDED", "ORACLE"];
        uint256[4] memory lo;
        uint256[4] memory hi;
        for (uint256 a; a < 4; a++) {
            (lo[a], hi[a]) = _reqRange(req[a], best);
            console2.log(string.concat("  ", arm[a], " required multiple best/worst ", _bpsStr(lo[a]), " / ", _bpsStr(hi[a])));
        }
        console2.log(string.concat("  IMPOSSIBLE  < 1.00x (on-chain InsaneMultiple; the optimum is ", vm.toString(best), ")"));
        console2.log(string.concat("  BRUTAL      [", _bpsStr(lo[3]), ", ", _bpsStr(lo[2]), ")"));
        uint256 hardTop = hi[2] < lo[1] ? hi[2] : lo[1];
        if (lo[2] < hardTop) console2.log(string.concat("  HARD        [", _bpsStr(lo[2]), ", ", _bpsStr(hardTop), ")"));
        else console2.log("  HARD        EMPTY");
        if (hi[2] < lo[1]) console2.log(string.concat("  MEDIUM      [", _bpsStr(hi[2]), ", ", _bpsStr(lo[1]), ")  grind-proof"));
        else console2.log("  MEDIUM      EMPTY (reference worst >= memorizer best: no grind-proof multiple)");
        console2.log(string.concat("  EASY        [", _bpsStr(lo[1]), ", ", _bpsStr(lo[0]), ")"));
        console2.log(string.concat("  TRIVIAL     >= ", _bpsStr(lo[0])));
        console2.log("  PASS RATES (per race 8/8): multiple | blind | memorizer | intended | oracle");
        for (uint256 mb = 10_000; mb <= 30_000; mb += 2_000) {
            uint256 bar = (best * mb + 9_999) / 10_000;
            string memory line = string.concat("  ", _bpsStr(mb));
            for (uint256 a; a < 4; a++) {
                uint256 n;
                for (uint256 i; i < req[a].length; i++) if (req[a][i] != NEVER && req[a][i] <= bar) n++;
                line = string.concat(line, " | ", vm.toString(n));
            }
            console2.log(line);
        }
    }

    function _multipleBands(uint16[][4] memory req) internal {
        (uint8 w, uint8 h, uint16 par, bytes memory tiles,, bytes memory starts) = tm.getTrack(trial);
        uint256 opt = CampaignLib.optimalTicks(w, h, tiles, starts);
        console2.log("trial speed-1 BFS par (TrackManager, informational)", par);
        _bandsFor("OPT (TIME_BAR, CampaignLib.optimalTicks)", opt, req);
        bytes memory script = vm.envOr("CAL_SCRIPT_HEX", _bfsScript(false));
        _bandsFor("SCRIPT (poster script / near-perfect BFS script)", _validated(script), req);
        _bandsFor("SCRIPT (speed-1 boost-free BFS script)", _validated(_bfsScript(true)), req);
    }

    function _validated(bytes memory script) internal view returns (uint256) {
        (bool legal, bool fin, uint16 ticks,) = engine.validateScript(trial, script, CampaignLib.trialCfg(maxTicks, 0, 0, _mode()));
        require(legal && fin, "script does not finish");
        return ticks;
    }

    /// BFS path script over (cell) moving speed(current tile) per action (the
    /// GhostPassRuleSim generator); avoidBoost treats speed >= 2 tiles as walls.
    function _bfsScript(bool avoidBoost) internal view returns (bytes memory script) {
        (uint8 w, uint8 h,, bytes memory t,, bytes memory starts) = tm.getTrack(trial);
        uint256 n = uint256(w) * h;
        int256[] memory prev = new int256[](n);
        uint8[] memory act = new uint8[](n);
        for (uint256 i; i < n; i++) prev[i] = -1;
        uint256[] memory q = new uint256[](n);
        uint256 s0 = uint256(uint8(starts[1])) * w + uint8(starts[0]);
        prev[s0] = int256(s0);
        uint256 qh;
        uint256 qt;
        q[qt++] = s0;
        uint256 goal = type(uint256).max;
        while (qh < qt && goal == type(uint256).max) {
            uint256 c = q[qh++];
            uint256 sp = uint8(t[c]) >> 4;
            if (sp == 0) sp = 1;
            for (uint8 d; d < 4; d++) {
                int256 x = int256(c % w);
                int256 y = int256(c / w);
                if (d == 0) y -= int256(sp);
                else if (d == 1) y += int256(sp);
                else if (d == 2) x -= int256(sp);
                else x += int256(sp);
                if (x < 0 || y < 0 || x >= int256(uint256(w)) || y >= int256(uint256(h))) continue;
                uint256 nc = uint256(y) * w + uint256(x);
                uint8 b = uint8(t[nc]);
                if (b & 1 != 0 || prev[nc] != -1) continue;
                if (avoidBoost && (b >> 4) >= 2) continue;
                prev[nc] = int256(c);
                act[nc] = d;
                q[qt++] = nc;
                if (b & 4 != 0) {
                    goal = nc;
                    break;
                }
            }
        }
        require(goal != type(uint256).max, "no path");
        uint256 len;
        for (uint256 c = goal; c != s0; c = uint256(prev[c])) len++;
        script = new bytes(len);
        for (uint256 c = goal; c != s0; c = uint256(prev[c])) script[--len] = bytes1(act[c]);
    }

    function _passes(uint32[] memory xs, uint32 bar) internal pure returns (uint256 n) {
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint256 i; i < xs.length; i++) if (CampaignLib.passesBar(m, xs[i], bar)) n++;
    }
}
