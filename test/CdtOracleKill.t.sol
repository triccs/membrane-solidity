// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CdtOracle} from "../contracts/CdtOracle.sol";
import {IOracleSource} from "../contracts/interfaces/IOracleSource.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @notice L7 kill-test set for CdtOracle — FAST + DETERMINISTIC (no fuzz) so
///         the mutation campaign scopes to this file alone. Exercises the
///         inter-source clamp (lo/hi exact), median (odd/even), top-5 cap,
///         chainlink-boost gate, and survivor filtering.
contract MockDisco {
    address[] internal pools;

    function setActivePools(address[] memory p) external {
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

contract MockUni {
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

contract MockCl is IOracleSource {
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

contract CdtOracleKillTest is Test {
    CdtOracle oracle;
    MockDisco disco;
    MockUni uni;
    MockCl cl;
    bytes32 constant KEY = keccak256("CDT/QUOTE");

    address constant P1 = address(0x101);
    address constant P2 = address(0x102);
    address constant P3 = address(0x103);
    address constant P4 = address(0x104);
    address constant P5 = address(0x105);
    address constant P6 = address(0x106);

    function setUp() public {
        disco = new MockDisco();
        uni = new MockUni();
        cl = new MockCl();
        oracle = new CdtOracle(address(disco), address(uni), address(cl), KEY);
    }

    function _set(address[] memory pools, uint256[] memory prices) internal {
        disco.setActivePools(pools);
        for (uint256 i = 0; i < pools.length; i++) {
            uni.set(pools[i], prices[i], true);
        }
    }

    function _a(uint256 n) internal pure returns (address[] memory a) {
        address[6] memory all = [P1, P2, P3, P4, P5, P6];
        a = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            a[i] = all[i];
        }
    }

    function _max(uint256[] memory arr) internal pure returns (uint256 mx) {
        for (uint256 i = 0; i < arr.length; i++) {
            if (arr[i] > mx) mx = arr[i];
        }
    }

    function _min(uint256[] memory arr) internal pure returns (uint256 mn) {
        mn = type(uint256).max;
        for (uint256 i = 0; i < arr.length; i++) {
            if (arr[i] < mn) mn = arr[i];
        }
    }

    // ----------------------------------------------------------------- median (odd / even / single)

    function test_kill_singlePool() public {
        uint256[] memory p = new uint256[](1);
        p[0] = 1e18;
        _set(_a(1), p);
        (uint256 px, bool ready) = oracle.getPrice();
        assertTrue(ready);
        assertEq(px, 1e18);
        assertEq(oracle.getRawReadings().length, 1);
    }

    function test_kill_threePool_oddMedian() public {
        uint256[] memory p = new uint256[](3);
        (p[0], p[1], p[2]) = (98e16, 1e18, 102e16);
        _set(_a(3), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18); // odd median, all within ±4% of refMedian 1e18
        assertEq(oracle.getRawReadings().length, 3); // also kills the `!= cap` mutant (would OOB-revert)
    }

    function test_kill_evenMedian_average() public {
        // 2 sources ⇒ refMedian = (1.00+1.02)/2 = 1.01; both within ±4% ⇒ unchanged;
        // result = (1.00+1.02)/2 = 1.01e18. Kills n%2 branch + the /2 average AOR.
        uint256[] memory p = new uint256[](2);
        (p[0], p[1]) = (1e18, 102e16);
        _set(_a(2), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 101e16);
    }

    function test_kill_fivePool_oddMedian() public {
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (97e16, 99e16, 1e18, 101e16, 103e16);
        _set(_a(5), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18);
    }

    // ----------------------------------------------------------------- clamp (hi / lo exact)

    function test_kill_highOutlier_clampedToHi() public {
        // refMedian 1e18 ⇒ hi = 1.04e18. Outlier 2e18 clamps to 1.04e18.
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (1e18, 1e18, 1e18, 2e18, 1e18);
        _set(_a(5), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18);
        assertEq(_max(oracle.getClampedReadings()), 104e16); // kills hi = mulRatio(ref, ONE+CAP)
    }

    function test_kill_lowOutlier_clampedToLo() public {
        // refMedian 1e18 ⇒ lo = 0.96e18. Outlier 0.5e18 clamps to 0.96e18.
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (1e18, 1e18, 1e18, 5e17, 1e18);
        _set(_a(5), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18);
        assertEq(_min(oracle.getClampedReadings()), 96e16); // kills lo = mulRatio(ref, ONE-CAP)
    }

    function test_kill_bothSidesClamped() public {
        // refMedian 1e18; low 0.5→0.96, high 3→1.04; median of {0.96,1,1,1,1.04}=1e18
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (5e17, 1e18, 1e18, 3e18, 1e18);
        _set(_a(5), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18);
        uint256[] memory c = oracle.getClampedReadings();
        assertEq(_min(c), 96e16);
        assertEq(_max(c), 104e16);
    }

    // ----------------------------------------------------------------- top-5 cap

    function test_kill_top5_cap_sixPools() public {
        uint256[] memory p = new uint256[](6);
        for (uint256 i = 0; i < 6; i++) {
            p[i] = 1e18;
        }
        _set(_a(6), p);
        assertEq(oracle.getRawReadings().length, 5); // 6th dropped (MAX_SOURCES)
        (uint256 px, bool ready) = oracle.getPrice();
        assertTrue(ready);
        assertEq(px, 1e18);
    }

    // ----------------------------------------------------------------- chainlink boost gate

    function test_kill_chainlinkBoost_withLpSurvivor() public {
        uint256[] memory p = new uint256[](2);
        (p[0], p[1]) = (1e18, 1e18);
        _set(_a(2), p);
        cl.set(102e16, true);
        assertEq(oracle.getRawReadings().length, 3); // 2 LP + 1 boost ⇒ kills `m >= 1` flips
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18); // median of {1,1,1.02}
    }

    function test_kill_chainlinkAlone_notReady() public {
        uint256[] memory p = new uint256[](1);
        p[0] = 0;
        disco.setActivePools(_a(1));
        uni.set(P1, 0, false); // no LP survivor
        cl.set(1e18, true);
        (, bool ready) = oracle.getPrice();
        assertFalse(ready);
        assertEq(oracle.getRawReadings().length, 0);
    }

    // ----------------------------------------------------------------- survivor filtering

    function test_kill_brokenRouteSkipped() public {
        disco.setActivePools(_a(2));
        uni.set(P1, 1e18, true);
        uni.set(P2, 0, false); // ok=false ⇒ skipped
        assertEq(oracle.getRawReadings().length, 1);
        (uint256 px, bool ready) = oracle.getPrice();
        assertTrue(ready);
        assertEq(px, 1e18);
    }

    function test_kill_zeroPrice_skipped() public {
        disco.setActivePools(_a(2));
        uni.set(P1, 1e18, true);
        uni.set(P2, 0, true); // ok=true but p==0 ⇒ skipped (p != 0)
        assertEq(oracle.getRawReadings().length, 1);
    }

    function test_kill_zeroPools_notReady() public {
        (uint256 px, bool ready) = oracle.getPrice();
        assertFalse(ready);
        assertEq(px, 0);
    }

    // ----------------------------------------------------------------- constructor zero-address (L74)

    function test_kill_ctor_zeroDisco_reverts() public {
        vm.expectRevert(CdtOracle.ZeroAddress.selector);
        new CdtOracle(address(0), address(uni), address(cl), KEY);
    }

    function test_kill_ctor_zeroUni_reverts() public {
        vm.expectRevert(CdtOracle.ZeroAddress.selector);
        new CdtOracle(address(disco), address(0), address(cl), KEY);
    }

    function test_kill_ctor_zeroChainlink_reverts() public {
        vm.expectRevert(CdtOracle.ZeroAddress.selector);
        new CdtOracle(address(disco), address(uni), address(0), KEY);
    }

    // ----------------------------------------------------------------- collect buffer size (L138)

    /// @notice 5 LP survivors + chainlink boost = 6 writes. Kills the AOR
    ///         `MAX_SOURCES + 1`→`*1`/`/1` mutants (buffer size 5 ⇒ OOB revert
    ///         on the 6th write). A 2-LP boost test cannot reach the 6th slot.
    function test_kill_fiveLpPlusBoost_length6() public {
        uint256[] memory p = new uint256[](5);
        for (uint256 i = 0; i < 5; i++) {
            p[i] = 1e18;
        }
        _set(_a(5), p);
        cl.set(1e18, true);
        assertEq(oracle.getRawReadings().length, 6); // mutant (size 5) reverts here
    }

    // ----------------------------------------------------------------- boost gate (L153 / L155)

    /// @notice 1 LP survivor + boost ⇒ length 2. Kills `m >= 1`→`m > 1`.
    function test_kill_oneLpPlusBoost_length2() public {
        uint256[] memory p = new uint256[](1);
        p[0] = 1e18;
        _set(_a(1), p);
        cl.set(102e16, true);
        assertEq(oracle.getRawReadings().length, 2);
    }

    /// @notice Chainlink not-ok but price set ⇒ NO boost. Kills the LOR
    ///         `clok && cl != 0`→`clok || cl != 0` (which would boost on a
    ///         stale/un-ok feed) and the ROR `cl != 0`→`cl >= 0`.
    function test_kill_chainlinkNotOk_noBoost() public {
        uint256[] memory p = new uint256[](2);
        (p[0], p[1]) = (1e18, 1e18);
        _set(_a(2), p);
        cl.set(1e18, false); // price set but ok=false
        assertEq(oracle.getRawReadings().length, 2);
    }

    function test_kill_chainlinkZeroPrice_noBoost() public {
        uint256[] memory p = new uint256[](2);
        (p[0], p[1]) = (1e18, 1e18);
        _set(_a(2), p);
        cl.set(0, true); // ok but zero price ⇒ skipped (cl != 0). Kills `cl >= 0`.
        assertEq(oracle.getRawReadings().length, 2);
    }

    // ----------------------------------------------------------------- median sort (L166/169/170)

    /// @notice UNSORTED raw input ⇒ a broken insertion sort yields the wrong
    ///         middle element. Prior median tests fed pre-sorted inputs, so a
    ///         no-op sort still produced the right answer.
    function test_kill_unsortedMedian() public {
        // Unsorted with the TRUE median (1e18) NOT at the middle index — index 2
        // holds 1.02e18, so a no-op/broken sort returns the wrong value.
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (97e16, 98e16, 102e16, 103e16, 1e18);
        _set(_a(5), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 1e18); // sorted {97,98,100,102,103} ⇒ median 100; broken sort ⇒ 1.02e18
    }

    // ----------------------------------------------------------------- even median (L175/176)

    /// @notice 4 sources with DISTINCT middle values ⇒ kills n%2 branch and the
    ///         (arr[n/2-1]+arr[n/2])/2 average AOR mutants.
    function test_kill_fourSourceEvenMedian() public {
        uint256[] memory p = new uint256[](4);
        (p[0], p[1], p[2], p[3]) = (98e16, 1e18, 102e16, 104e16);
        _set(_a(4), p);
        (uint256 px,) = oracle.getPrice();
        assertEq(px, 101e16); // sorted {98,100,102,104} ⇒ (100+102)/2
    }

    // ----------------------------------------------------------------- clamp != mutant (L123)

    /// @notice In-window readings must pass through getClampedReadings
    ///         UNCHANGED. Kills `v > hi`→`v != hi` (which would clamp every
    ///         non-hi value up to hi). Prior tests only checked min/max extremes.
    function test_kill_clampedReadings_inWindowUnchanged() public {
        uint256[] memory p = new uint256[](3);
        (p[0], p[1], p[2]) = (99e16, 1e18, 101e16); // all within ±4% of median 1e18
        _set(_a(3), p);
        uint256[] memory c = oracle.getClampedReadings();
        assertEq(_min(c), 99e16); // unchanged
        assertEq(_max(c), 101e16); // unchanged (mutant would push these to hi=1.04e18)
    }
}
