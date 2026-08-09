// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title  LqProfileRegistryHarness  (PORT-ONLY — no Rust analogue, N4)
/// @notice HP-54 GAS-PROFILING HARNESS for the LiquidationQueue cross-asset
///         PROFILE system. NOT a production contract — it is a faithful model
///         of the STORAGE ACCESS PATTERN (SSTORE / SLOAD counts, array walks,
///         mapping writes) of the pinned "Storage Layout A: eager cross-tier
///         total updates" so that `gasleft()` deltas around its ops are
///         representative of the real per-liquidation profile overhead.
///
/// @dev    Spec of record: specs/quint/solidity_lift/lq_profiles.qnt.
///         Design rulings: docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md
///         HP-50 / HP-51 / HP-52 / HP-52b / HP-53 / HP-54, §A11 pin C=32.
///
///         WHAT IS FAITHFUL (the gas-dominating storage writes):
///           * ONE native-pool product/sum update per event (HP-53), mirroring
///             LiqQueue's `_partialDraw` core: sumSnapshot / productSnapshot /
///             totalBidAmount writes (LiqQueue.sol:1061-1069, 720, 727).
///           * per registered profile on the touched slot: the real
///             `principal` write (LiquidateProfile, lq_profiles.qnt:330).
///           * the EAGER CROSS-LEG total patch (HP-52): for every OTHER active
///             leg of that profile, `slotProfileTotal[otherSlot] -= delta`
///             (lq_profiles.qnt:319-323 `bel2` fold). This is the C×legs term.
///
///         WHAT IS NOT ported (irrelevant to gas): exact Liquity
///         remaining-bid math, escrow/pot clamp arithmetic, dedupe checks,
///         invariant predicates. Values are chosen so no storage slot is
///         driven to zero during a measured op — we measure the STEADY-STATE
///         SSTORE_RESET (warm-nonzero) cost of a live liquidation, not a
///         zero-init or a refund-to-zero, both of which would mis-state the
///         real recurring cost.
contract LqProfileRegistryHarness {
    // ---- Slot key: encode (asset, tier) as one uint256. Never 0 (0 == empty).
    // key = asset * 1000 + tier + 1.
    function slotKey(uint256 asset, uint256 tier) public pure returns (uint256) {
        return asset * 1000 + tier + 1;
    }

    // ---- Native single-leg aggregate pool (HP-53), reused Liquity P/S shape.
    struct NativePool {
        uint256 productSnapshot;
        uint256 sumSnapshot;
        uint256 totalBidAmount;
    }

    // ---- Profile (lq_profiles.qnt:83-87): shared principal + per-leg election.
    struct Profile {
        uint256 principal; // shared, committed in full to every active leg
        uint8 escrow; // 0 = PHY, 1 = VIRT (HP-51) — informational for gas
        uint256[] legSlots; // slot keys this profile elects
        bool[] legPaused; // per-leg pause flag (HP-52b displacement)
        bool exists;
    }

    mapping(uint256 => NativePool) public native; // slot -> native pool
    mapping(uint256 => uint256) public slotProfileTotal; // slot -> Σ active profile principals (the "belief" seam)
    mapping(uint256 => uint256[]) internal slotRegistry; // slot -> profile ids (bounded ≤ C by construction)

    Profile[] internal profiles;

    // =================================================================
    // Seeding (runs in setUp — a SEPARATE tx, so all values persist
    // NON-ZERO and every measured op below pays the warm SSTORE_RESET,
    // i.e. the real steady-state liquidation cost).
    // =================================================================

    /// @notice Seed a native pool on `slot` with non-zero P/S/total.
    function seedNative(uint256 slot, uint256 total) external {
        native[slot] = NativePool({productSnapshot: 1e18, sumSnapshot: 1e18, totalBidAmount: total});
    }

    /// @notice Register `count` profiles onto `targetSlot`, each electing
    ///         `legs` total legs (leg 0 == targetSlot, the rest UNIQUE per
    ///         profile so the eager cross-leg patch hits distinct slots =
    ///         worst case, no aggregation savings). Every touched
    ///         slotProfileTotal is seeded non-zero.
    /// @return firstId id of the first profile created (registry order).
    function seedProfiles(uint256 targetSlot, uint256 count, uint256 legs, uint256 principalEach)
        external
        returns (uint256 firstId)
    {
        firstId = profiles.length;
        // seed the target slot's aggregate non-zero (leg-0 contributions)
        slotProfileTotal[targetSlot] += count * principalEach;
        for (uint256 i = 0; i < count; ++i) {
            uint256 id = profiles.length;
            profiles.push();
            Profile storage p = profiles[id];
            p.principal = principalEach;
            p.escrow = uint8(i & 1); // alternate PHY / VIRT
            p.exists = true;
            p.legSlots.push(targetSlot);
            p.legPaused.push(false);
            for (uint256 j = 1; j < legs; ++j) {
                // unique other-leg slot per (profile, leg) — asset space > 6
                // is fine here; this harness's asset universe is unconstrained
                // and we WANT distinct slots to defeat cross-profile overlap.
                uint256 os = 100000 + i * 100 + j;
                p.legSlots.push(os);
                p.legPaused.push(false);
                slotProfileTotal[os] += principalEach; // seed non-zero
            }
            slotRegistry[targetSlot].push(id);
        }
    }

    // =================================================================
    // MEASURED OP 1 — Liquidation event on one slot (HP-52 eager loop).
    // Storage writes: 3 native + C × (1 principal + (legs-1) cross-leg).
    // =================================================================

    /// @notice A liquidation event on `slot` consuming `d` CDT. Runs the
    ///         native-pool update once, then the eager per-profile /
    ///         cross-leg total patch for every registered profile.
    function liquidationEvent(uint256 slot, uint256 d) external {
        // (1) ONE native-pool product/sum update (HP-53). Mirrors
        //     LiqQueue `_partialDraw`: sum += deltaSum; product scaled;
        //     total decremented. Kept non-zero (steady state).
        NativePool storage np = native[slot];
        uint256 t = np.totalBidAmount;
        if (t > 0) {
            uint256 consume = d < t ? d : t / 2; // never fully drain
            uint256 deltaSum = OZMath.mulDiv(consume, np.productSnapshot, t);
            np.sumSnapshot += deltaSum; // SSTORE
            // product *= (t - consume) / t  (Liquity scale, kept > 0)
            np.productSnapshot = OZMath.mulDiv(np.productSnapshot, t - consume, t) + 1; // SSTORE
            np.totalBidAmount = t - consume; // SSTORE
        }

        // (2)+(3) eager per-profile principal reduction + cross-leg patch.
        _consumeProfilesOnSlot(slot, d);
    }

    /// @dev The HP-52 eager loop factored out so the withdraw walk can
    ///      reuse it per touched tier.
    function _consumeProfilesOnSlot(uint256 slot, uint256 d) internal {
        uint256[] storage reg = slotRegistry[slot];
        uint256 n = reg.length;
        uint256 slotTot = slotProfileTotal[slot];
        uint256 totalConsumed;
        for (uint256 i = 0; i < n; ++i) {
            Profile storage p = profiles[reg[i]];
            // pro-rata consumed share of this profile's principal
            uint256 share = slotTot == 0 ? 0 : OZMath.mulDiv(d, p.principal, slotTot);
            // steady-state guard: never zero a principal (would be a refund,
            // not a representative reset).
            if (share == 0 || share >= p.principal) share = p.principal / 1000 + 1;
            p.principal -= share; // SSTORE (the real per-profile principal write)
            totalConsumed += share;

            // EAGER CROSS-UPDATE (HP-52): every OTHER active leg's slot total
            // shrinks by `share`. This is the C × (legs-1) SSTORE worst case.
            uint256 L = p.legSlots.length;
            for (uint256 j = 0; j < L; ++j) {
                if (p.legPaused[j]) continue; // paused leg: no depth, skip
                uint256 os = p.legSlots[j];
                if (os == slot) continue; // own slot handled in aggregate below
                slotProfileTotal[os] -= share; // SSTORE cross-leg patch
            }
        }
        // the touched slot's own aggregate shrinks by the summed shares
        if (totalConsumed > 0) {
            slotProfileTotal[slot] = slotTot > totalConsumed ? slotTot - totalConsumed : 0;
        }
    }

    // =================================================================
    // MEASURED OP 2 — Withdraw walk (HP-6): a bidder/lender withdraw walks
    // `walkTiers` tiers; each touched tier fires the ≤C profile update loop.
    // Benchmarks walk_length × C × legs.
    // =================================================================

    /// @notice Walk `walkTiers` consecutive tiers on `asset`, running the
    ///         eager profile loop on each. `d` is the per-tier consumed
    ///         amount attributable to the walk.
    function withdrawWalk(uint256 asset, uint256 walkTiers, uint256 d) external {
        for (uint256 tier = 0; tier < walkTiers; ++tier) {
            uint256 slot = slotKey(asset, tier);
            // native touch (one P/S update per tier, as a real walk would)
            NativePool storage np = native[slot];
            uint256 t = np.totalBidAmount;
            if (t > 0) {
                uint256 consume = d < t ? d : t / 2;
                np.sumSnapshot += OZMath.mulDiv(consume, np.productSnapshot, t);
                np.totalBidAmount = t - consume;
            }
            _consumeProfilesOnSlot(slot, d);
        }
    }

    // =================================================================
    // MEASURED OP 3 — Register-with-displacement (HP-52b eviction). The
    // newcomer lands on a FULL slot (C incumbents): scan to find the
    // smallest incumbent (C SLOADs), pause its leg on this slot, decrement
    // the slot total by its principal, and swap it out of the registry.
    // =================================================================

    /// @notice Register a newcomer with `newPrincipal` onto a full `slot`,
    ///         displacing its smallest incumbent (HP-52b). Returns the
    ///         displaced profile id.
    function registerWithDisplacement(uint256 slot, uint256 newPrincipal) external returns (uint256 displacedId) {
        uint256[] storage reg = slotRegistry[slot];
        uint256 n = reg.length;

        // scan for the smallest-principal incumbent (C SLOADs).
        uint256 bestIdx = 0;
        uint256 bestPrin = type(uint256).max;
        for (uint256 i = 0; i < n; ++i) {
            uint256 prin = profiles[reg[i]].principal;
            if (prin < bestPrin) {
                bestPrin = prin;
                bestIdx = i;
            }
        }
        displacedId = reg[bestIdx];

        // pause the displaced incumbent's leg on THIS slot: find the leg,
        // set paused, drop its depth from the slot aggregate.
        Profile storage disp = profiles[displacedId];
        uint256 L = disp.legSlots.length;
        for (uint256 j = 0; j < L; ++j) {
            if (disp.legSlots[j] == slot) {
                disp.legPaused[j] = true; // SSTORE
                break;
            }
        }
        slotProfileTotal[slot] = slotProfileTotal[slot] - bestPrin + newPrincipal; // SSTORE

        // create the newcomer and swap it into the freed registry position.
        uint256 id = profiles.length;
        profiles.push();
        Profile storage np = profiles[id];
        np.principal = newPrincipal;
        np.exists = true;
        np.legSlots.push(slot);
        np.legPaused.push(false);
        reg[bestIdx] = id; // SSTORE (swap-in, registry stays size C)
    }

    // ---- views for test assertions -------------------------------------
    function registryLength(uint256 slot) external view returns (uint256) {
        return slotRegistry[slot].length;
    }

    function profilePrincipal(uint256 id) external view returns (uint256) {
        return profiles[id].principal;
    }

    function profileCount() external view returns (uint256) {
        return profiles.length;
    }
}
