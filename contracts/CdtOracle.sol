// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICDTOracle} from "./interfaces/ICDTOracle.sol";
import {IOracleSource} from "./interfaces/IOracleSource.sol";
import {V3PoolSelector} from "./lib/V3PoolSelector.sol";
import {MembraneMath} from "./lib/Math.sol";

/// @notice Disco route surface consumed by the CDT oracle (already implemented
///         on LtvDisco — see `activeRouteCountFor` / `activeRouteIndexAt` /
///         `routeAt`). The CDT pool set is the top-5 voted routes for
///         `CDT_ASSET_KEY`, selected by Disco vote weight exactly like a
///         collateral asset's route set.
interface ILtvDiscoRoutes {
    function activeRouteCountFor(bytes32 asset) external view returns (uint8);
    function activeRouteIndexAt(bytes32 asset, uint8 i) external view returns (uint8);
    function routeAt(bytes32 asset, uint256 idx) external view returns (V3PoolSelector.Route memory);
}

/// @notice Route-level read on the Uniswap V3 adapter (the CDT routes come from
///         Disco voting, not a per-asset registry, so the oracle prices each
///         voted route directly).
interface IUniV3RouteSource {
    function readRoute(V3PoolSelector.Route memory route, uint32 secondsAgo)
        external
        view
        returns (uint256 price, bool ok);
}

/// @title  CdtOracle
/// @notice Manipulation-resistant CDT price signal. Medianizes the top-5
///         vote-weighted CDT pools (8h TWAP), clamping each source to within
///         ±4% of the SOURCE MEDIAN (inter-source dispersion cap), then takes
///         the median of the clamped set. Chainlink may BOOST the median but
///         can never be a primary source.
/// @dev    Fully standalone: it does NOT read the controller or any band edge.
///         The 4% cap bounds dispersion between sources, not distance from a
///         band, so there is no oracle→controller dependency (one-way only).
contract CdtOracle is ICDTOracle {
    // =====================================================================
    // Constants
    // =====================================================================

    uint256 internal constant ONE = 1e18;

    /// @notice 8-hour TWAP window for CDT pricing.
    uint32 public constant CDT_TWAP_SECS = 8 hours;

    /// @notice Inter-source dispersion cap (4%). Each reading is clamped to
    ///         within ±4% of the source median, so no single (or minority of)
    ///         venue(s) can pull the result more than 4% off the honest
    ///         cluster. Anchored to the source set, NOT to band edges.
    ///         Calibrated to historical emerging-market managed-float band
    ///         tolerance (Israel, Chile, Poland).
    uint256 public constant ORACLE_DEVIATION_CAP = 4e16;

    /// @notice Top-5 voted pools by Disco vote weight.
    uint8 public constant MAX_SOURCES = 5;

    // =====================================================================
    // Immutables
    // =====================================================================

    ILtvDiscoRoutes public immutable disco;
    IUniV3RouteSource public immutable uniAdapter;
    IOracleSource public immutable chainlinkAdapter;

    /// @notice Dedicated Disco asset key for the CDT pool vote set.
    bytes32 public immutable CDT_ASSET_KEY;

    error ZeroAddress();

    constructor(address disco_, address uniAdapter_, address chainlinkAdapter_, bytes32 cdtAssetKey_) {
        if (disco_ == address(0) || uniAdapter_ == address(0) || chainlinkAdapter_ == address(0)) {
            revert ZeroAddress();
        }
        disco = ILtvDiscoRoutes(disco_);
        uniAdapter = IUniV3RouteSource(uniAdapter_);
        chainlinkAdapter = IOracleSource(chainlinkAdapter_);
        CDT_ASSET_KEY = cdtAssetKey_;
    }

    // =====================================================================
    // ICDTOracle
    // =====================================================================

    /// @inheritdoc ICDTOracle
    function getPrice() external view returns (uint256 price, bool ready) {
        (uint256[] memory readings, uint8 m) = _collect();
        if (m == 0) return (0, false);

        uint256 refMedian = _median(readings, m); // sorts readings[0..m)
        // Clamp every reading to ±cap of the source median, then re-take the median.
        //
        // NOTE (verified by L7 mutation campaign 2026-06-23): this clamp is a
        // NO-OP on the returned price. Clamping is monotone and every value is
        // mapped into a window [median·0.96, median·1.04] that CONTAINS the
        // median, so the middle element never moves ⇒ median(clamped) ==
        // median(raw) for all inputs. The MEDIAN itself is the manipulation
        // resistance (a minority of corrupt sources cannot move it); the clamp
        // is retained only to shape getClampedReadings() for off-chain
        // raw-vs-clamped divergence monitoring. It does NOT bound the price.
        // (Mutation operators on lines 95-100 are therefore equivalent mutants.)
        uint256 lo = MembraneMath.mulRatio(refMedian, ONE - ORACLE_DEVIATION_CAP, ONE);
        uint256 hi = MembraneMath.mulRatio(refMedian, ONE + ORACLE_DEVIATION_CAP, ONE);
        for (uint8 i = 0; i < m; i++) {
            uint256 v = readings[i];
            if (v < lo) v = lo;
            else if (v > hi) v = hi;
            readings[i] = v;
        }
        return (_median(readings, m), true);
    }

    /// @inheritdoc ICDTOracle
    function getRawReadings() external view returns (uint256[] memory) {
        (uint256[] memory readings, uint8 m) = _collect();
        return _trim(readings, m);
    }

    /// @inheritdoc ICDTOracle
    function getClampedReadings() external view returns (uint256[] memory) {
        (uint256[] memory readings, uint8 m) = _collect();
        if (m == 0) return new uint256[](0);
        uint256[] memory copy = _trim(readings, m);
        uint256 refMedian = _median(readings, m); // sort the scratch copy
        uint256 lo = MembraneMath.mulRatio(refMedian, ONE - ORACLE_DEVIATION_CAP, ONE);
        uint256 hi = MembraneMath.mulRatio(refMedian, ONE + ORACLE_DEVIATION_CAP, ONE);
        for (uint8 i = 0; i < m; i++) {
            uint256 v = copy[i];
            if (v < lo) v = lo;
            else if (v > hi) v = hi;
            copy[i] = v;
        }
        return copy;
    }

    // =====================================================================
    // Internal
    // =====================================================================

    /// @notice Collect LP survivor readings (≤5) plus an optional Chainlink
    ///         boost. Chainlink is appended ONLY when ≥1 LP source survives.
    /// @return readings fixed-capacity buffer (length MAX_SOURCES+1)
    /// @return m        number of valid entries in `readings`
    function _collect() internal view returns (uint256[] memory readings, uint8 m) {
        readings = new uint256[](uint256(MAX_SOURCES) + 1);
        uint8 n = disco.activeRouteCountFor(CDT_ASSET_KEY);
        if (n > MAX_SOURCES) n = MAX_SOURCES;

        for (uint8 i = 0; i < n; i++) {
            uint8 routeIdx = disco.activeRouteIndexAt(CDT_ASSET_KEY, i);
            V3PoolSelector.Route memory route = disco.routeAt(CDT_ASSET_KEY, routeIdx);
            (uint256 p, bool ok) = uniAdapter.readRoute(route, CDT_TWAP_SECS);
            if (ok && p != 0) {
                readings[m] = p;
                m++;
            }
        }

        // Median boost: only when at least one PRIMARY (LP) source survived.
        if (m >= 1) {
            (uint256 cl, bool clok) = chainlinkAdapter.readPrice(CDT_ASSET_KEY);
            if (clok && cl != 0) {
                readings[m] = cl;
                m++;
            }
        }
    }

    /// @notice Median of the first `n` entries (in-place insertion sort; small
    ///         fixed array). Mirrors `Oracle._medianOf`.
    function _median(uint256[] memory arr, uint8 n) internal pure returns (uint256) {
        if (n == 0) return 0;
        for (uint8 i = 1; i < n; i++) {
            uint256 v = arr[i];
            uint8 j = i;
            while (j > 0 && arr[j - 1] > v) {
                arr[j] = arr[j - 1];
                j--;
            }
            arr[j] = v;
        }
        if (n % 2 == 1) return arr[n / 2];
        return (arr[n / 2 - 1] + arr[n / 2]) / 2;
    }

    /// @notice Copy the first `n` entries into a right-sized array.
    function _trim(uint256[] memory arr, uint8 n) internal pure returns (uint256[] memory out) {
        out = new uint256[](n);
        for (uint8 i = 0; i < n; i++) {
            out[i] = arr[i];
        }
    }
}
