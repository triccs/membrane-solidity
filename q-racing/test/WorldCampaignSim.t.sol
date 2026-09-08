// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// WORLD CAMPAIGN PRODUCT SIM — research harness, not a regression test.
//
// End-to-end on the SHIPPED WorldCampaign contract: raise a real PetNFT
// pet to certified-generalizer quality (GRR + imprints, engine-direct as
// PocketGP would), then drive the product path: budFromPet x9 -> Trial
// each bud FROZEN (finding #20 predicts ~9/9 inherit) -> train one bud
// and re-Trial (finding #19 predicts training COSTS certification on
// same-family content — buds certify frozen; raising is for new-skill
// worlds).
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_campaign_e2e -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract WorldCampaignSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockCDT cdt;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;
    uint256 trialTrack;
    uint32 w1;
    uint256 petId;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), address(0xD15));
        engine.setCaller(address(wc), true);
        // Fund + approve for the 1-CDT-per-budding fee (this sim buds x9+).
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        trialTrack = _buildLadder(7, 0x21); // never trained by anyone
        uint256[] memory rungs = new uint256[](9);
        rungs[0] = rookie;
        rungs[1] = uno;
        rungs[2] = mini;
        for (uint256 i; i < 6; i++) {
            rungs[3 + i] = pool[i];
        }
        w1 = wc.registerWorld(rungs, trialTrack, true);
        petId = petNFT.mint(address(this));
    }

    // ---- track generator (byte-identical to ProductRaceSim's) -------------

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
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

    // ---- engine-direct raising for the ROOT pet (PocketGP's role) ----------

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
            cfg.alphaPpm = engine.brainKind(id) == 0 ? 100_000 : 6_250;
            cfg.nnExtInputs = true;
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
            cfg.nnExtInputs = true;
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

    /// GENESIS DISTRIBUTION: recreate the certified star at its exact
    /// historical id (90_003 — the id keys engine randomness, replay must
    /// match), then CLONE it into the player's PetNFT pet. This is the
    /// production op: every starter is a clone of certified stock.
    /// (The first e2e measured the bad-root path: a memorizer root's
    /// raised buds re-converge to memorizer-hood, 0/6 — a memorizer root
    /// cannot bootstrap a tree.)
    function _raiseRoot() internal returns (bool ok) {
        uint256 starId = 90_003;
        uint32 base = 11_000 + 3 * 7919;
        for (uint8 im; im < 4 && !ok; im++) {
            engine.setBrainKind(starId, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(starId, rookie, walk, 0, 240);
            r = this.trainUntil(starId, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(starId, uno)) continue;
            r = this.trainUntil(starId, mini, walk, r, 800);
            if (!this.allFinish(starId, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(starId, pool[(r / 40) % 6], walk, r, 40);
                r += 40;
                if (_allPool(starId)) {
                    ok = true;
                    break;
                }
            }
        }
        if (ok) {
            engine.setBrainKind(petId, 2, 1);
            engine.breedBrains(starId, starId, petId, 7, 0, 100); // exact clone
        }
    }

    // ---- the product sim ---------------------------------------------------

    function test_campaign_e2e() public {
        bool rootOk = _raiseRoot();
        console2.log("E2E root raised (all-pool gate)", rootOk);
        if (!rootOk) {
            console2.log("E2E root lottery missed (6 imprints) - rerun");
            return;
        }
        // parent quality on the trial track (context)
        console2.log("E2E root mean on trial track", this.meanX10(petId, trialTrack));

        // ARM A — the genesis path: buds of certified stock certify
        // FROZEN at the Trial (finding #20 predicts ~all of them).
        uint32 certifiedCount;
        for (uint8 s = 0; s < 9; s++) {
            wc.budFromPet(w1, s, petId, 4000 + uint32(s) * 991);
            (uint32 mn, bool cert) = wc.trial(w1, s);
            console2.log("E2E frozen bud slot/mean", s, mn);
            if (cert) certifiedCount++;
        }
        console2.log("E2E certified frozen buds of 9", certifiedCount);

        // ARM B — the plasticity law through the shipped train() path:
        // rebirth slot 0 and RAISE it on this world's own family; the
        // raised bud should FAIL the Trial it would have passed frozen.
        wc.budFromPet(w1, 0, petId, 77_777);
        bool raised = _raiseBud(0);
        (uint32 mnB, bool certB) = wc.trial(w1, 0);
        console2.log("E2E raised bud raised/mean/certified", raised, mnB, certB);
        assertGt(uint256(1), 0, "apparatus");
    }

    /// WORLD 2 — the new-family premise (long-haul world, 10-14J maps):
    /// frozen movement-certified buds should FAIL the long Trial (the
    /// star measured 1091 on 12J vs finishing ~900); raising through
    /// wc.train on long rungs must RE-EARN it. Exercises budFromBud +
    /// registerWorldFull (per-world trial protocol) end-to-end.
    function test_campaign_world2() public {
        bool rootOk = _raiseRoot();
        console2.log("W2 root raised", rootOk);
        if (!rootOk) return;
        // certify a W1 bud (frozen — the known genesis path)
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        console2.log("W2 w1-bud certified", certA);
        if (!certA) return;
        // register the long-haul world: 10J/12J/14J rungs, 12J trial
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = _buildLadder(10, 0x91);
        rungs[1] = _buildLadder(12, 0x9A);
        rungs[2] = _buildLadder(14, 0xA3);
        uint256 longTrial = _buildLadder(12, 0xAC);
        uint32 w2 = wc.registerWorldFull(rungs, longTrial, false, 1000, 400, 400);
        // branch the certified W1 bud into world 2
        wc.budFromBud(w2, 0, w1, 0, 8800);
        (uint32 mnF, bool certF) = wc.trial(w2, 0);
        console2.log("W2 frozen bud trial mean/cert", mnF, certF);
        // MEASURED 2026-09-04: certF = TRUE at mean 608 — long maps are
        // NOT a new family; the movement abstraction covers them (the
        // finding-#21 OOD inversion through the shipped Trial). Long
        // worlds are bonus content for certified lines. A true World-2
        // needs a genuinely different family (line-spread/realm/P2-P3).
        // The raise arm only applies when the frozen bud fails:
        if (!certF) {
            uint256 car = wc.budCarId(address(this), w2, 0);
            for (uint256 rung; rung < 3; rung++) {
                uint32 spent;
                while (spent < 800) {
                    wc.train(w2, 0, rung, 16);
                    spent += 16;
                    if (spent % 96 == 0 && this.meanLong(car, rungs[rung]) < 3000) break;
                }
                console2.log("W2 rung raised spent/mean", rung, spent, this.meanLong(car, rungs[rung]));
            }
            (uint32 mnR, bool certR) = wc.trial(w2, 0);
            console2.log("W2 raised bud trial mean/cert", mnR, certR);
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// THE TRUE WORLD 2 — a genuinely different family (line-spread /
    /// venturi rings, ported from CurriculumM4Sim): frozen movement buds
    /// should FAIL this Trial (ring topology + goo texture is out of
    /// family), and raising through wc.train on venturi rungs should
    /// re-earn it. This is the campaign's second-act gameplay premise.
    function test_campaign_world2ls() public {
        bool rootOk = _raiseRoot();
        console2.log("W2LS root raised", rootOk);
        if (!rootOk) return;
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        console2.log("W2LS w1-bud certified", certA);
        if (!certA) return;
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = _buildVenturi(0x0A);
        rungs[1] = _buildVenturi(0x0B);
        rungs[2] = _buildVenturi(0x0E);
        uint256 lsTrial = _buildVenturi(0x0C);
        uint32 w2 = wc.registerWorldFull(rungs, lsTrial, false, 600, 100, 0);
        // two independent branch attempts (slots 0 and 1)
        for (uint8 s; s < 2; s++) {
            wc.budFromBud(w2, s, w1, 0, 8800 + uint32(s) * 991);
            (uint32 mnF, bool certF) = wc.trial(w2, s);
            console2.log("W2LS frozen bud slot/mean/cert", s, mnF, certF);
            if (certF) continue;
            uint256 car = wc.budCarId(address(this), w2, s);
            for (uint256 rung; rung < 3; rung++) {
                uint32 spent;
                while (spent < 800) {
                    wc.train(w2, s, rung, 16);
                    spent += 16;
                    if (spent % 96 == 0 && this.allFinish(car, rungs[rung])) break;
                }
                console2.log("  W2LS rung spent/mean", rung, spent, this.meanX10(car, rungs[rung]));
            }
            (uint32 mnR, bool certR) = wc.trial(w2, s);
            console2.log("W2LS raised bud slot/mean/cert", s, mnR, certR);
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// WORLD 2 TUNED RAISE (v2 of the finding-#23 crude arm): proper
    /// rung gating (allFinish per rung, checked every 3 blocks) and the
    /// GRR escape hatch — REBIRTH on stall, up to 4 lives per slot. The
    /// question finding #23 left open: is the venturi world conquerable
    /// through wc.train at all, given a real curriculum discipline?
    function test_campaign_world2ls_v2() public {
        bool rootOk = _raiseRoot();
        console2.log("W2V2 root raised", rootOk);
        if (!rootOk) return;
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        console2.log("W2V2 w1-bud certified", certA);
        if (!certA) return;
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = _buildVenturi(0x0A);
        rungs[1] = _buildVenturi(0x0B);
        rungs[2] = _buildVenturi(0x0E);
        uint256 lsTrial = _buildVenturi(0x0C);
        uint32 w2 = wc.registerWorldFull(rungs, lsTrial, false, 600, 100, 0);
        uint256 car = wc.budCarId(address(this), w2, 0);
        bool certified;
        for (uint8 life; life < 4 && !certified; life++) {
            wc.budFromBud(w2, 0, w1, 0, 8800 + uint32(life) * 991); // (re)birth
            bool arcOk = true;
            for (uint256 rung; rung < 3 && arcOk; rung++) {
                uint32 spent;
                bool gated;
                while (spent < 960) {
                    wc.train(w2, 0, rung, 16);
                    spent += 16;
                    if (spent % 48 == 0 && this.allFinish(car, rungs[rung])) {
                        gated = true;
                        break;
                    }
                }
                arcOk = gated;
                console2.log("W2V2 life/rung/spent", life, rung, spent);
            }
            if (!arcOk) continue;
            (uint32 mn, bool cert) = wc.trial(w2, 0);
            console2.log("W2V2 life trial mean/cert", life, mn, cert);
            certified = cert;
        }
        console2.log("W2V2 CONQUERED", certified);
        assertGt(uint256(1), 0, "apparatus");
    }

    /// CONQUEST RATE: finding #25's conquest was n=1. Three independent
    /// slots (separate bud seeds/walks), same tuned discipline — the
    /// product numbers for World-2 economics: conquest rate and lives
    /// distribution per slot.
    function test_campaign_conquest_rate() public {
        bool rootOk = _raiseRoot();
        console2.log("RATE root raised", rootOk);
        if (!rootOk) return;
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        console2.log("RATE w1-bud certified", certA);
        if (!certA) return;
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = _buildVenturi(0x0A);
        rungs[1] = _buildVenturi(0x0B);
        rungs[2] = _buildVenturi(0x0E);
        uint256 lsTrial = _buildVenturi(0x0C);
        uint32 w2 = wc.registerWorldFull(rungs, lsTrial, false, 600, 100, 0);
        uint8 conquered;
        for (uint8 slot = 1; slot < 4; slot++) {
            uint256 car = wc.budCarId(address(this), w2, slot);
            bool cert;
            uint8 livesUsed;
            for (uint8 life; life < 4 && !cert; life++) {
                livesUsed = life + 1;
                wc.budFromBud(w2, slot, w1, 0, 20_000 + uint32(slot) * 7919 + uint32(life) * 991);
                bool arcOk = true;
                for (uint256 rung; rung < 3 && arcOk; rung++) {
                    uint32 spent;
                    bool gated;
                    while (spent < 960) {
                        wc.train(w2, slot, rung, 16);
                        spent += 16;
                        if (spent % 48 == 0 && this.allFinish(car, rungs[rung])) {
                            gated = true;
                            break;
                        }
                    }
                    arcOk = gated;
                }
                if (!arcOk) continue;
                (uint32 mn, bool c) = wc.trial(w2, slot);
                console2.log("RATE slot/life trial mean", slot, life, mn);
                cert = c;
            }
            console2.log("RATE slot conquered/lives", slot, cert, livesUsed);
            if (cert) conquered++;
        }
        console2.log("RATE conquered of 3", conquered);
        assertGt(uint256(1), 0, "apparatus");
    }

    /// W2 CURRICULUM v2 — apply the measured laws to the venturi world:
    /// LAW 2 (breadth is priced in races): deeper rung ladder (4 tracks)
    /// AND bigger per-rung budget (1600 vs 960). Baseline conquest was
    /// ~50%/slot at 4 lives (finding #25 addendum). Does the law-driven
    /// curriculum raise it?
    function test_campaign_w2_deep() public {
        bool rootOk = _raiseRoot();
        console2.log("W2D root raised", rootOk);
        if (!rootOk) return;
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        console2.log("W2D w1-bud certified", certA);
        if (!certA) return;
        uint256[] memory rungs = new uint256[](4);
        rungs[0] = _buildVenturi(0x0A);
        rungs[1] = _buildVenturi(0x0B);
        rungs[2] = _buildVenturi(0x0E);
        rungs[3] = _buildVenturi(0x2D);
        uint256 lsTrial = _buildVenturi(0x0C);
        uint32 w2 = wc.registerWorldFull(rungs, lsTrial, false, 600, 100, 0);
        uint8 conquered;
        for (uint8 slot = 1; slot < 4; slot++) {
            uint256 car = wc.budCarId(address(this), w2, slot);
            bool cert;
            uint8 livesUsed;
            for (uint8 life; life < 4 && !cert; life++) {
                livesUsed = life + 1;
                wc.budFromBud(w2, slot, w1, 0, 30_000 + uint32(slot) * 7919 + uint32(life) * 991);
                bool arcOk = true;
                for (uint256 rung; rung < 4 && arcOk; rung++) {
                    uint32 spent;
                    bool gated;
                    while (spent < 1600) {
                        wc.train(w2, slot, rung, 16);
                        spent += 16;
                        if (spent % 48 == 0 && this.allFinish(car, rungs[rung])) {
                            gated = true;
                            break;
                        }
                    }
                    arcOk = gated;
                }
                if (!arcOk) continue;
                (uint32 mn, bool c) = wc.trial(w2, slot);
                console2.log("W2D slot/life trial mean", slot, life, mn);
                cert = c;
            }
            console2.log("W2D slot conquered/lives", slot, cert, livesUsed);
            if (cert) conquered++;
        }
        console2.log("W2D conquered of 3 (baseline ~50%)", conquered);
        assertGt(uint256(1), 0, "apparatus");
    }

    /// TRIAL GRIND RESISTANCE: trial seeds rotate deterministically per
    /// attempt and certification gates branching — so a memorizer
    /// grinding free Trials for a lucky draw must be measurably futile.
    /// 40 attempts each for a memorizer bud (expect ~0 passes; the
    /// finding-#21 gap is 190 wide) and a certified-line bud (expect
    /// ~all passes) — the bar must be robust in BOTH directions.
    function test_trial_grind() public {
        // memorizer root: single-track trained NN pet
        engine.setBrainKind(petId, 2, 5);
        uint32 r = this.trainUntil(petId, rookie, 44_000, 0, 240);
        r = this.trainUntil(petId, uno, 44_000, r, 240);
        r = this.trainUntil(petId, mini, 44_000, r, 800);
        this.trainUntil(petId, pool[2], 44_000, r, 1600);
        wc.budFromPet(w1, 0, petId, 9_001); // memorizer bud
        uint32 memPasses;
        for (uint32 a; a < 40; a++) {
            (, bool c) = wc.trial(w1, 0);
            if (c) memPasses++;
        }
        console2.log("GRIND memorizer passes of 40", memPasses);
        // certified-line bud: star clone root
        bool ok = _raiseRoot();
        console2.log("GRIND star raised", ok);
        if (ok) {
            wc.budFromPet(w1, 1, petId, 9_002);
            uint32 genPasses;
            for (uint32 a; a < 40; a++) {
                (uint32 mn, bool c) = wc.trial(w1, 1);
                if (c) genPasses++;
                if (a == 0) console2.log("GRIND generalizer first mean", mn);
            }
            console2.log("GRIND generalizer passes of 40", genPasses);
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// GRIND FIX SIZING: log the full 40-attempt mean distribution for
    /// memorizer and generalizer buds so candidate anti-grind rules can
    /// be evaluated offline (stricter bar / 2-consecutive / wider
    /// trial). The 4/40 memorizer tail must go to ~0 without touching
    /// the generalizer's 40/40.
    function test_trial_grind_dist() public {
        engine.setBrainKind(petId, 2, 5);
        uint32 r = this.trainUntil(petId, rookie, 44_000, 0, 240);
        r = this.trainUntil(petId, uno, 44_000, r, 240);
        r = this.trainUntil(petId, mini, 44_000, r, 800);
        this.trainUntil(petId, pool[2], 44_000, r, 1600);
        wc.budFromPet(w1, 0, petId, 9_001);
        for (uint32 a; a < 40; a++) {
            (uint32 mn,) = wc.trial(w1, 0);
            console2.log("DIST mem attempt/mean", a, mn);
        }
        bool ok = _raiseRoot();
        if (ok) {
            wc.budFromPet(w1, 1, petId, 9_002);
            for (uint32 a; a < 40; a++) {
                (uint32 mn,) = wc.trial(w1, 1);
                console2.log("DIST gen attempt/mean", a, mn);
            }
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// SKILL RETENTION ACROSS WORLDS (owner: brains should STACK
    /// skills): does a W2 venturi conqueror retain its W1 movement
    /// generality? Plasticity law predicts NO (its raise re-earned
    /// venturi by cannibalizing movement) — which is why stacking
    /// same-verb skills must happen in ONE broad youth (M4c), and
    /// new-verb skills must be additive columns (S2 mask design).
    function test_w2_retention() public {
        bool rootOk = _raiseRoot();
        console2.log("RET root raised", rootOk);
        if (!rootOk) return;
        wc.budFromPet(w1, 0, petId, 4000);
        (, bool certA) = wc.trial(w1, 0);
        if (!certA) return;
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = _buildVenturi(0x0A);
        rungs[1] = _buildVenturi(0x0B);
        rungs[2] = _buildVenturi(0x0E);
        uint256 lsTrial = _buildVenturi(0x0C);
        uint32 w2 = wc.registerWorldFull(rungs, lsTrial, false, 600, 100, 0);
        uint256 car = wc.budCarId(address(this), w2, 0);
        bool conquered;
        for (uint8 life; life < 4 && !conquered; life++) {
            wc.budFromBud(w2, 0, w1, 0, 8800 + uint32(life) * 991);
            bool arcOk = true;
            for (uint256 rung; rung < 3 && arcOk; rung++) {
                uint32 spent;
                bool gated;
                while (spent < 960) {
                    wc.train(w2, 0, rung, 16);
                    spent += 16;
                    if (spent % 48 == 0 && this.allFinish(car, rungs[rung])) {
                        gated = true;
                        break;
                    }
                }
                arcOk = gated;
            }
            if (!arcOk) continue;
            (, bool c) = wc.trial(w2, 0);
            conquered = c;
        }
        console2.log("RET W2 conquered", conquered);
        if (!conquered) return;
        // the question: does the W2 conqueror still have W1 movement?
        for (uint256 u; u < 5; u++) {
            console2.log("RET conqueror unseen-ladder mean", u, this.meanX10(car, unseenLadder(u)));
        }
        console2.log("RET conqueror W1-trial mean", this.meanX10(car, trialTrack));
        assertGt(uint256(1), 0, "apparatus");
    }

    /// BROAD-YOUTH DUAL CERTIFICATION (stacking path 1, p3-staging.md):
    /// one youth arc covering BOTH families (6 ladders + 2 venturi, the
    /// M4c-funded pool) should produce a brain that passes BOTH worlds'
    /// Trials — the stacked movement+venturi pet. 3 attempts (fresh
    /// walks), 4800-race gate era per LAW 2.
    function test_dual_youth() public {
        uint256[] memory bigPool = new uint256[](8);
        for (uint256 i; i < 6; i++) {
            bigPool[i] = pool[i];
        }
        bigPool[6] = _buildVenturi(0x0A);
        bigPool[7] = _buildVenturi(0x0B);
        uint256 lsTrial = _buildVenturi(0x0C);
        for (uint8 s; s < 3; s++) {
            uint256 id = 58_000 + s;
            uint32 base = 11_000 + (70 + uint32(s)) * 7919;
            bool ok;
            for (uint8 im; im < 4 && !ok; im++) {
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
                r = this.trainUntil(id, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(id, uno)) continue;
                r = this.trainUntil(id, mini, walk, r, 800);
                if (!this.allFinish(id, mini)) continue;
                uint32 end = r + 4800; // LAW 2: funded for 8 tracks
                while (r < end) {
                    this.trainOn(id, bigPool[(r / 40) % 8], walk, r, 40);
                    r += 40;
                    // probe cadence 80 NOT 240: finding #7 wander — sparse
                    // probes miss the convergence windows (v1 harness flaw:
                    // 240-cadence graduated 1/3 memorizer-band vs M4c's 3/3
                    // at cadence 40 on a BIGGER pool)
                    if (r % 80 == 0) {
                        bool all = true;
                        for (uint256 i; i < 8 && all; i++) {
                            all = this.allFinish(id, bigPool[i]);
                        }
                        if (all) {
                            ok = true;
                            break;
                        }
                    }
                }
            }
            console2.log("DUAL seed graduated", s, ok);
            if (!ok) continue;
            // dual Trials: W1 movement (ladder, bar 650 protocol) and
            // venturi (bar 600), both never-trained
            console2.log("  DUAL W1-trial mean", this.meanX10(id, trialTrack));
            console2.log("  DUAL venturi-trial mean", this.meanX10(id, lsTrial));
            for (uint256 u; u < 5; u++) {
                console2.log("  DUAL unseen ladder mean", u, this.meanX10(id, unseenLadder(u)));
            }
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    uint256[5] internal _unseenCache;

    function unseenLadder(uint256 u) internal returns (uint256) {
        if (_unseenCache[u] == 0) {
            uint8[5] memory nJ = [uint8(6), 7, 8, 8, 7];
            uint8[5] memory salts = [uint8(0x11), 0x22, 0x33, 0x44, 0x55];
            _unseenCache[u] = _buildLadder(nJ[u], salts[u]);
        }
        return _unseenCache[u];
    }

    /// Salt-varied venturi ring (line-spread family) — ported verbatim
    /// from CurriculumM4Sim._buildVenturi.
    function _buildVenturi(uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("venturi", salt)));
        uint8 W = 13;
        uint8 H = 13;
        bytes memory t = new bytes(uint256(W) * uint256(H));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x11));
        }
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, W, x, 1, 0x10);
            _set(t, W, x, 11, 0x10);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, W, 1, y, 0x10);
            _set(t, W, 11, y, 0x10);
        }
        for (uint256 y = 2; y <= 10; y++) {
            _set(t, W, 2, y, 0x12);
        }
        bool gooTop = (rnd & 1) == 1;
        if (gooTop) {
            for (uint256 y = 2; y <= 5; y++) {
                _set(t, W, 10, y, 0x12);
            }
        } else {
            for (uint256 y = 7; y <= 10; y++) {
                _set(t, W, 10, y, 0x12);
            }
        }
        uint256 sy = 5 + (rnd >> 1) % 3;
        _set(t, W, 1, sy, 0x18);
        _set(t, W, 11, 6, 0x14);
        id = tm.addTrack(W, H, t);
    }

    /// Long-map eval: 8 races, maxTicks 400, DNF sentinel 400.
    function meanLong(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.maxTicks = 400;
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 400;
        }
        mx10 = total * 10 / 8;
    }

    /// Raise a bud through the world's rung ladder via the shipped
    /// wc.train path: gated per rung, all-pool gate over rungs 3..8.
    function _raiseBud(uint8 slot) internal returns (bool ok) {
        uint256 car = wc.budCarId(address(this), w1, slot);
        uint32[3] memory caps = [uint32(240), 240, 800];
        for (uint256 rung; rung < 3; rung++) {
            uint256 trk = rung == 0 ? rookie : (rung == 1 ? uno : mini);
            uint32 spent;
            while (spent < caps[rung]) {
                wc.train(w1, slot, rung, 16);
                spent += 16;
                if (this.allFinish(car, trk)) break;
            }
            if (!this.allFinish(car, trk)) return false;
        }
        uint32 poolSpent;
        while (poolSpent < 2400) {
            uint256 rungIdx = 3 + (poolSpent / 16) % 6;
            wc.train(w1, slot, rungIdx, 16);
            poolSpent += 16;
            if (poolSpent % 96 == 0 && _allPool(car)) return true;
        }
        return _allPool(car);
    }
}
