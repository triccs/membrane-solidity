// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DecimalNormalizer} from "../../contracts/lib/DecimalNormalizer.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): roundtrip tests for the
///         DecimalNormalizer library at the 6/8/18-decimal boundaries.
contract DecimalNormalizationTest is Test {
    function test_Roundtrip_18Decimals_Passthrough() public pure {
        uint256 amount = 12_345e18;
        assertEq(DecimalNormalizer.toCanonical(amount, 18), amount);
        assertEq(DecimalNormalizer.fromCanonical(amount, 18), amount);
    }

    function test_Roundtrip_6Decimals_ScalesUpAndBack() public pure {
        uint256 nativeAmt = 1_000_000; // 1 USDC at 6 decimals
        uint256 canonical = DecimalNormalizer.toCanonical(nativeAmt, 6);
        // 1e6 scaled to 18 dec = 1e18.
        assertEq(canonical, 1e18);
        assertEq(DecimalNormalizer.fromCanonical(canonical, 6), nativeAmt);
    }

    function test_Roundtrip_8Decimals_ScalesUpAndBack() public pure {
        uint256 nativeAmt = 5e8; // 5 WBTC at 8 decimals
        uint256 canonical = DecimalNormalizer.toCanonical(nativeAmt, 8);
        // 5e8 scaled to 18 dec = 5e18.
        assertEq(canonical, 5e18);
        assertEq(DecimalNormalizer.fromCanonical(canonical, 8), nativeAmt);
    }

    function test_Roundtrip_24Decimals_ScalesDownAndBack() public pure {
        uint256 nativeAmt = 1e24;
        uint256 canonical = DecimalNormalizer.toCanonical(nativeAmt, 24);
        // 1e24 at 24 dec ⇒ 1e18 at 18 dec.
        assertEq(canonical, 1e18);
        // Inverse: 1e18 canonical → 1e24 native at 24 dec.
        assertEq(DecimalNormalizer.fromCanonical(canonical, 24), nativeAmt);
    }
}
