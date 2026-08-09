// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {LqProfileRegistryHarness} from "../../contracts/test-harness/LqProfileRegistryHarness.sol";

/// @title  LqProfileGas  (PORT-ONLY — HP-54 gas profiling, no Rust analogue)
/// @notice Parameterized gas benchmarks for the pinned "Storage Layout A:
///         eager cross-tier total updates" of the LiquidationQueue profile
///         system. Produces the empirical registry-cap C verdict (HP-52b).
///
/// @dev    Every measured op runs in its OWN tx against a FRESH harness whose
///         storage was seeded NON-ZERO in a prior tx (setup call). So each
///         gasleft() delta reflects the steady-state liquidation cost:
///         cold-on-first-touch SLOADs (real for a liquidation tx) + warm
///         SSTORE_RESET writes (not zero-init, not refund-to-zero).
///
///         Grid:
///           C    ∈ {8, 16, 32, 48, 64}   (registry cap; §A11 pin 32)
///           legs ∈ {1, 2, 4}             (assets a profile elects)
///           walk = 5 tiers               (HP-6 multi-tier withdraw walk)
contract LqProfileGasTest is Test {
    uint256 constant TARGET_ASSET = 0;
    uint256 constant TARGET_TIER = 0;
    uint256 constant PRINCIPAL_EACH = 1e24; // large so no slot zeroes out
    uint256 constant NATIVE_TOTAL = 5e24;
    uint256 constant CONSUME = 1e21; // small relative to totals

    uint256[5] Cs = [uint256(8), 16, 32, 48, 64];
    uint256[3] LEGS = [uint256(1), 2, 4];

    // -----------------------------------------------------------------
    // Fresh, seeded harness for the single-slot event-loop benchmark.
    // -----------------------------------------------------------------
    function _freshEventHarness(uint256 C, uint256 legs) internal returns (LqProfileRegistryHarness h, uint256 slot) {
        h = new LqProfileRegistryHarness();
        slot = h.slotKey(TARGET_ASSET, TARGET_TIER);
        h.seedNative(slot, NATIVE_TOTAL);
        h.seedProfiles(slot, C, legs, PRINCIPAL_EACH);
    }

    // =================================================================
    // BENCHMARK 1 — event loop, full grid C × legs.
    // =================================================================
    function test_Gas_EventLoop_Grid() public {
        console2.log("=== BENCHMARK 1: liquidation event loop (gas per event) ===");
        console2.log("rows = C, cols = legs {1,2,4}");
        for (uint256 ci = 0; ci < Cs.length; ++ci) {
            uint256 C = Cs[ci];
            uint256 g1 = _measureEvent(C, 1);
            uint256 g2 = _measureEvent(C, 2);
            uint256 g4 = _measureEvent(C, 4);
            console2.log("C=", C);
            console2.log("   legs=1 gas:", g1);
            console2.log("   legs=2 gas:", g2);
            console2.log("   legs=4 gas:", g4);
        }
    }

    function _measureEvent(uint256 C, uint256 legs) internal returns (uint256 gasUsed) {
        (LqProfileRegistryHarness h, uint256 slot) = _freshEventHarness(C, legs);
        uint256 g0 = gasleft();
        h.liquidationEvent(slot, CONSUME);
        gasUsed = g0 - gasleft();
    }

    // =================================================================
    // BENCHMARK 2 — HP-6 withdraw walk over 5 tiers × C × legs.
    // Each of the 5 tiers is a full slot with C profiles of `legs` legs.
    // =================================================================
    function test_Gas_WithdrawWalk_Grid() public {
        console2.log("=== BENCHMARK 2: withdraw walk (5 tiers) gas ===");
        uint256 walk = 5;
        for (uint256 ci = 0; ci < Cs.length; ++ci) {
            uint256 C = Cs[ci];
            uint256 g1 = _measureWalk(C, 1, walk);
            uint256 g2 = _measureWalk(C, 2, walk);
            uint256 g4 = _measureWalk(C, 4, walk);
            console2.log("C=", C);
            console2.log("   legs=1 gas:", g1);
            console2.log("   legs=2 gas:", g2);
            console2.log("   legs=4 gas:", g4);
        }
    }

    function _measureWalk(uint256 C, uint256 legs, uint256 walk) internal returns (uint256 gasUsed) {
        LqProfileRegistryHarness h = new LqProfileRegistryHarness();
        // seed `walk` consecutive tiers on TARGET_ASSET, each full with C profiles.
        for (uint256 tier = 0; tier < walk; ++tier) {
            uint256 slot = h.slotKey(TARGET_ASSET, tier);
            h.seedNative(slot, NATIVE_TOTAL);
            h.seedProfiles(slot, C, legs, PRINCIPAL_EACH);
        }
        uint256 g0 = gasleft();
        h.withdrawWalk(TARGET_ASSET, walk, CONSUME);
        gasUsed = g0 - gasleft();
    }

    // =================================================================
    // BENCHMARK 3 — HP-52b register-with-displacement (eviction) cost,
    // as a function of C (scan the full registry for the smallest).
    // =================================================================
    function test_Gas_Eviction_Grid() public {
        console2.log("=== BENCHMARK 3: register-with-displacement (eviction) gas ===");
        for (uint256 ci = 0; ci < Cs.length; ++ci) {
            uint256 C = Cs[ci];
            // legs=4 incumbents so the paused leg's array walk is realistic.
            uint256 g = _measureEviction(C, 4);
            console2.log("C=", C);
            console2.log("   eviction gas:", g);
        }
    }

    function _measureEviction(uint256 C, uint256 legs) internal returns (uint256 gasUsed) {
        (LqProfileRegistryHarness h, uint256 slot) = _freshEventHarness(C, legs);
        uint256 g0 = gasleft();
        h.registerWithDisplacement(slot, PRINCIPAL_EACH * 2);
        gasUsed = g0 - gasleft();
        // registry stays size C (swap-in, not append).
        assertEq(h.registryLength(slot), C, "registry must stay size C after displacement");
    }

    // =================================================================
    // Correctness smoke: the harness actually mutates the state it claims.
    // =================================================================
    function test_Harness_MutatesState() public {
        (LqProfileRegistryHarness h, uint256 slot) = _freshEventHarness(8, 4);
        uint256 before = h.profilePrincipal(0);
        h.liquidationEvent(slot, CONSUME);
        assertLt(h.profilePrincipal(0), before, "principal must shrink on event");
    }
}
