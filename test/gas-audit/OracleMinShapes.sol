// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "../../contracts/interfaces/IAggregatorV3.sol";
import {IOracleTemplateFactory} from "../../contracts/interfaces/IOracleTemplateFactory.sol";

/// @notice The price surface `Cdp` reads (`IOracleMin`, declared at
///         contracts/Cdp.sol:52-58). Re-declared here so the adapters below do
///         not have to import the 5,000-line Cdp just to name two selectors.
interface IOracleMinShape {
    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp);
    function isPriceSafe(bytes32 asset) external view returns (bool);
}

/// @notice The one function both `ChainlinkShapedOracle` and `TwapShapedOracle`
///         (gas-audit/morpho/OracleShapes.sol) expose.
interface IShapedPrice {
    function price() external view returns (uint256);
}

/// @title  OracleMinShapeAdapter
/// @notice Thin `IOracleMin` face over the SHARED oracle-shape mocks in
///         `gas-audit/morpho/OracleShapes.sol`, so Membrane's `S7b`/`S7c` and
///         Morpho's `M7b`/`M7c` price through byte-identical oracle machinery
///         and the two protocols' oracle-read cost is comparable rather than
///         each being measured against its own bespoke stub.
///
///         The shape mocks answer on Morpho's 1e36 price scale; Membrane's
///         `IOracleMin` is 1e18-fixed, so `SCALE_DIVISOR` (1e18) is the ONLY
///         thing this adapter does on top of the shared shape — one DIV, no
///         extra SLOAD, so it does not contaminate the comparison.
///
///         Denoms other than `SHAPED_DENOM` (in practice `CDT`, read by
///         `Cdp._creditPriceWithSource`) are served from a flat mapping — one
///         cold SLOAD, i.e. exactly the `RW_Oracle` stub's shape, so only the
///         collateral leg differs between the shaped and unshaped scenarios.
contract OracleMinShapeAdapter is IOracleMinShape {
    bytes32 public immutable SHAPED_DENOM;
    address public immutable SHAPE;
    uint256 public immutable SCALE_DIVISOR;

    mapping(bytes32 => uint256) public flatPrice;

    constructor(bytes32 shapedDenom, address shape, uint256 scaleDivisor) {
        SHAPED_DENOM = shapedDenom;
        SHAPE = shape;
        SCALE_DIVISOR = scaleDivisor;
    }

    function setFlatPrice(bytes32 denom, uint256 price18) external {
        flatPrice[denom] = price18;
    }

    function getPrice(bytes32 asset) external view returns (uint256, uint256) {
        if (asset == SHAPED_DENOM) {
            return (IShapedPrice(SHAPE).price() / SCALE_DIVISOR, block.timestamp);
        }
        return (flatPrice[asset], block.timestamp);
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        return true;
    }
}

/// @notice Settable Chainlink aggregator double. Behaviourally identical to
///         `MockAggregator` (test/OracleAdapters.t.sol:12-56) — the round data
///         defaults (`roundId == answeredInRound == 1`) already clear the H13
///         carried-forward-round check in `ChainlinkAdapter.readPrice`.
/// @dev    `decimals()` is cosmetic: `ChainlinkAdapter` trusts the
///         `feedDecimals` argument passed to `setFeed` and never calls it
///         (contracts/oracle/ChainlinkAdapter.sol:68-70, 103-109).
contract GasAuditAggregator is IAggregatorV3 {
    uint8 public dec;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 dec_) {
        dec = dec_;
    }

    function set(int256 a, uint256 u) external {
        answer = a;
        updatedAt = u;
    }

    function decimals() external view returns (uint8) {
        return dec;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @notice The ONE non-production component of the `S7d` recipe.
///         `Oracle.setAdapterSource` (contracts/Oracle.sol:259-266) only accepts
///         an adapter the canonical `OracleTemplateFactory` minted, and that
///         factory has exactly two template kinds — `Erc4626Unwrap` and
///         `ExpirySeries` (contracts/oracle/OracleTemplateFactory.sol:224-233,
///         279-312). There is NO Chainlink template, so a real
///         `ChainlinkAdapter` can never be authorised by the real factory
///         today. This 4-line double stands in for that authorisation
///         boundary ONLY; the `Oracle` and the `ChainlinkAdapter` either side
///         of it are the real contracts.
contract StubOracleFactory is IOracleTemplateFactory {
    mapping(address => bool) public isAdapter;

    function approve(address adapter) external {
        isAdapter[adapter] = true;
    }
}

/// @notice Control targets. `noop()` is the instrument floor (an empty external
///         function on a bare contract); `probeBasefee()` records `block.basefee`
///         as seen INSIDE a top-level external call, which is the frame
///         `--isolate` re-frames as its own transaction.
contract GasAuditControls {
    uint256 public lastBasefee;

    function noop() external {}

    function probeBasefee() external returns (uint256) {
        lastBasefee = block.basefee;
        return lastBasefee;
    }
}
