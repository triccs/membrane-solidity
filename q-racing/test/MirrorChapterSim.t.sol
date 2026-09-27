// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// M5 FLASH-CARD CHAPTER ON THE PRODUCT PATH — research harness, not a
// regression test (filename ends in Sim.t.sol: excluded from the default suite).
//
// Question: does the SHIPPED rung type (MirrorChapter bound to a WorldCampaign
// world, registered by script/WorldBuilder.buildM5) reproduce finding #14's
// readers — "readers arise ~8-25%/walk" — when a player drives it exactly as
// the product allows: bud -> raise the rookie rung (wc.train, gated) ->
// flash cards (mc.trainChapter, 8-race alternating blocks, arc continues the
// youth arc) -> quality exam (mc.passChapter, both mirrors <= 115) ->
// RE-IMPRINT (rebirth into the same slot) on a non-reader, up to 4 imprints.
// Recipe mirrors Gate3FinalSim.test_g3mirror_probe (rookie trainUntil cap 240,
// flash cards up to 1600 races probed every 40, bar 115).
//
// Output: "M5CH seed=.. imprint=.. races=.. reader=.. L=.. R=.." lines, and for
// the FIRST reader found the bud's NN words are written to
// test/fixtures/m5-reader-slot<N>.json (+ the slot/generation that produced it) so the
// default-suite regression (test/M5Chapter.t.sol) can load the exact reader
// into the SAME bud carId (same deployer layout) without re-training.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-contract MirrorChapterSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {M5Fixture} from "./M5Chapter.t.sol";

contract MirrorChapterSim is M5Fixture {
    function _rookieGated(uint8 slot) internal returns (uint32 r) {
        // Gate3 trainUntilT(rookie, cap 240): 40-race blocks until it finishes.
        while (r < 240) {
            for (uint32 k; k < 40; k += 16) wc.train(w1, slot, 0, k + 16 > 40 ? 8 : 16);
            r += 40;
            if (this.probe(slot, rookie) < 1000) break;
        }
    }

    function _flash(uint8 slot) internal returns (bool ok, uint32 r, uint32 a, uint32 b) {
        while (r < 1600) {
            for (uint32 k; k < 40; k += 16) mc.trainChapter(cid, w1, slot, 0, k + 16 > 40 ? 8 : 16);
            r += 40;
            (a, b, ok) = mc.passChapter(cid, w1, slot);
            if (ok) break;
        }
    }

    function _seed(uint8 slot, bool dump) internal returns (bool reader) {
        for (uint8 im; im < 4 && !reader; im++) {
            // imprint 0 = first bud; later imprints = REBIRTH (the product's
            // re-imprint): a fresh mutation draw + fresh chapter record.
            wc.budFromPet(w1, slot, petId, uint32(0x61B0) + uint32(slot) * 977 + uint32(im) * 101);
            uint32 rr = _rookieGated(slot);
            (bool ok, uint32 fr, uint32 a, uint32 b) = _flash(slot);
            reader = ok;
            console2.log(
                string.concat(
                    "M5CH slot=", vm.toString(uint256(slot)), " imprint=", vm.toString(uint256(im)),
                    " rookie=", vm.toString(uint256(rr)), " flash=", vm.toString(uint256(fr)),
                    " reader=", ok ? "YES" : "no", " L=", vm.toString(uint256(a)), " R=", vm.toString(uint256(b))
                )
            );
        }
        if (reader && dump) _dump(slot);
    }

    function _dump(uint8 slot) internal {
        (,,,, uint256 carId) = wc.budInfo(address(this), w1, slot);
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(carId);
        string memory o = "m5";
        vm.serializeUint(o, "slot", slot);
        vm.serializeUint(o, "kind", kind);
        vm.serializeUint(o, "generation", wc.budGeneration(address(this), w1, slot));
        string memory json = vm.serializeUint(o, "words", words);
        vm.writeJson(json, string.concat("test/fixtures/m5-reader-slot", vm.toString(uint256(slot)), ".json"));
        console2.log("M5CH fixture written for slot", slot);
    }

    function test_m5chapter_a() public { _range(0, 2); }
    function test_m5chapter_b() public { _range(2, 4); }
    function test_m5chapter_c() public { _range(4, 6); }
    function test_m5chapter_d() public { _range(6, 9); }

    function _range(uint8 lo, uint8 hi) internal {
        uint8 readers;
        for (uint8 s = lo; s < hi; s++) {
            if (_seed(s, true)) readers++;
        }
        console2.log("M5CH SHARD readers", readers, "of", hi - lo);
        assertGt(uint256(hi), 0, "apparatus");
    }
}
