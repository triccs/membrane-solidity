// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CALL GAS SIM — research harness (sims profile, lane w4-trial-gas,
// research/campaign-trials.md §25): per-TRANSACTION gas of every player call
// on the REAL stack (StackHarness = DeployStack + RegisterWorlds + the
// starters + RegisterDailies), with CERTIFIED NN brains: the shipped daily
// ghosts (script/data/daily-ghosts.json — a certified bud of each world, kind 2
// on W1/W2/W5/W6, kind 3 on W3/W4) loaded into the player's buds.
//   1. W1: a Genesis starter -> budFromPet(W1) -> the W1 ghost's weights ->
//      probe every rung until it graduates -> trial() until certified.
//   2. W2..W6: budFromBud(W1) (W3/W4 PROMOTED to kind 3) -> the world's ghost
//      weights -> probe every rung -> retain(W1) -> trial().
//   3. DAYS days: rollDaily, claimDaily, commitDailyWager + settleDailyWager,
//      and (W1-W4) challengeWorldGhost + settleWorldGhost, per world.
//   4. train(1) / train(16) on a fresh W1 bud (kind 2) and a fresh W4 bud
//      (kind 3) — reported for the owner (out of the per-call scope).
// Output:
//   CALL|w|kind|call|n|gas        (probe: n = races run; trial: n = certified)
//   DAILY|w|kind|day|roll|claim|commit|settle|chal|settleT

import {Test, console2} from "forge-std/Test.sol";
import {StackHarness} from "./StackHarness.sol";
import {GhostImport} from "../script/GhostImport.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {Genesis} from "../src/Genesis.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

contract CallGasSim is Test {
    StackHarness h;
    QRaceEngine engine;
    WorldCampaign wc;
    WorldLoops wl;
    Genesis genesis;
    MockUSDC usdc;
    uint32[6] W;

    address constant P = address(0xC0FFEE);

    function setUp() public {
        vm.warp(20_830 days + 3_600);
        vm.roll(1000);
        h = new StackHarness();
        h.deploy();
        W = h.registerWorlds();
        h.importStarters(vm.readFile("script/data/genesis-stars.json"));
        h.registerDailies(W, vm.readFile(GhostImport.DATA_PATH));
        engine = h.c_engine();
        wc = h.c_wc();
        wl = h.c_wl();
        genesis = h.c_genesis();
        usdc = h.c_usdc();
        h.grantEngineCaller(address(this));
        h.grantBytesMinter(address(this));
        h.c_token().mint(P, 1_000_000); // wager stakes (1 BYTES each) whatever the dailies paid
        usdc.mint(P, 1_000e6);
        vm.startPrank(P);
        usdc.approve(address(genesis), type(uint256).max);
        usdc.approve(address(wc), type(uint256).max);
        vm.stopPrank();
    }

    function _log(uint256 wi, uint8 kind, string memory call, uint256 n, uint256 gas) internal pure {
        console2.log(
            string.concat(
                "CALL|", vm.toString(wi + 1), "|", vm.toString(kind), "|", call, "|", vm.toString(n), "|", vm.toString(gas)
            )
        );
    }

    /// Load world wi's daily ghost brain into the player's slot-`slot` bud.
    function _ghostInto(uint256 wi, uint8 slot) internal returns (uint8 kind) {
        uint256 g = GhostImport.carIdOf(GhostImport.GHOST_CAR_BASE_DEFAULT, wi + 1);
        uint256[] memory words;
        (kind, words) = engine.getNNBrain(g);
        (,,,, uint256 bud) = wc.budInfo(P, W[wi], slot);
        require(engine.brainKind(bud) == kind, "kind");
        engine.setNNBrainWeights(bud, words);
    }

    /// Graduate every rung by probing (eval only), retain W1 when armed, then
    /// the Trial; logs every call's gas. Returns certified.
    function _raise(uint256 wi, uint8 kind) internal returns (bool cert) {
        uint32 w = W[wi];
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(w);
        for (uint256 r; r < rungs.length; r++) {
            bool gr;
            for (uint256 a; a < 12 && !gr; a++) {
                uint256 g0 = gasleft();
                vm.prank(P);
                bool ok;
                uint16[] memory st;
                (ok, gr, st,) = wc.probe(w, 0, r);
                _log(wi, kind, ok ? "probe+" : "probe-", st.length, g0 - gasleft());
            }
            if (!gr) return false;
        }
        (uint64 lin,,, uint8 rr,,,) = wc.lineageOf(P, w, 0);
        if (rr != 0 && lin != 0) {
            bool rec;
            for (uint256 a; a < 6 && !rec; a++) {
                uint256 g0 = gasleft();
                vm.prank(P);
                (bool ok, bool rc, uint16[] memory st,) = wc.retain(w, 0, W[0]);
                rec = rc;
                _log(wi, kind, ok ? "retain+" : "retain-", st.length, g0 - gasleft());
            }
            if (!rec) return false;
        }
        for (uint256 a; a < 6 && !cert; a++) {
            uint256 g0 = gasleft();
            vm.prank(P);
            (, cert) = wc.trial(w, 0);
            _log(wi, kind, cert ? "trial+" : "trial-", a + 1, g0 - gasleft());
        }
    }

    function _day(uint256 wi, uint8 kind, uint256 day) internal {
        uint32 w = W[wi];
        uint256[6] memory g;
        uint256 g0 = gasleft();
        wl.rollDaily(w);
        g[0] = g0 - gasleft();
        g0 = gasleft();
        vm.prank(P);
        wl.claimDaily(w, 0);
        g[1] = g0 - gasleft();
        g0 = gasleft();
        vm.prank(P);
        wl.commitDailyWager(w, 0, 1);
        g[2] = g0 - gasleft();
        (,,, uint64 tb,,,,,) = wl.dailyWagers(P);
        vm.roll(uint256(tb) + 1);
        g0 = gasleft();
        wl.settleDailyWager(P);
        g[3] = g0 - gasleft();
        if (wl.worldGhostLive(w)) {
            g0 = gasleft();
            vm.prank(P);
            wl.challengeWorldGhost(w, 0, 1);
            g[4] = g0 - gasleft();
            (,,, tb,,,,,) = wl.ghostCommits(P);
            vm.roll(uint256(tb) + 1);
            g0 = gasleft();
            wl.settleWorldGhost(P);
            g[5] = g0 - gasleft();
        }
        console2.log(
            string.concat(
                "DAILY|", vm.toString(wi + 1), "|", vm.toString(kind), "|", vm.toString(day), "|", vm.toString(g[0]), "|",
                vm.toString(g[1]), "|", string.concat(vm.toString(g[2]), "|", vm.toString(g[3]), "|", vm.toString(g[4]), "|", vm.toString(g[5]))
            )
        );
    }

    function test_calls() public {
        uint256 pet = _starterPet();
        vm.prank(P);
        wc.budFromPet(W[0], 0, pet, 11);
        uint8 k1 = _ghostInto(0, 0);
        require(_raise(0, k1), "W1 ghost brain certifies");
        uint8[6] memory kinds;
        kinds[0] = k1;
        for (uint256 wi = 1; wi < 6; wi++) {
            vm.prank(P);
            wc.budFromBud(W[wi], 0, W[0], 0, uint32(100 + wi));
            kinds[wi] = _ghostInto(wi, 0);
            bool c = _raise(wi, kinds[wi]);
            console2.log(string.concat("CERT|", vm.toString(wi + 1), "|", c ? "1" : "0"));
        }
        uint256 days_ = vm.envOr("CG_DAYS", uint256(10));
        uint256 t0 = block.timestamp; // via-IR may fold repeated block.timestamp reads: warp from a local
        for (uint256 d; d < days_; d++) {
            vm.warp(t0 + (d + 1) * 1 days);
            for (uint256 wi; wi < 6; wi++) _day(wi, kinds[wi], d);
        }
        if (vm.envOr("CG_TRAIN", uint256(1)) != 0) {
            _train(0, pet);
            _train(3, pet);
        }
    }

    function _starterPet() internal returns (uint256 pet) {
        vm.prank(P);
        pet = genesis.mintStarter(1);
    }

    /// train(1) and train(16) on a fresh slot-1 bud (W1: from the pet; W3/W4:
    /// from the certified W1 bud, promoted). Rung 0, the world's own cfg.
    function _train(uint256 wi, uint256 pet) internal {
        uint32 w = W[wi];
        vm.prank(P);
        if (wi == 0) wc.budFromPet(w, 1, pet, 7);
        else wc.budFromBud(w, 1, W[0], 0, 7);
        (,,,, uint256 bud) = wc.budInfo(P, w, 1);
        uint8 kind = engine.brainKind(bud);
        uint256 g0 = gasleft();
        vm.prank(P);
        wc.train(w, 1, 0, 1);
        _log(wi, kind, "train1", 1, g0 - gasleft());
        g0 = gasleft();
        vm.prank(P);
        wc.train(w, 1, 0, 15);
        _log(wi, kind, "train15", 15, g0 - gasleft());
    }
}
