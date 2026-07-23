// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LqProfileRegistry, ILqPot} from "../../contracts/LqProfileRegistry.sol";
import {MembraneAccessControl} from "../../contracts/lib/AccessControl.sol";

/// @notice Mock escrow pot (HP-51). `usableCdt()` returns a settable balance so
///         tests can drain it mid-fill and prove the virtual clamp deflates.
contract MockPot is ILqPot {
    uint256 public bal;

    function set(uint256 v) external {
        bal = v;
    }

    function usableCdt() external view returns (uint256) {
        return bal;
    }
}

/// @title  LqProfileRegistry unit tests (PORT-ONLY — HP-50/51/52/52b/53)
/// @notice Covers: eager cross-asset depletion, virtual pot clamp, displacement
///         (evict smallest / freeze / dedupe / re-elect), native exemption, and
///         within-cohort Liquity product/sum member recovery.
contract LqProfileRegistryTest is Test {
    LqProfileRegistry internal reg;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    bytes32 internal constant BTC = bytes32("BTC");
    bytes32 internal constant ETH = bytes32("ETH");

    function setUp() public {
        reg = new LqProfileRegistry(OWNER, GOV);
        vm.prank(OWNER);
        reg.setLiquidator(address(this)); // G10: this test drives liquidation
    }

    function test_g10_liquidationGatedToLiquidator() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.liquidationEvent(bytes32("BTC"), 1, 1);
    }

    // ---- helpers -----------------------------------------------------

    function _combo2(bytes32 a0, uint256 t0, bytes32 a1, uint256 t1)
        internal
        pure
        returns (bytes32[] memory assets, uint256[] memory tiers)
    {
        assets = new bytes32[](2);
        tiers = new uint256[](2);
        // strictly ascending asset order required by the contract
        if (a0 < a1) {
            assets[0] = a0;
            tiers[0] = t0;
            assets[1] = a1;
            tiers[1] = t1;
        } else {
            assets[0] = a1;
            tiers[0] = t1;
            assets[1] = a0;
            tiers[1] = t0;
        }
    }

    function _combo1(bytes32 a, uint256 t) internal pure returns (bytes32[] memory assets, uint256[] memory tiers) {
        assets = new bytes32[](1);
        tiers = new uint256[](1);
        assets[0] = a;
        tiers[0] = t;
    }

    // =================================================================
    // Eager cross-asset depletion (HP-50 hard core)
    // =================================================================

    /// @notice A profile electing BTC@1 and ETH@1: liquidating the BTC leg must
    ///         shrink the belief on the ETH leg by the same amount.
    function test_eager_cross_asset_depletion() public {
        (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 1, ETH, 1);
        uint256 id = reg.registerProfile(a, t, 0, 1000);

        assertEq(reg.beliefOf(BTC, 1), 1000, "btc belief seeded");
        assertEq(reg.beliefOf(ETH, 1), 1000, "eth belief seeded");

        uint256 c = reg.liquidateProfile(id, BTC, 400);
        assertEq(c, 400, "consumed 400 on BTC");

        // BOTH legs shrink — the shared principal fell to 600.
        assertEq(reg.beliefOf(BTC, 1), 600, "btc belief depleted");
        assertEq(reg.beliefOf(ETH, 1), 600, "eth belief depleted (cross-asset)");
        (uint256 prin,,,,) = reg.getProfile(id);
        assertEq(prin, 600, "principal depleted once");

        // Never-overstate holds on the untouched leg.
        assertLe(reg.beliefOf(ETH, 1), reg.trueContribOf(ETH, 1), "no overstate ETH");
        assertLe(reg.beliefOf(BTC, 1), reg.trueContribOf(BTC, 1), "no overstate BTC");
    }

    // =================================================================
    // Virtual pot clamp (HP-51)
    // =================================================================

    /// @notice A drained internal pot deflates a virtual fill to a partial fill,
    ///         never a phantom fill; pot stays >= 0.
    function test_virtual_pot_clamp_internal() public {
        (bytes32[] memory a, uint256[] memory t) = _combo1(BTC, 1);
        uint256 id = reg.registerProfile(a, t, 1, 1000); // VIRT

        // pot funded to 500 → usable = 500 * 80% = 400.
        reg.fundPot(500);
        uint256 c = reg.liquidateProfile(id, BTC, 1000); // wants 1000
        assertEq(c, 400, "clamped to pot*usableFraction");
        assertEq(reg.pot(), 100, "pot drawn by 400, never negative");
        assertEq(reg.potDrawn(), 400);
        assertEq(reg.physConsumed(), 0, "virtual fill draws pot, not phys");

        // Fully drain: usable now 100*80% = 80.
        uint256 c2 = reg.liquidateProfile(id, BTC, 1000);
        assertEq(c2, 80, "second fill clamped again");
        assertEq(reg.pot(), 20);
    }

    /// @notice The external ILqPot, when wired, is taken as the more
    ///         conservative live view (never overstate).
    function test_virtual_pot_clamp_external() public {
        MockPot mp = new MockPot();
        vm.prank(OWNER);
        reg.initialize(address(mp));

        (bytes32[] memory a, uint256[] memory t) = _combo1(BTC, 1);
        uint256 id = reg.registerProfile(a, t, 1, 1000);
        reg.fundPot(10_000); // internal generous

        mp.set(300); // external says only 300 raw usable → 240 after 80%
        uint256 c = reg.liquidateProfile(id, BTC, 1000);
        assertEq(c, 240, "external live pot clamps the fill");
    }

    // =================================================================
    // Displacement (HP-52b): evict smallest, freeze, dedupe, re-elect
    // =================================================================

    /// @notice With C incumbents on a slot, a bigger newcomer displaces the
    ///         smallest: the smallest's leg pauses (zero depth), all others
    ///         live, the newcomer joins.
    function test_displacement_evicts_smallest() public {
        uint256 CAP = reg.C();
        // Fill BTC@1 with CAP incumbents of ascending principal.
        uint256 smallestId;
        for (uint256 i = 0; i < CAP; ++i) {
            // Each profile shares the BTC@1 slot but has a UNIQUE second leg so
            // the dedupe combo-hash differs.
            bytes32 uniq = bytes32(uint256(0xE70000) + i);
            (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 1, uniq, 1);
            uint256 amt = 100 + i; // strictly ascending → id 0 is smallest
            uint256 id = reg.registerProfile(a, t, 0, amt);
            if (i == 0) smallestId = id;
        }
        assertEq(reg.slotRegistryLength(BTC, 1), CAP, "slot full at C");
        uint256 depthBefore = reg.beliefOf(BTC, 1);

        // Newcomer bigger than the smallest (100) displaces it.
        bytes32 uniqN = bytes32(uint256(0xE70000) + 999);
        (bytes32[] memory an, uint256[] memory tn) = _combo2(BTC, 1, uniqN, 1);
        reg.registerProfile(an, tn, 0, 5000);

        assertEq(reg.slotRegistryLength(BTC, 1), CAP, "still capped at C");
        // depth = old - smallest(100) + newcomer(5000)
        assertEq(reg.beliefOf(BTC, 1), depthBefore - 100 + 5000, "smallest depth swapped out");

        // The displaced profile's BTC leg is frozen (inactive), but its OTHER
        // leg stays live.
        (,,, uint256 legCount,) = reg.getProfile(smallestId);
        assertEq(legCount, 2);
        bool btcActive;
        bool otherActive;
        for (uint256 i = 0; i < legCount; ++i) {
            (bytes32 la,, bool active) = reg.getProfileLeg(smallestId, i);
            if (la == BTC) btcActive = active;
            else otherActive = active;
        }
        assertFalse(btcActive, "displaced BTC leg frozen");
        assertTrue(otherActive, "other leg still live");

        // Never-overstate still holds.
        assertLe(reg.beliefOf(BTC, 1), reg.trueContribOf(BTC, 1));
    }

    /// @notice A newcomer that cannot outgrow the smallest incumbent starts
    ///         paused on that slot (zero depth), other legs live.
    function test_displacement_loser_starts_paused() public {
        uint256 CAP = reg.C();
        for (uint256 i = 0; i < CAP; ++i) {
            bytes32 uniq = bytes32(uint256(0xE70000) + i);
            (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 1, uniq, 1);
            reg.registerProfile(a, t, 0, 1000 + i);
        }
        uint256 depthBefore = reg.beliefOf(BTC, 1);

        // Newcomer smaller than every incumbent (min is 1000): cannot win.
        bytes32 uniqN = bytes32(uint256(0xE70000) + 999);
        (bytes32[] memory an, uint256[] memory tn) = _combo2(BTC, 1, uniqN, 1);
        uint256 loserId = reg.registerProfile(an, tn, 0, 10);

        assertEq(reg.beliefOf(BTC, 1), depthBefore, "no depth added by loser");
        // BTC leg paused; other leg (had room) is active.
        (,,, uint256 legCount,) = reg.getProfile(loserId);
        bool btcActive = true;
        for (uint256 i = 0; i < legCount; ++i) {
            (bytes32 la,, bool active) = reg.getProfileLeg(loserId, i);
            if (la == BTC) btcActive = active;
        }
        assertFalse(btcActive, "loser BTC leg starts paused");
    }

    /// @notice Duplicate combos are rejected (HP-52b dedupe).
    function test_dedupe_rejects_duplicate_combo() public {
        (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 1, ETH, 2);
        reg.registerProfile(a, t, 0, 100);
        (bytes32[] memory a2, uint256[] memory t2) = _combo2(BTC, 1, ETH, 2);
        vm.expectRevert(LqProfileRegistry.DuplicateCombo.selector);
        reg.registerProfile(a2, t2, 0, 200);
    }

    /// @notice Re-elect guards (HP-52b, lq_profiles.qnt:349-372). NOTE: in v1
    ///         the Quint action set has NO leave/withdraw, so a full slot never
    ///         reopens room — the happy re-entry path is unreachable by
    ///         construction and its guard (`NoRoom`) always fires for a paused
    ///         leg. This test asserts every reachable guard branch.
    function test_reelect_guards() public {
        uint256 CAP = reg.C();
        for (uint256 i = 0; i < CAP; ++i) {
            bytes32 uniq = bytes32(uint256(0xABC0000) + i);
            (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 3, uniq, 1);
            reg.registerProfile(a, t, 0, 1000 + i);
        }
        bytes32 uniqN = bytes32(uint256(0xABC0000) + 999);
        (bytes32[] memory an, uint256[] memory tn) = _combo2(BTC, 3, uniqN, 1);
        uint256 loserId = reg.registerProfile(an, tn, 0, 10); // paused on BTC@3

        // Paused leg, but slot is full → NoRoom (the unreachable-happy guard).
        vm.expectRevert(LqProfileRegistry.NoRoom.selector);
        reg.reelect(loserId, BTC);

        // Re-electing an already-active leg → LegNotPaused.
        (bytes32[] memory a1, uint256[] memory t1) = _combo1(bytes32("SOL"), 1);
        uint256 pid = reg.registerProfile(a1, t1, 0, 777); // SOL@1 has room, active
        vm.expectRevert(LqProfileRegistry.LegNotPaused.selector);
        reg.reelect(pid, bytes32("SOL"));

        // Unknown leg → LegNotElected.
        vm.expectRevert(LqProfileRegistry.LegNotElected.selector);
        reg.reelect(pid, bytes32("DOGE"));
    }

    // =================================================================
    // Native exemption (HP-53): never evicted, always counted
    // =================================================================

    function test_native_never_evicted_and_counted() public {
        reg.seedNative(BTC, 1, 5000);
        // Fill the profile registry to C on BTC@1.
        uint256 CAP = reg.C();
        for (uint256 i = 0; i < CAP; ++i) {
            bytes32 uniq = bytes32(uint256(0xDDD0000) + i);
            (bytes32[] memory a, uint256[] memory t) = _combo2(BTC, 1, uniq, 1);
            reg.registerProfile(a, t, 0, 100 + i);
        }
        // Native depth survives regardless of profile registry churn.
        assertEq(reg.nativeTotalOf(BTC, 1), 5000, "native uncapped & counted");
        assertGe(reg.beliefOf(BTC, 1), reg.nativeTotalOf(BTC, 1), "belief >= native (never-evicted)");

        // Liquidating native is a single aggregate update.
        uint256 c = reg.liquidateNative(BTC, 1, 2000);
        assertEq(c, 2000);
        assertEq(reg.nativeTotalOf(BTC, 1), 3000);
        assertGe(reg.beliefOf(BTC, 1), reg.nativeTotalOf(BTC, 1));
    }

    // =================================================================
    // Within-cohort Liquity product/sum (HP-52 member accounting)
    // =================================================================

    /// @notice Two members share one profile cohort. A liquidation decays the
    ///         cohort product; each member's LIVE principal shrinks pro-rata,
    ///         and Σ live members <= profile principal (understatement-safe).
    function test_cohort_product_sum_member_recovery() public {
        (bytes32[] memory a, uint256[] memory t) = _combo1(BTC, 1);
        uint256 id = reg.registerProfile(a, t, 0, 1000); // member 0: deposit 1000
        reg.deposit(id, 1000); // member 1: deposit 1000, joins at current P

        assertEq(reg.memberCount(), 2);
        (uint256 prin,,,,) = reg.getProfile(id);
        assertEq(prin, 2000);
        assertEq(reg.memberLivePrincipal(0), 1000, "m0 live = deposit pre-loss");
        assertEq(reg.memberLivePrincipal(1), 1000, "m1 live = deposit pre-loss");

        // Consume 500 of the 2000 aggregate (25% loss).
        reg.liquidateProfile(id, BTC, 500);
        (prin,,,,) = reg.getProfile(id);
        assertEq(prin, 1500, "aggregate down to 1500");

        uint256 m0 = reg.memberLivePrincipal(0);
        uint256 m1 = reg.memberLivePrincipal(1);
        // Each member loses 25% → ~750 each.
        assertApproxEqAbs(m0, 750, 1, "m0 pro-rata loss");
        assertApproxEqAbs(m1, 750, 1, "m1 pro-rata loss");
        // Understatement-safe: Σ live <= aggregate principal.
        assertLe(m0 + m1, prin, "sum(live) <= principal (floor)");
    }

    // =================================================================
    // Access control wiring
    // =================================================================

    function test_initialize_is_one_shot_owner_only() public {
        vm.expectRevert(); // NotOwner
        reg.initialize(address(0));

        vm.prank(OWNER);
        reg.initialize(address(0));

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        reg.initialize(address(0));
    }

    // =================================================================
    // W6 F1 — external-pot mode (fills draw against usableCdt, no internal
    // decrement) + Stage 2a aggregate virtual seed (`seedVirtual`)
    // =================================================================

    /// @notice `seedVirtual` is gated to the wired virtualSeeder (SET-ONCE).
    function test_seedVirtual_authAndSetOnce() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(LqProfileRegistry.NotVirtualSeeder.selector);
        reg.seedVirtual(BTC, 1, 100);

        // owner-only setter
        vm.expectRevert();
        reg.setVirtualSeeder(address(this));
        vm.prank(OWNER);
        reg.setVirtualSeeder(address(this));

        // SET-ONCE
        vm.prank(OWNER);
        vm.expectRevert(LqProfileRegistry.SeederAlreadyWired.selector);
        reg.setVirtualSeeder(address(0xCAFE));
    }

    /// @notice The aggregate seed grows/shrinks the slot's virtual depth as
    ///         elections toggle; never-overstate holds throughout.
    function test_seedVirtual_aggregateGrowShrink() public {
        vm.prank(OWNER);
        reg.setVirtualSeeder(address(this));

        // First positive seed lazily creates the (BTC,1) aggregate VIRT profile.
        reg.seedVirtual(BTC, 1, 1000);
        assertEq(reg.beliefOf(BTC, 1), 1000, "belief seeded");
        assertLe(reg.beliefOf(BTC, 1), reg.trueContribOf(BTC, 1), "no overstate");

        // Another election at the same slot grows the SAME aggregate profile.
        reg.seedVirtual(BTC, 1, 500);
        assertEq(reg.beliefOf(BTC, 1), 1500, "belief grew");
        assertEq(reg.slotRegistryLength(BTC, 1), 1, "still a single aggregate profile");

        // Retraction shrinks it.
        reg.seedVirtual(BTC, 1, -600);
        assertEq(reg.beliefOf(BTC, 1), 900, "belief shrank");
        assertLe(reg.beliefOf(BTC, 1), reg.trueContribOf(BTC, 1), "no overstate after shrink");

        // Over-retraction clamps to zero (never underflows / overstates).
        reg.seedVirtual(BTC, 1, -100000);
        assertEq(reg.beliefOf(BTC, 1), 0, "belief clamped to zero");
    }

    /// @notice F1 external-pot mode: a virtual fill on the aggregate seed draws
    ///         against the external `usableCdt` (×80%), with NO internal-pot
    ///         decrement — the real CDT is moved by the consumer. Conservation
    ///         generalises to cdtFilled == physConsumed + potDrawn + extPotDrawn.
    function test_externalPot_fill_drawsAgainstUsableCdt_noInternalDecrement() public {
        MockPot mp = new MockPot();
        vm.prank(OWNER);
        reg.initialize(address(mp)); // wire external pot → F1 mode
        vm.prank(OWNER);
        reg.setVirtualSeeder(address(this));

        reg.seedVirtual(BTC, 1, 1000); // aggregate virtual depth = 1000
        mp.set(500); // external usable raw = 500 → 400 after 80%

        uint256 c = reg.liquidationEvent(BTC, 1, 1000);
        assertEq(c, 400, "fill clamped to external usableCdt * 80%");

        // NO internal-pot decrement in external mode.
        assertEq(reg.pot(), 0, "internal pot untouched (unfunded)");
        assertEq(reg.potDrawn(), 0, "internal potDrawn untouched");
        assertEq(reg.extPotDrawn(), 400, "external draw counter incremented");

        // Generalised conservation.
        assertEq(
            reg.cdtFilled(),
            reg.physConsumed() + reg.potDrawn() + reg.extPotDrawn(),
            "conservation with external draws"
        );
        // Depth deflated by the consumed amount; never-overstate preserved.
        assertEq(reg.beliefOf(BTC, 1), 600, "belief deflated by fill");
        assertLe(reg.beliefOf(BTC, 1), reg.trueContribOf(BTC, 1), "no overstate post-fill");
    }

    /// @notice A drained external pot deflates the fill to zero (partial, never
    ///         phantom) in F1 mode.
    function test_externalPot_drainedPotDeflatesFill() public {
        MockPot mp = new MockPot();
        vm.prank(OWNER);
        reg.initialize(address(mp));
        vm.prank(OWNER);
        reg.setVirtualSeeder(address(this));

        reg.seedVirtual(ETH, 2, 1000);
        mp.set(0); // fully drained

        vm.expectRevert(LqProfileRegistry.NothingToConsume.selector);
        reg.liquidateProfile(_seedId(ETH, 2), ETH, 1000);
    }

    /// @dev Recover the aggregate seed profile id for a slot (id 0 is the first
    ///      profile created here since setUp registers none).
    function _seedId(bytes32, uint256) internal pure returns (uint256) {
        return 0;
    }
}
