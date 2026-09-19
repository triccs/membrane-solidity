// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {CollateralInvariants as Col} from "../../contracts/invariants/CollateralInvariants.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

/// @title CollateralInvariantsTest
/// @notice Coverage for the max-LTV ghost predicates in
///         `contracts/invariants/CollateralInvariants.sol`.
/// @dev    This library previously had no test file at all, which is how a
///         local `MAX_LTV_HARD_CAP = 99e16` survived alongside the production
///         `MembraneConstants.MAX_LTV_HARD_CAP = 9e17`. The cap is now bound to
///         the production constant; these tests pin that binding.
contract CollateralInvariantsTest is Test {
    function _basket(uint256 ltv) internal pure returns (Col.Basket memory b) {
        b.collateral_types = new Col.CollateralType[](1);
        b.collateral_types[0].max_LTV = ltv;
    }

    // -----------------------------------------------------------------
    // inv_max_ltv_hard_cap — checked against the code-immutable ceiling
    // -----------------------------------------------------------------

    function test_Inv_MaxLtvHardCap_AcceptsBelowCap() public pure {
        assertTrue(Col.inv_max_ltv_hard_cap(_basket(5e17)));
    }

    function test_Inv_MaxLtvHardCap_AcceptsCapBoundary() public pure {
        // Production uses a strict `>`, so the cap itself is legal.
        assertTrue(Col.inv_max_ltv_hard_cap(_basket(MembraneConstants.NO_DELAY_LTV_HARD_CAP)));
    }

    /// @notice Regression for the 99e16/9e17 mismatch: an LTV in (90%, 99%]
    ///         violated `Collateral.sol`'s real cap but passed this predicate.
    function test_Inv_MaxLtvHardCap_RejectsAboveProductionCap() public pure {
        assertFalse(
            Col.inv_max_ltv_hard_cap(_basket(MembraneConstants.NO_DELAY_LTV_HARD_CAP + 1)),
            "must reject one wei above the production hard cap"
        );
        assertFalse(Col.inv_max_ltv_hard_cap(_basket(97e16)), "must reject 97% LTV (above the 96% absolute ceiling)");
        assertFalse(Col.inv_max_ltv_hard_cap(_basket(99e16)), "must reject the retired 99% literal");
    }

    function test_Inv_MaxLtvHardCap_EmptyBasketIsVacuouslyTrue() public pure {
        Col.Basket memory b;
        assertTrue(Col.inv_max_ltv_hard_cap(b));
    }

    /// @notice The ghost cap must BE the production constant, not a copy of its
    ///         current value — this is what prevents the drift recurring.
    function test_MaxLtvHardCap_TracksProductionConstant() public pure {
        // Owner-ruled 2026-09-19: the ghost bound is the ABSOLUTE ceiling; the
        // per-asset `max_ltv_cap` is enforced by `Collateral.currentMaxLTV`.
        assertEq(Col.MAX_LTV_HARD_CAP, MembraneConstants.NO_DELAY_LTV_HARD_CAP);
    }

    // -----------------------------------------------------------------
    // inv_max_ltv_bounded — checked against the governance-set config cap
    // -----------------------------------------------------------------

    function test_Inv_MaxLtvBounded_RespectsConfigCap() public pure {
        Col.Config memory c;
        c.max_ltv_cap = 6e17;

        assertTrue(Col.inv_max_ltv_bounded(_basket(6e17), c), "cap boundary is legal");
        assertFalse(Col.inv_max_ltv_bounded(_basket(6e17 + 1), c), "above config cap must fail");
    }

    /// @dev The config cap is governance-set and independent of the hard cap;
    ///      a config cap looser than the hard cap does not widen this predicate.
    function test_Inv_MaxLtvBounded_IsIndependentOfHardCap() public pure {
        Col.Config memory c;
        c.max_ltv_cap = 1e18;
        assertTrue(Col.inv_max_ltv_bounded(_basket(97e16), c));
        // ...but the hard-cap predicate (absolute 96% ceiling) still catches it.
        assertFalse(Col.inv_max_ltv_hard_cap(_basket(97e16)));
    }

    function testFuzz_Inv_MaxLtvHardCap_MatchesProductionCap(uint256 ltv) public pure {
        ltv = bound(ltv, 0, 2e18);
        assertEq(Col.inv_max_ltv_hard_cap(_basket(ltv)), ltv <= MembraneConstants.NO_DELAY_LTV_HARD_CAP);
    }
}
