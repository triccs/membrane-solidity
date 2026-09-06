// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// L2 step 2b — FINDING #41 REPLICATION ON REAL PLOTS (research/coop-farming.md,
// research/l2-rules-as-data.md). FarmSim (finding #41) answered the cooperative-
// credit question with CRATES standing in for farm plots: team reward -> perfect
// division of labor. This harness re-runs that experiment on the REAL PLOT
// machinery shipped in step 2b — the 0xD0 CONTACT tile with its state machine
// (untended -CONTACT-> tended -TIMER(ripenTicks)-> ripe -CONTACT-> harvested),
// the EV_HARVEST event routed through the 2a eventReward seam (TEAM payee), and
// the EVENT_COUNT win condition (team-sum HARVEST at maxTicks). The crate proxy
// is GONE — plots are non-blocking, carry a ripen timer, and yield one harvest
// each after tend + come-back.
//
// FIELD (11x9): two 1-wide, wall-bounded, dead-end PLOT LANES hanging off a top
// corridor — left lane at x=2 (rows 2..7), right lane at x=8 — with a central
// open bay (finish anchor at x=5) the two pets start in. A 1-wide dead-end lane
// forces the SHUTTLE that harvesting needs: descend tending every plot, reverse
// at the dead end, ascend harvesting each once the ripen timer has fired. Two
// pets can't share a 1-wide lane (collisions), so lane ownership is the division-
// of-labor signal, exactly as in #41 — but now the crops are real plots on the
// route, not blocking crates. Under EVENT_COUNT a "finish" tile is a BFS anchor
// only (noFinish), so pets never race out; they farm the full tick budget.
//   x: 0123456789A
//
// Arms (SAME seeds across arms; 2 co-trained tabular pets per arm):
//   ARM A — INDIVIDUAL credit: harvestReward=+20, harvestRewardTeam=false
//   ARM B — TEAM credit:       harvestReward=+20, harvestRewardTeam=true
//
// Readout (frozen policies): per-car harvest count + lane attribution decoded
// from the pbp replay bytes — 3 bytes/car/tick (x,y,flags), flags bit3 = harvest
// (the crate replay bit, reused on a plot-only track), x<5 LEFT, x>5 RIGHT.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract Farm2Sim -vv
// NB the filename ends in "Sim.t.sol" so it is EXCLUDED from the default
// regression suite (no_match_path) and INCLUDED in the sims profile — a research
// harness, not a regression test (it burns tens of billions of gas).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract Farm2Sim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;
    uint16 par;

    uint16 constant BUDGET = 2400; // training races per arm pair
    uint16 constant EVALS = 4;     // eval races per arm
    uint16 constant TICKS = 30;    // cfg.maxTicks — TIGHT: one pet cannot cover
                                   // both lanes in this budget, so the team score
                                   // is maximized ONLY when both pets farm (the
                                   // anti-idle pressure #41 got from FINISH_ORDER
                                   // racing; harvest's tend+come-back cycle rules
                                   // out one-way racing, so EVENT_COUNT + a tight
                                   // clock supplies the equivalent pressure).
    uint8 constant RIPEN = 2;      // plot TIMER: ripe RIPEN ticks after tend
    int16 constant HREWARD = 25;   // EV_HARVEST amount
    uint8 constant PLOTS_PER_LANE = 5;

    // L2 mode selectors (QRaceEngine internal constants, mirrored as literals):
    uint8 constant WIN_EVENT_COUNT = 2;
    uint8 constant EV_HARVEST = 2;

    // FIELD (11x8): two 1-wide, wall-bounded, dead-end PLOT LANES (x=2 and x=8,
    // rows 2..6) hanging off a top corridor; NO idle bay (everything below the
    // corridor except the two lanes is wall), so loitering earns only the -1/tick
    // no-progress charge with no harvest. Starts x=4,6 adjacent near center (the
    // #41 test: do adjacent pets SPLIT?); finish at x=5 is a BFS anchor only
    // (EVENT_COUNT -> noFinish, pets never race out). 10 plots, 5/lane.
    //   x: 0123456789A
    function rows() internal pure returns (string[8] memory r) {
        r[0] = "###########";
        r[1] = "#...SFS...#"; // corridor; starts x=4,6; finish x=5 (BFS anchor)
        r[2] = "##D#####D##"; // lanes at x=2 (left) & x=8 (right), all else wall
        r[3] = "##D#####D##";
        r[4] = "##D#####D##";
        r[5] = "##D#####D##";
        r[6] = "##D#####D##";
        r[7] = "###########"; // lanes dead-end here (forces the tend/harvest shuttle)
    }

    function buildTiles(string[8] memory r) internal pure returns (bytes memory tiles) {
        tiles = new bytes(11 * 8);
        for (uint256 y; y < 8; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == 11, "row len");
            for (uint256 x; x < 11; x++) {
                bytes1 c = b[x];
                uint8 v;
                if (c == "#") v = 0x11;
                else if (c == ".") v = 0x10;
                else if (c == "S") v = 0x18;
                else if (c == "F") v = 0x14;
                else if (c == "D") v = 0xD0; // PLOT
                else revert("bad char");
                tiles[y * 11 + x] = bytes1(v);
            }
        }
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        track = tm.addTrack(11, 8, buildTiles(rows()));
        (,, par,,,) = tm.getTrack(track);
    }

    function trainCfg(uint32 s, uint32 seedBase, bool team) internal pure returns (QRaceEngine.RaceCfg memory cfg) {
        cfg.training = true;
        uint256 drop = uint256(s) * 8 / 10;
        cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
        cfg.decay = true;
        cfg.raceEps = new uint8[](0);
        cfg.seed = seedBase + s * 137;
        cfg.alphaPpm = 100_000;
        cfg.maxTicks = TICKS;
        // L2 step 2b harvest mode
        cfg.harvestReward = HREWARD;
        cfg.harvestRewardTeam = team;
        cfg.ripenTicks = RIPEN;
        cfg.winCond = WIN_EVENT_COUNT;
        cfg.winEventClass = EV_HARVEST;
        cfg.winEventTeam = team;
    }

    /// Co-train the PAIR: both pets in every training race.
    function trainPair(uint256 idA, uint256 idB, bool team, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idA;
        ids[1] = idB;
        for (uint32 s = 0; s < BUDGET; s++) {
            engine.runRace(address(this), ids, track, trainCfg(s, seedBase, team));
        }
    }

    struct EvalStats {
        uint32[2] harv;   // per car
        uint32[2] left;   // per car, harvests in LEFT lane (x < 5)
        uint32[2] right;  // per car, harvests in RIGHT lane (x > 5)
        uint32 total;     // team total over all eval races
    }

    /// Frozen-policy eval (training=false, tiny nerve) — harvests decoded from
    /// the replay bytes (flags bit3), lane from x.
    function evalPair(uint256 idA, uint256 idB, bool team, uint32 seedBase) external returns (EvalStats memory st) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idA;
        ids[1] = idB;
        for (uint32 e = 0; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 10;
            cfg.raceEps[1] = 10;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = TICKS;
            cfg.harvestReward = HREWARD;
            cfg.harvestRewardTeam = team;
            cfg.ripenTicks = RIPEN;
            cfg.winCond = WIN_EVENT_COUNT;
            cfg.winEventClass = EV_HARVEST;
            cfg.winEventTeam = team;
            vm.recordLogs();
            engine.runRace(address(this), ids, track, cfg);
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            uint256 snaps = pbp.length / 6;
            for (uint256 t = 1; t < snaps; t++) {
                for (uint256 c; c < 2; c++) {
                    uint256 o = (t * 2 + c) * 3;
                    if (uint8(pbp[o + 2]) & 8 != 0) {
                        st.harv[c]++;
                        st.total++;
                        uint8 x = uint8(pbp[o]);
                        if (x < 5) st.left[c]++;
                        else if (x > 5) st.right[c]++;
                    }
                }
            }
        }
    }

    function logArm(string memory tag, EvalStats memory st) internal pure {
        uint256 maxT = uint256(EVALS) * uint256(PLOTS_PER_LANE) * 2;
        // Division-of-labor: each car's dominant-lane share, and whether the two
        // cars own DIFFERENT lanes. Perfect roles = both fully productive AND
        // opposite dominant lanes (lane ownership), like #41's 0.5/0.5-by-lane.
        uint32 c0dom = st.left[0] > st.right[0] ? st.left[0] : st.right[0];
        uint32 c1dom = st.left[1] > st.right[1] ? st.left[1] : st.right[1];
        bool c0Left = st.left[0] >= st.right[0];
        bool c1Left = st.left[1] >= st.right[1];
        bool ownership = (st.harv[0] > 0 && st.harv[1] > 0) && (c0Left != c1Left);
        // specialization = fraction of all harvests done in each car's own lane
        uint32 specNum = c0dom + c1dom;
        console2.log(string.concat(
            "ARM=", tag,
            " totalHarvests=", vm.toString(st.total), "/", vm.toString(maxT),
            " ownership=", ownership ? "YES" : "no",
            " specNum=", vm.toString(specNum), "/", vm.toString(st.total)
        ));
        for (uint256 c; c < 2; c++) {
            console2.log(string.concat(
                "ARM=", tag,
                " car=", vm.toString(c),
                " harvests=", vm.toString(st.harv[c]),
                " left=", vm.toString(st.left[c]),
                " right=", vm.toString(st.right[c])
            ));
        }
    }

    function test_coop_credit_on_real_plots() public {
        console2.log(string.concat(
            "FARM 11x8 par=", vm.toString(par),
            " plots=10 (5/lane) ripen=", vm.toString(uint256(RIPEN)),
            " budget=", vm.toString(BUDGET), " ticks=", vm.toString(TICKS)
        ));

        uint32[2] memory seedBases = [uint32(0xFA11), 0xBEE5];
        for (uint256 rep; rep < 2; rep++) {
            uint256 base = 9901 + rep * 100;
            this.trainPair(base, base + 1, false, seedBases[rep]);
            EvalStats memory a = this.evalPair(base, base + 1, false, 0xE0E0 + uint32(rep));
            logArm(string.concat("A-INDIV rep=", vm.toString(rep)), a);

            this.trainPair(base + 10, base + 11, true, seedBases[rep]);
            EvalStats memory b = this.evalPair(base + 10, base + 11, true, 0xE0E0 + uint32(rep));
            logArm(string.concat("B-TEAM rep=", vm.toString(rep)), b);
        }
    }
}
