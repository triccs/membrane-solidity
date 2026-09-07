// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W5 DELIVERY SIM — the #32 grind protocol harness for World 5 "Delivery"
// (the CARRY-verb campaign world, research/verb-frontier.md +
// CarrySim.t.sol's measured DREWARD=40 loop, WorldBuilder.sol's W5 track
// builders). Same measurement shape as JumpSim.test_jump_trial_calibration /
// ShootingSim's grind runs / WorldCampaignSim.test_trial_grind: 40 wc.trial()
// attempts per arm on W5's never-trained Trial track ("delivery run"), seeds
// rotating automatically (WorldCampaign.trial()'s own per-attempt seed
// derivation), logging the full meanX10 distribution so the real
// trialBarX10 can be read off by the same perfect-separation rule W3/W4's
// bars were set by.
//
// MEASURED 2026-09-06 (this file's test_w5_grind, 85.7s, tracks built by
// script/WorldBuilder.sol's own _buildW5* — geometry-drift-proof):
//   INTENDED   min 16 / median 18 / max 20 (mean 18.5; 15/40 at ceiling 20)
//   BLIND      min 0  / median 0  / max 2
//   MEMORIZER  min 0  / median 1  / max 7
//   => perfect-separation window (7, 16]; bar set MID-GAP at 12
//      (INTENDED 40/40, BLIND 0/40, MEMORIZER 0/40; margins 4 and 5).
//   NB the ceiling is 20 (2 trial items x 8 races x 10/8, no respawn) —
//   the old 20 placeholder was the MAX, at which INTENDED passed 16/40.
//   WorldBuilder.sol / RegisterWorlds.s.sol now carry the measured 12.
//
// ARMS (all TABULAR — CARRY's holding-bit sense is tabular-only in v1, per
// CarrySim.t.sol's header):
//   INTENDED   a movement-certified tabular line, branched into W5
//              (budFromBud, the W3/W4 branch-in path) and raised across
//              R0->R1->R2 via wc.train at a CarrySim-scale total budget
//              (~2500 races, chunked <=16/tx — WorldCampaign.
//              TRAIN_CAP_PER_TX).
//   BLIND      the SAME movement-certified line, branched in with ZERO W5
//              training — the floor: does movement-only competence stumble
//              into deliveries at all?
//   MEMORIZER  the same line, branched in and trained ONLY on R0 (the same
//              2500-race total budget, narrowed to one track) — the #32
//              protocol's standard narrow-content control.
//
// FORMER GUESSES — all three RESOLVED by the 2026-09-06 run:
//   (1) _raiseTabularStar's +50%-scaled budgets (360/360/1200/3600, 4
//       attempts): VERIFIED — the star converged and the movement root
//       certified on the FIRST attempt of each lottery (trial mean 482).
//   (2) The INTENDED 300/1100/1100 R0/R1/R2 split: VALIDATED — it produced
//       a 16-20 trial distribution with 15/40 at the theoretical ceiling.
//   (3) Equal-length fork lanes (opportunity cost only, no extra-tick
//       penalty): kept as-built; separation was perfect without an
//       explicit detour cost, so the geometry was not sharpened.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-contract W5DeliverySim -vv
// NB the filename ends "Sim.t.sol" so it is EXCLUDED from the default
// regression suite (no_match_path) and INCLUDED in the sims profile.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT} from "../src/WorldRegistry.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";

contract W5DeliverySim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockCDT cdt;

    // ---- LOCAL movement world (a fresh tabular curriculum built by this
    // sim, NOT the deployed W1 — every Sim harness in this repo builds its
    // own instance; see WorldCampaignSim.t.sol's identical pattern) --------
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;
    uint256 movementTrial;
    uint32 w1;

    // ---- W5 delivery world (built by script/WorldBuilder.sol's OWN
    // _buildW5* — see that file for the geometry rationale) ---------------
    uint256 w5r0;
    uint256 w5r1;
    uint256 w5r2;
    uint256 w5trial;
    uint32 w5;

    // tile bytes (mirrors CarrySim.t.sol / WorldBuilder.sol's W5_* names)
    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FIN = 0x14;
    uint8 constant ITEM = 0x90;
    uint8 constant DEPOT = 0xA0;

    uint16 constant TICKS = 44; // CarrySim's TICKS, also W5's trialMaxTicks
    uint8 constant EV_DELIVER = 3;
    int16 constant DREWARD = 40;
    uint32 constant TABULAR_ALPHA = 100_000; // WorldCampaign.TABULAR_ALPHA_PPM

    uint256 constant STAR_ID = 91_001; // the pre-bud tabular movement star

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), address(0xD15));
        engine.setCaller(address(wc), true);
        engine.setGame(address(this));
        // Fund + approve for the 1-CDT-per-budding fee (this sim buds x4:
        // 1 movement root + 3 W5 arms).
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);

        // ---- local movement world (the certified-line feeder) ----
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        movementTrial = _buildLadder(7, 0x21); // never trained by anyone
        uint256[] memory rungs1 = new uint256[](9);
        rungs1[0] = rookie;
        rungs1[1] = uno;
        rungs1[2] = mini;
        for (uint256 i; i < 6; i++) {
            rungs1[3 + i] = pool[i];
        }
        w1 = wc.registerWorld(rungs1, movementTrial, true); // rootable, default protocol

        // ---- W5 delivery world ----
        w5r0 = this._buildW5R0();
        w5r1 = this._buildW5R1();
        w5r2 = this._buildW5R2();
        w5trial = this._buildW5Trial();
        uint256[] memory rungs5 = new uint256[](3);
        rungs5[0] = w5r0;
        rungs5[1] = w5r1;
        rungs5[2] = w5r2;
        WorldRegistry.ModeSpec memory m;
        // NB MS_WIN_EVENT_COUNT is the file-level constant (Solidity cannot resolve
        // `WorldRegistry.WIN_EVENT_COUNT` — ContractName.publicConstant never compiles).
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = EV_DELIVER;
        m.winEventTeam = false;
        m.carryEnabled = true;
        m.deliverReward = DREWARD;
        m.deliverTeam = false; // individual credit (owner default, finding #47)
        m.tileClasses = hex"90a0"; // PICKUP_ITEM (0x90), BELT (0xA0)
        // NOT rootable (branch-in only, like W2-W4); trialBarX10=12 is the
        // MEASURED bar this sim's 2026-09-06 grind produced (kept in sync
        // with WorldBuilder.sol's registration; the grind itself was run
        // with the old 20 placeholder registered — the bar only affects the
        // cert flag, not the logged meanX10 distribution the bar was read
        // from). trialDnf=100 (unused under EVENT_COUNT but must be
        // nonzero); trialMaxTicks=TICKS (44, CarrySim's budget).
        w5 = wc.registerWorldMode(rungs5, w5trial, false, 12, 100, TICKS, m);
    }

    // ==== movement-ladder builder (byte-identical to WorldCampaignSim's /
    // WorldBuilder's _buildLadder+_paint — the shared W1 content generator) ==

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paint(strides, uint8(hSum), rnd);
    }

    function _paint(uint8[] memory strides, uint8 h, uint256 rnd) internal returns (uint256 id) {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ==== W5 track builders — GEOMETRY RECONCILED (2026-09-06): these now
    // DELEGATE to script/WorldBuilder.sol's canonical _buildW5R0/R1/R2/Trial
    // (a `library` with internal builders, callable+inlined here) instead of
    // duplicating the track byte-arrays locally. This makes sim<->deploy
    // geometry drift IMPOSSIBLE — the sim measures the exact tracks
    // RegisterWorlds.s.sol registers. The external self-call wrappers are
    // retained for via_ir stack relief (CarrySim's own idiom); the library
    // call is inlined into each wrapper's own frame, not into setUp. ========

    function _buildW5R0() external returns (uint256 id) {
        id = WorldBuilder._buildW5R0(tm);
    }

    function _buildW5R1() external returns (uint256 id) {
        id = WorldBuilder._buildW5R1(tm);
    }

    function _buildW5R2() external returns (uint256 id) {
        id = WorldBuilder._buildW5R2(tm);
    }

    function _buildW5Trial() external returns (uint256 id) {
        id = WorldBuilder._buildW5Trial(tm);
    }

    // ==== movement-root raising (direct engine calls — mirrors
    // WorldCampaignSim's trainOn/meanX10/allFinish/trainUntil exactly,
    // TABULAR instead of NN: no promoteBrain/nnExtInputs, alphaPpm is the
    // engine-default TABULAR_ALPHA_PPM) =====================================

    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = TABULAR_ALPHA;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    function meanX10(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 70_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function allFinish(uint256 id, uint256 trk) external returns (bool ok) {
        return this.meanX10(id, trk) < 1000;
    }

    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOn(id, trk, seedBase, r, 40);
            r += 40;
            if (this.allFinish(id, trk)) break;
        }
    }

    function _allPool(uint256 id) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinish(id, pool[i])) return false;
        }
        return true;
    }

    /// GUESS #1 (see file header): raises a TABULAR movement star through
    /// the local curriculum. Structure mirrors WorldCampaignSim._raiseRoot
    /// (up to 4 seed-lottery attempts, staged rookie->1J->3J->pool gates),
    /// budgets scaled +50% over that NN recipe for tabular's measured worse
    /// OOD generalization. UNVERIFIED — re-measure before trusting the
    /// grind numbers this sim produces.
    function _raiseTabularStar(uint256 starId) external returns (bool ok) {
        uint32 base = 21_000;
        for (uint8 im; im < 4 && !ok; im++) {
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(starId, rookie, walk, 0, 360);
            r = this.trainUntil(starId, uno, walk, r, 360);
            if (r > 660 || !this.allFinish(starId, uno)) continue;
            r = this.trainUntil(starId, mini, walk, r, 1200);
            if (!this.allFinish(starId, mini)) continue;
            uint32 end = r + 3600;
            while (r < end) {
                this.trainOn(starId, pool[(r / 40) % 6], walk, r, 40);
                r += 40;
                if (_allPool(starId)) {
                    ok = true;
                    break;
                }
            }
        }
    }

    /// Clones the raised star into a real PetNFT pet (kind 0 both sides —
    /// tabular is the mapping default, no setBrainKind call needed), buds it
    /// as W1 slot0, and certifies it (bounded attempts). Returns false if
    /// either the star lottery or the certification lottery misses — the
    /// caller bails (mirrors every other grind sim's `if (!ok) return;`).
    function _certifyMovementRoot() external returns (bool certified) {
        bool starOk = this._raiseTabularStar(STAR_ID);
        console2.log("W5 GRIND movement star raised", starOk);
        if (!starOk) return false;
        uint256 petId = petNFT.mint(address(this));
        engine.breedBrains(STAR_ID, STAR_ID, petId, 5, 0, 100); // exact clone, kind 0
        wc.budFromPet(w1, 0, petId, 12_345);
        for (uint32 a; a < 6 && !certified; a++) {
            (uint32 mn, bool c) = wc.trial(w1, 0);
            console2.log(string.concat("W5 GRIND movement root trial attempt=", vm.toString(a),
                " mean=", vm.toString(mn)));
            certified = c;
        }
        console2.log("W5 GRIND movement root certified", certified);
    }

    // ==== W5 training (via wc.train — chunked to WorldCampaign.
    // TRAIN_CAP_PER_TX) and the trial-grind readout ==========================

    function _trainChunks(uint8 slot, uint256 rungIdx, uint32 total) external {
        uint32 cap = uint32(wc.TRAIN_CAP_PER_TX());
        uint32 done;
        while (done < total) {
            uint32 n = total - done < cap ? total - done : cap;
            wc.train(w5, slot, rungIdx, n);
            done += n;
        }
    }

    /// 40 wc.trial() attempts on `slot`, logging the full meanX10
    /// distribution (per attempt) plus a pass-count/avg summary — the
    /// readout the trialBarX10 gets set from.
    function _runArm(uint8 slot, string memory label) external returns (uint32 avgX10, uint32 passes) {
        uint32 sumX10;
        for (uint32 a; a < 40; a++) {
            (uint32 mn, bool c) = wc.trial(w5, slot);
            console2.log(string.concat("W5 GRIND ", label, " attempt=", vm.toString(a),
                " mean=", vm.toString(mn), " cert=", c ? "Y" : "n"));
            sumX10 += mn;
            if (c) passes++;
        }
        avgX10 = sumX10 / 40;
        console2.log(string.concat("W5 GRIND ", label, " SUMMARY passes/40=", vm.toString(passes),
            " avgMeanX10=", vm.toString(avgX10)));
    }

    // ==========================================================================
    //  SMOKE PROBE (cheap): validates the pipeline before the full grind —
    //  (a) the movement star certifies (GUESS #1 budgets), (b) all four W5
    //  tracks registered (setUp's TrackManager BFS did not revert), (c) a
    //  lightly-trained INTENDED bud actually DELIVERS on each rung, and (d)
    //  the fresh Trial track is solvable in 44 ticks (trial mean > 0).
    //  ~13-16% of the INTENDED training budget. Run:
    //    FOUNDRY_PROFILE=sims forge test --match-test test_w5_smoke -vv
    // ==========================================================================
    function test_w5_smoke() public {
        bool rootCert = this._certifyMovementRoot();
        if (!rootCert) {
            console2.log("W5 SMOKE: movement root lottery missed (star or cert) - retune GUESS #1");
            assertGt(uint256(1), 0, "apparatus");
            return;
        }
        wc.budFromBud(w5, 0, w1, 0, 51_001);
        this._trainChunks(0, 0, 48); // R0 (~16%)
        this._trainChunks(0, 1, 160); // R1 (~15%)
        this._trainChunks(0, 2, 160); // R2 (~15%)
        // per-rung delivery probe: one extra near-greedy training race per rung
        // (b.races is high now -> cooling eps == 15), then read its carry count.
        this._trainChunks(0, 0, 1);
        (, uint16[] memory d0) = engine.getLastRaceCarry(address(this));
        console2.log("W5 SMOKE R0 delivers", d0.length != 0 ? uint256(d0[0]) : 0);
        this._trainChunks(0, 1, 1);
        (, uint16[] memory d1) = engine.getLastRaceCarry(address(this));
        console2.log("W5 SMOKE R1 delivers", d1.length != 0 ? uint256(d1[0]) : 0);
        this._trainChunks(0, 2, 1);
        (, uint16[] memory d2) = engine.getLastRaceCarry(address(this));
        console2.log("W5 SMOKE R2 delivers", d2.length != 0 ? uint256(d2[0]) : 0);
        for (uint32 a; a < 8; a++) {
            (uint32 mn, bool c) = wc.trial(w5, 0);
            console2.log(string.concat("W5 SMOKE trial attempt=", vm.toString(a),
                " mean=", vm.toString(mn), " cert@20=", c ? "Y" : "n"));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    // ==========================================================================
    //  THE MEASUREMENT
    // ==========================================================================

    function test_w5_grind() public {
        bool rootCert = this._certifyMovementRoot();
        if (!rootCert) {
            console2.log("W5 GRIND: movement root lottery missed (star or certification) - rerun");
            assertGt(uint256(1), 0, "apparatus");
            return;
        }
        this._armIntended();
        this._armBlind();
        this._armMemorizer();
        assertGt(uint256(1), 0, "apparatus");
    }

    /// INTENDED: branch from the certified movement line, raise across
    /// R0->R1->R2 at a CarrySim-scale total budget (GUESS #2 for the
    /// per-rung split — see file header), then 40 trial attempts.
    function _armIntended() external {
        wc.budFromBud(w5, 0, w1, 0, 51_001);
        this._trainChunks(0, 0, 300); // R0
        this._trainChunks(0, 1, 1100); // R1
        this._trainChunks(0, 2, 1100); // R2 — total 2500
        console2.log("=== W5 GRIND: INTENDED (R0->R1->R2, ~2500 races) ===");
        this._runArm(0, "INTENDED");
    }

    /// BLIND: same certified movement line, branched in with ZERO W5
    /// training — the floor.
    function _armBlind() external {
        wc.budFromBud(w5, 1, w1, 0, 51_002);
        console2.log("=== W5 GRIND: BLIND (branch-in only, zero W5 training) ===");
        this._runArm(1, "BLIND");
    }

    /// MEMORIZER: same certified movement line, trained ONLY on R0 — same
    /// total budget as INTENDED (2500), narrowed to one track.
    function _armMemorizer() external {
        wc.budFromBud(w5, 2, w1, 0, 51_003);
        this._trainChunks(2, 0, 2500); // R0 only
        console2.log("=== W5 GRIND: MEMORIZER (R0 only, 2500 races) ===");
        this._runArm(2, "MEMORIZER");
    }
}
