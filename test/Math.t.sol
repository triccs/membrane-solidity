// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

/// @title MembraneMathTest
/// @notice Property fuzz tests for the seven Lean-proved arithmetic helpers.
///         Each test name carries the Lean theorem it mirrors. Run at 10_000
///         per the Phase A acceptance gate (`forge test --fuzz-runs 10000`
///         or set in foundry.toml fuzz.runs).
contract MembraneMathTest is Test {
    uint256 private constant DECIMAL_FRACTIONAL = 1e18;
    uint256 private constant SECONDS_PER_YEAR = 31_536_000;
    uint256 private constant DEFAULT_VT_PER_BASE = 1_000_000;

    // ---------------------------------------------------------------
    // 1. mulRatio   — DecimalMulRatio.multiplyRatio_le
    // ---------------------------------------------------------------

    /// @dev `mulRatio(n, num, den) ≤ n*num/den`. We assert exact floor equality
    ///      via 256-bit math when no overflow can occur.
    function testFuzz_mulRatio_FloorEquality(uint128 n, uint128 num, uint128 den) public pure {
        vm.assume(den != 0);
        uint256 got = MembraneMath.mulRatio(uint256(n), uint256(num), uint256(den));
        uint256 expected = (uint256(n) * uint256(num)) / uint256(den);
        assertEq(got, expected, "mulRatio diverges from floor(n*num/den)");
    }

    function test_mulRatio_RevertsOnZeroDen() public {
        // Internal pure libraries inline at the callsite, so we must wrap in an
        // external call for `vm.expectRevert()` to catch the revert.
        vm.expectRevert();
        this.callMulRatio(1, 1, 0);
    }

    function callMulRatio(uint256 n, uint256 num, uint256 den) external pure returns (uint256) {
        return MembraneMath.mulRatio(n, num, den);
    }

    // ---------------------------------------------------------------
    // 2. feeSplit   — FeeSplit.fee_split_exact
    // ---------------------------------------------------------------

    function testFuzz_feeSplit_ExactComplement(uint256 d, uint256 n) public pure {
        d = bound(d, 0, DECIMAL_FRACTIONAL);
        n = bound(n, 0, type(uint128).max);
        (uint256 fee, uint256 remainder) = MembraneMath.feeSplit(d, n);
        assertEq(fee + remainder, n, "feeSplit: fee + remainder must equal n");
        assertLe(fee, n, "feeSplit: fee must not exceed n");
    }

    function test_feeSplit_FullFee() public pure {
        (uint256 fee, uint256 remainder) = MembraneMath.feeSplit(DECIMAL_FRACTIONAL, 1000);
        assertEq(fee, 1000);
        assertEq(remainder, 0);
    }

    function test_feeSplit_ZeroFee() public pure {
        (uint256 fee, uint256 remainder) = MembraneMath.feeSplit(0, 1000);
        assertEq(fee, 0);
        assertEq(remainder, 1000);
    }

    // ---------------------------------------------------------------
    // 3. accrueInterest   — InterestAccrual.accrued_additive
    // ---------------------------------------------------------------

    /// @dev Sub-additivity over disjoint intervals: floor(a) + floor(b) ≤ floor(a+b).
    function testFuzz_accrueInterest_SubAdditive(uint128 principal, uint64 ratePerYear, uint32 t1, uint32 t2)
        public
        pure
    {
        // keep total in uint64 range to avoid contrived overflow paths
        uint256 split1 = MembraneMath.accrueInterest(principal, ratePerYear, t1);
        uint256 split2 = MembraneMath.accrueInterest(principal, ratePerYear, t2);
        uint256 combined = MembraneMath.accrueInterest(principal, ratePerYear, uint256(t1) + uint256(t2));
        assertLe(split1 + split2, combined, "accrueInterest must be sub-additive over disjoint intervals");
    }

    function test_accrueInterest_ZeroElapsed() public pure {
        uint256 i = MembraneMath.accrueInterest(1e18, 5e16, 0);
        assertEq(i, 0);
    }

    function test_accrueInterest_OneYearAtFivePercent() public pure {
        uint256 i = MembraneMath.accrueInterest(1e18, 5e16, SECONDS_PER_YEAR);
        assertEq(i, 5e16);
    }

    // ---------------------------------------------------------------
    // 4. isqrt   — IsqrtMonotone.isqrt_bounds + isqrt_le_isqrt
    // ---------------------------------------------------------------

    /// @dev `isqrt(n)² ≤ n < (isqrt(n)+1)²` — the defining bounds.
    function testFuzz_isqrt_Bounds(uint256 n) public pure {
        n = bound(n, 0, type(uint128).max); // keep (k+1)² in uint256
        uint256 k = MembraneMath.isqrt(n);
        assertLe(k * k, n, "isqrt^2 must not exceed n");
        uint256 kPlus = k + 1;
        assertLt(n, kPlus * kPlus, "(isqrt+1)^2 must exceed n");
    }

    /// @dev Monotonicity: a ≤ b → isqrt(a) ≤ isqrt(b).
    function testFuzz_isqrt_Monotone(uint256 a, uint256 b) public pure {
        a = bound(a, 0, type(uint128).max);
        b = bound(b, a, type(uint128).max);
        assertLe(MembraneMath.isqrt(a), MembraneMath.isqrt(b), "isqrt must be monotone non-decreasing");
    }

    // ---------------------------------------------------------------
    // 5. liqFeeCap   — LiqFeeCap.liq_fee_cap_safe
    // ---------------------------------------------------------------

    /// @dev After capping, `capped*repay/1e18 + protoFee*repay/1e18 ≤ coll`.
    function testFuzz_liqFeeCap_Safe(uint64 callerFee, uint64 protoFee, uint128 repay, uint128 coll) public pure {
        uint256 cf = bound(uint256(callerFee), 0, DECIMAL_FRACTIONAL);
        uint256 pf = bound(uint256(protoFee), 0, DECIMAL_FRACTIONAL);
        (uint256 capped, bool clipped) = MembraneMath.liqFeeCap(cf, pf, repay, coll);
        if (repay == 0) {
            assertEq(capped, cf, "no clipping when repay==0");
            assertEq(clipped, false);
            return;
        }
        uint256 callerTake = (capped * uint256(repay)) / DECIMAL_FRACTIONAL;
        uint256 protoTake = (pf * uint256(repay)) / DECIMAL_FRACTIONAL;
        // Property: callerTake fits in collateral after protoTake removed.
        if (uint256(coll) >= protoTake) {
            assertLe(callerTake, uint256(coll) - protoTake, "post-cap caller fee must fit in headroom");
        } else {
            assertEq(capped, 0, "capped must be 0 when proto already exceeds coll");
        }
        // If clipped, capped must be strictly less than callerFee.
        if (clipped) {
            assertLt(capped, cf, "clipped flag inconsistent");
        } else {
            assertEq(capped, cf, "non-clipped must preserve callerFee");
        }
    }

    // ---------------------------------------------------------------
    // 6. calcVT / calcBase   — VTRate.roundtrip_le
    // ---------------------------------------------------------------

    /// @dev Roundtrip never returns more than was put in.
    function testFuzz_vtRoundtrip_NotInflating(uint128 base, uint128 vtSupply, uint128 vaultBalance) public pure {
        uint256 vt = MembraneMath.calcVT(base, vtSupply, vaultBalance);
        uint256 back = MembraneMath.calcBase(vt, vtSupply, vaultBalance);
        assertLe(back, uint256(base), "calcBase(calcVT(x,s,v),s,v) must not exceed x");
    }

    function test_calcVT_BootstrapRate() public pure {
        // Empty vault → DEFAULT_VT_PER_BASE bootstrap.
        uint256 vt = MembraneMath.calcVT(100, 0, 0);
        assertEq(vt, 100 * DEFAULT_VT_PER_BASE);
    }

    function test_calcBase_ZeroVtSupply() public pure {
        // Vault drained → reciprocal bootstrap.
        uint256 b = MembraneMath.calcBase(100 * DEFAULT_VT_PER_BASE, 0, 9999);
        assertEq(b, 100);
    }

    // ---------------------------------------------------------------
    // 7. trancheWaterfall   — TrancheWaterfall.bounds
    // ---------------------------------------------------------------

    function testFuzz_trancheWaterfall_ConservationWhenSolvent(uint128 amount, uint128 j, uint128 s) public pure {
        vm.assume(uint256(amount) <= uint256(j) + uint256(s));
        (uint256 jl, uint256 sl) = MembraneMath.trancheWaterfall(amount, j, s);
        assertEq(jl + sl, uint256(amount), "loss must be conserved when solvent");
        assertLe(jl, uint256(j), "junior cannot lose more than its balance");
        assertLe(sl, uint256(s), "senior cannot lose more than its balance");
    }

    function testFuzz_trancheWaterfall_DrainsWhenInsolvent(uint128 amount, uint128 j, uint128 s) public pure {
        vm.assume(uint256(amount) > uint256(j) + uint256(s));
        (uint256 jl, uint256 sl) = MembraneMath.trancheWaterfall(amount, j, s);
        assertEq(jl, uint256(j), "insolvent: junior fully drained");
        assertEq(sl, uint256(s), "insolvent: senior fully drained");
    }

    function test_trancheWaterfall_JuniorAbsorbsFirst() public pure {
        (uint256 jl, uint256 sl) = MembraneMath.trancheWaterfall(50, 100, 100);
        assertEq(jl, 50);
        assertEq(sl, 0);
    }

    function test_trancheWaterfall_SeniorAbsorbsOverflow() public pure {
        (uint256 jl, uint256 sl) = MembraneMath.trancheWaterfall(150, 100, 100);
        assertEq(jl, 100);
        assertEq(sl, 50);
    }
}
