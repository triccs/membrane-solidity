// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CdtOracle} from "../contracts/CdtOracle.sol";
import {IOracleSource} from "../contracts/interfaces/IOracleSource.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @notice Mock LtvDisco route surface. Active routes are identity-indexed;
///         each route carries a sentinel pool address used as a price key.
contract MockDiscoRoutes {
    address[] internal pools;

    function setActivePools(address[] calldata p) external {
        delete pools;
        for (uint256 i = 0; i < p.length; i++) {
            pools.push(p[i]);
        }
    }

    function activeRouteCountFor(bytes32) external view returns (uint8) {
        return uint8(pools.length);
    }

    function activeRouteIndexAt(bytes32, uint8 i) external pure returns (uint8) {
        return i;
    }

    function routeAt(bytes32, uint256 idx) external view returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.pools[0] = pools[idx];
        r.fees = new uint24[](1);
        r.fees[0] = 500;
        r.zeroForOne = new bool[](1);
        r.zeroForOne[0] = true;
        r.length = 1;
    }
}

/// @notice Mock Uniswap route source — price keyed by route.pools[0].
contract MockUniRoute {
    mapping(address => uint256) public priceByPool;
    mapping(address => bool) public okByPool;

    function set(address pool, uint256 price, bool ok) external {
        priceByPool[pool] = price;
        okByPool[pool] = ok;
    }

    function readRoute(V3PoolSelector.Route memory route, uint32) external view returns (uint256, bool) {
        address pool = route.pools[0];
        return (priceByPool[pool], okByPool[pool]);
    }
}

/// @notice Mock Chainlink IOracleSource (secondary, median-boost only).
contract MockChainlink is IOracleSource {
    uint256 public price;
    bool public ok;

    function set(uint256 p, bool o) external {
        price = p;
        ok = o;
    }

    function readPrice(bytes32) external view returns (uint256, bool) {
        return (price, ok);
    }

    function sourceKind() external pure returns (uint8) {
        return 1;
    }

    function canBePrimary() external pure returns (bool) {
        return false;
    }
}

contract CdtOracleTest is Test {
    CdtOracle oracle;
    MockDiscoRoutes disco;
    MockUniRoute uni;
    MockChainlink cl;
    bytes32 constant KEY = keccak256("CDT/QUOTE");

    address constant P1 = address(0x101);
    address constant P2 = address(0x102);
    address constant P3 = address(0x103);
    address constant P4 = address(0x104);
    address constant P5 = address(0x105);
    address constant P6 = address(0x106);

    function setUp() public {
        disco = new MockDiscoRoutes();
        uni = new MockUniRoute();
        cl = new MockChainlink();
        oracle = new CdtOracle(address(disco), address(uni), address(cl), KEY);
    }

    function _pools(uint256 n) internal pure returns (address[] memory a) {
        address[6] memory all = [P1, P2, P3, P4, P5, P6];
        a = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            a[i] = all[i];
        }
    }

    // ----------------------------------------------------------------- basics

    function test_zeroPools_notReady() public view {
        (uint256 p, bool ready) = oracle.getPrice();
        assertFalse(ready);
        assertEq(p, 0);
    }

    function test_singlePool_median() public {
        disco.setActivePools(_pools(1));
        uni.set(P1, 1e18, true);
        (uint256 p, bool ready) = oracle.getPrice();
        assertTrue(ready);
        assertEq(p, 1e18);
    }

    function test_brokenRoutesSkipped_noSurvivor_notReady() public {
        disco.setActivePools(_pools(2));
        uni.set(P1, 0, false);
        uni.set(P2, 0, false);
        (, bool ready) = oracle.getPrice();
        assertFalse(ready);
    }

    function test_fiveSourcesWithinCap_medianWellDefined() public {
        disco.setActivePools(_pools(5));
        uni.set(P1, 99e16, true);
        uni.set(P2, 100e16, true);
        uni.set(P3, 101e16, true);
        uni.set(P4, 102e16, true);
        uni.set(P5, 98e16, true);
        (uint256 p, bool ready) = oracle.getPrice();
        assertTrue(ready);
        assertEq(p, 100e16); // median of {98,99,100,101,102}
    }

    // ----------------------------------------------------------------- clamp

    function test_outlierClampedDown_towardSourceMedian() public {
        // median of raw {1.00,1.00,1.00,2.00,1.00} = 1.00; outlier clamps to +4%.
        disco.setActivePools(_pools(5));
        uni.set(P1, 1e18, true);
        uni.set(P2, 1e18, true);
        uni.set(P3, 1e18, true);
        uni.set(P4, 2e18, true); // outlier
        uni.set(P5, 1e18, true);
        (uint256 p, bool ready) = oracle.getPrice();
        assertTrue(ready);
        // After clamp, set is {1.00 ×4, 1.04}; median still 1.00.
        assertEq(p, 1e18);
        // The outlier must have been clamped to within +4% of 1e18.
        uint256[] memory clamped = oracle.getClampedReadings();
        uint256 maxV = 0;
        for (uint256 i = 0; i < clamped.length; i++) {
            if (clamped[i] > maxV) maxV = clamped[i];
        }
        assertEq(maxV, 104e16);
    }

    function test_allDispersed_noRevert_clampedAroundMedian() public {
        disco.setActivePools(_pools(3));
        uni.set(P1, 1e18, true);
        uni.set(P2, 5e18, true);
        uni.set(P3, 10e18, true);
        (uint256 p, bool ready) = oracle.getPrice();
        assertTrue(ready); // never reverts
        // refMedian = 5e18; clamp window [4.8e18, 5.2e18]; clamped median = 5.2e18
        // (1e18→4.8e18, 5e18→5e18, 10e18→5.2e18 ⇒ sorted {4.8,5,5.2} median 5e18)
        assertEq(p, 5e18);
    }

    function test_propertyClampedWithin4pctOfMedian() public {
        disco.setActivePools(_pools(5));
        uni.set(P1, 50e16, true);
        uni.set(P2, 100e16, true);
        uni.set(P3, 150e16, true);
        uni.set(P4, 200e16, true);
        uni.set(P5, 100e16, true);
        uint256[] memory raw = oracle.getRawReadings();
        uint256[] memory clamped = oracle.getClampedReadings();
        // source median of raw
        uint256 refMedian = _median(raw);
        uint256 lo = refMedian * 96 / 100;
        uint256 hi = refMedian * 104 / 100;
        for (uint256 i = 0; i < clamped.length; i++) {
            assertGe(clamped[i], lo);
            assertLe(clamped[i], hi);
        }
    }

    // ----------------------------------------------------------------- top-5 cap

    function test_onlyTopFiveUsed_whenSixPools() public {
        disco.setActivePools(_pools(6));
        for (uint256 i = 0; i < 6; i++) {
            uni.set(_pools(6)[i], 1e18, true);
        }
        uint256[] memory raw = oracle.getRawReadings();
        assertEq(raw.length, 5); // 6th ignored (MAX_SOURCES)
    }

    // ----------------------------------------------------------------- chainlink boost

    function test_chainlinkBoosts_whenLpSurvivorPresent() public {
        disco.setActivePools(_pools(2));
        uni.set(P1, 1e18, true);
        uni.set(P2, 1e18, true);
        cl.set(102e16, true);
        uint256[] memory raw = oracle.getRawReadings();
        assertEq(raw.length, 3); // 2 LP + 1 chainlink boost
    }

    function test_chainlinkAloneNeverPrimary() public {
        disco.setActivePools(_pools(1));
        uni.set(P1, 0, false); // no LP survivor
        cl.set(1e18, true);
        (, bool ready) = oracle.getPrice();
        assertFalse(ready); // chainlink alone cannot satisfy readiness
        uint256[] memory raw = oracle.getRawReadings();
        assertEq(raw.length, 0);
    }

    // ----------------------------------------------------------------- L4 property fuzz

    /// @notice For any 5 readings: getPrice never reverts, every clamped reading
    ///         is within ±4% of the source median, and the result lies within
    ///         [min,max] of the clamped set.
    function testFuzz_clampWithinCap_andMedianBounded(uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) public {
        a = bound(a, 1e12, 1e24);
        b = bound(b, 1e12, 1e24);
        c = bound(c, 1e12, 1e24);
        d = bound(d, 1e12, 1e24);
        e = bound(e, 1e12, 1e24);
        disco.setActivePools(_pools(5));
        uni.set(P1, a, true);
        uni.set(P2, b, true);
        uni.set(P3, c, true);
        uni.set(P4, d, true);
        uni.set(P5, e, true);

        (uint256 p, bool ready) = oracle.getPrice(); // must never revert
        assertTrue(ready);

        uint256[] memory raw = oracle.getRawReadings();
        uint256[] memory clamped = oracle.getClampedReadings();
        uint256 refMedian = _median(raw); // sorts the fresh raw copy
        uint256 lo = refMedian * 96 / 100;
        uint256 hi = refMedian * 104 / 100;

        uint256 minC = type(uint256).max;
        uint256 maxC = 0;
        for (uint256 i = 0; i < clamped.length; i++) {
            assertGe(clamped[i], lo);
            assertLe(clamped[i], hi);
            if (clamped[i] < minC) minC = clamped[i];
            if (clamped[i] > maxC) maxC = clamped[i];
        }
        assertGe(p, minC);
        assertLe(p, maxC);
    }

    function _median(uint256[] memory arr) internal pure returns (uint256) {
        uint256 n = arr.length;
        for (uint256 i = 1; i < n; i++) {
            uint256 v = arr[i];
            uint256 j = i;
            while (j > 0 && arr[j - 1] > v) {
                arr[j] = arr[j - 1];
                j--;
            }
            arr[j] = v;
        }
        if (n % 2 == 1) return arr[n / 2];
        return (arr[n / 2 - 1] + arr[n / 2]) / 2;
    }
}
