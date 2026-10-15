// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Equal-decimal token fixture for routes that read ERC20 metadata.
contract MockV3Token is ERC20 {
    constructor() ERC20("V3 test token", "V3") {}
}

/// @notice REMEDIATION (Stream 1 / Phase O): in-memory mocks for the V3
///         pool / factory ABI surface consumed by V3PoolSelector. Used by
///         the Stream-1 regression-test bundle so we don't need a live
///         Uniswap deployment.

contract MockV3Pool {
    address public token0;
    address public token1;
    uint128 public liquidity;
    bool public observeReverts;
    int56 public tickCumulativeStart;
    int56 public tickCumulativeEnd;

    // REMEDIATION (Phase O.1.A): mock-controllable slot0 for routeVolProxy
    // testing. Default 0 keeps backward compatibility with the existing
    // Stream-1 fixtures (returns dev=1e18 ⇒ score collapses to zero).
    uint160 public slot0SqrtPriceX96;
    bool public slot0Reverts;

    // ORACLE_ROUTE_HEALTH §4/§5: configurable seconds-per-liquidity cumulative
    // (for harmonic-mean liquidity) + observation cardinality (for maturity).
    // Defaults of 0 preserve every pre-existing fixture (splDelta == 0 ⇒
    // liquidity unknown ⇒ floor fails closed only when a floor is set).
    uint160 public splStart;
    uint160 public splEnd;
    uint16 public observationCardinalityVal;

    constructor(address token0_, address token1_, uint128 liquidity_) {
        token0 = token0_;
        token1 = token1_;
        liquidity = liquidity_;
    }

    function setLiquidity(uint128 l) external { liquidity = l; }

    function setObserveRevert(bool b) external { observeReverts = b; }

    function setSlot0SqrtPriceX96(uint160 v) external { slot0SqrtPriceX96 = v; }

    function setSlot0Reverts(bool b) external { slot0Reverts = b; }

    function setSecondsPerLiquidity(uint160 start_, uint160 end_) external {
        splStart = start_;
        splEnd = end_;
    }

    /// @notice Set seconds-per-liquidity delta to imply a target harmonic-mean
    ///         liquidity `L` over `window`: Δspl = (window << 128) / L.
    function setHarmonicLiquidity(uint128 L, uint32 window) external {
        require(L > 0, "L=0");
        splStart = 0;
        splEnd = uint160((uint256(window) << 128) / uint256(L));
    }

    function setCardinality(uint16 c) external { observationCardinalityVal = c; }

    /// @notice Set the cumulative ticks. The mock returns `[start, end]`
    ///         per `observe([secondsAgo, 0])` — meanTick = (end-start)/window.
    function setCumulativeTicks(int56 start_, int56 end_) external {
        tickCumulativeStart = start_;
        tickCumulativeEnd = end_;
    }

    /// @notice Set the mean tick over a given window. Helper for tests.
    function setMeanTick(int24 meanTick, uint32 secondsAgo) external {
        int56 product = int56(meanTick) * int56(int32(secondsAgo));
        tickCumulativeStart = 0;
        tickCumulativeEnd = product;
    }

    function observe(uint32[] calldata)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128)
    {
        require(!observeReverts, "OLD");
        tickCumulatives = new int56[](2);
        tickCumulatives[0] = tickCumulativeStart;
        tickCumulatives[1] = tickCumulativeEnd;
        secondsPerLiquidityCumulativeX128 = new uint160[](2);
        secondsPerLiquidityCumulativeX128[0] = splStart;
        secondsPerLiquidityCumulativeX128[1] = splEnd;
    }

    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        )
    {
        require(!slot0Reverts, "SLOT0_REVERT");
        return (slot0SqrtPriceX96, 0, 0, observationCardinalityVal, 0, 0, true);
    }
}

contract MockV3Factory {
    mapping(bytes32 => address) internal _pools;

    function _key(address a, address b, uint24 fee) internal pure returns (bytes32) {
        (address lo, address hi) = a < b ? (a, b) : (b, a);
        return keccak256(abi.encode(lo, hi, fee));
    }

    function setPool(address a, address b, uint24 fee, address pool) external {
        _pools[_key(a, b, fee)] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        return _pools[_key(a, b, fee)];
    }
}
