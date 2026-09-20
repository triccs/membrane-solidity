// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.19 <0.9.0;

// Standalone oracle-shape mocks used to compare Morpho `liquidate` gas under
// different oracle read patterns (M7b/M7c in gas-audit/morpho/MorphoLiquidateGas.t.sol).
//
// Deliberately does NOT import anything from lib/morpho-blue: these contracts
// only need to expose a `price()` function whose selector matches Morpho's
// `IOracle.price()` (function price() external view returns (uint256)) —
// Morpho calls the oracle through a low-level interface cast, so ABI
// compatibility does not require inheriting Morpho's interface. Keeping this
// file import-free lets it be reused verbatim on the Membrane side to shape
// its own oracle-adapter gas measurements.

/// @notice Minimal Chainlink AggregatorV3Interface surface — just the one
/// function every "Chainlink-shaped" oracle adapter actually calls.
interface IAggregatorV3Minimal {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Minimal Pendle-style PT-oracle surface — just the one function a
/// "TWAP-shaped" oracle adapter calls to get a PT-to-asset conversion rate.
interface IPtOracleMinimal {
    function getPtToAssetRate(address market, uint32 duration) external view returns (uint256 rate);
}

/// @notice Mock Chainlink feed. `answer` is 8-decimal-style, matching real
/// Chainlink USD feeds, so `ChainlinkShapedOracle` can rescale it up to
/// Morpho's 1e36 oracle-price scale with a single stored multiplier.
contract AggregatorV3Mock is IAggregatorV3Minimal {
    int256 public answer;

    function setAnswer(int256 newAnswer) external {
        answer = newAnswer;
    }

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer_, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Mock Pendle-style PT-oracle. The rate is deliberately split across
/// four storage slots and summed back together on read, to simulate a real
/// TWAP oracle's internal observation-buffer reads (4 SLOADs) rather than a
/// single cached value.
contract PtOracleMock is IPtOracleMinimal {
    uint256 public obs0;
    uint256 public obs1;
    uint256 public obs2;
    uint256 public obs3;

    constructor(uint256 rate) {
        _setRate(rate);
    }

    function setRate(uint256 rate) external {
        _setRate(rate);
    }

    function _setRate(uint256 rate) internal {
        uint256 quarter = rate / 4;
        obs0 = quarter;
        obs1 = quarter;
        obs2 = quarter;
        obs3 = rate - 3 * quarter;
    }

    function getPtToAssetRate(address, uint32) external view returns (uint256) {
        return obs0 + obs1 + obs2 + obs3;
    }
}

/// @notice "Chainlink-shaped" oracle: ONE external call plus TWO SLOADs, then a
/// single multiplication to reach Morpho's 1e36 oracle-price scale. The two
/// SLOADs are (1) the feed's stored `answer` slot, read inside the
/// `feed.latestRoundData()` callee frame, and (2) this adapter's own `scale`
/// slot, read in its own frame. Only `scale` is local; the answer SLOAD is paid
/// on the far side of the external call, but both land inside `liquidate`'s
/// measurement window.
/// @dev With `scale = 1e28` and an 8-decimal `answer`, `price() == answer * 1e28`,
/// so `answer = 1e8` reproduces the 1:1 (`1e36`) price used elsewhere in the
/// gas-audit suite, and `answer = 0.9e8` reproduces the 10% drop.
contract ChainlinkShapedOracle {
    IAggregatorV3Minimal public immutable FEED;
    uint256 public scale;

    constructor(IAggregatorV3Minimal feed, uint256 scale_) {
        FEED = feed;
        scale = scale_;
    }

    function price() external view returns (uint256) {
        (, int256 answer,,,) = FEED.latestRoundData();
        return uint256(answer) * scale;
    }
}

/// @notice "TWAP-shaped" oracle: one external call into a Pendle-style PT
/// oracle (4 internal SLOADs of a simulated observation buffer) to get a
/// PT-to-asset rate, then one external call to a Chainlink-style underlying
/// feed (1 SLOAD of its `answer` slot), then a multiplication to reach Morpho's
/// 1e36 oracle-price scale — 2 external calls and 5 SLOADs in total, versus
/// OracleMock's single SLOAD.
/// @dev With `ptToAssetRate` WAD-scaled (1e18) and an 8-decimal `answer`,
/// `price() == ptToAssetRate * answer * 1e10`, so `ptToAssetRate = 1e18` and
/// `answer = 1e8` reproduce the 1:1 (`1e36`) price, and `answer = 0.9e8`
/// reproduces the 10% drop — identical price levels to `ChainlinkShapedOracle`
/// so M7b/M7c differ only in oracle-read gas shape, not in position math.
contract TwapShapedOracle {
    IPtOracleMinimal public immutable PT_ORACLE;
    IAggregatorV3Minimal public immutable UNDERLYING_FEED;
    address public immutable PT_MARKET;
    uint32 public immutable TWAP_DURATION;

    constructor(IPtOracleMinimal ptOracle, IAggregatorV3Minimal underlyingFeed, address ptMarket, uint32 twapDuration) {
        PT_ORACLE = ptOracle;
        UNDERLYING_FEED = underlyingFeed;
        PT_MARKET = ptMarket;
        TWAP_DURATION = twapDuration;
    }

    function price() external view returns (uint256) {
        uint256 ptToAssetRate = PT_ORACLE.getPtToAssetRate(PT_MARKET, TWAP_DURATION);
        (, int256 answer,,,) = UNDERLYING_FEED.latestRoundData();
        return (ptToAssetRate * uint256(answer)) * 1e10;
    }
}
