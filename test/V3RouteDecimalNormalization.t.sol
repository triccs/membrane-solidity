// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool} from "./Stream1/mocks/MockV3.sol";

contract RouteDecimalToken {
    uint8 public immutable decimals;
    constructor(uint8 decimals_) { decimals = decimals_; }
}

contract RouteInvalidDecimals {
    // Deliberately malformed metadata: does not fit the ERC20 uint8 return type.
    function decimals() external pure returns (uint256) { return 256; }
}

/// @dev A hostile word getter used as either ERC20 metadata or pool token0().
contract RouteHostileWord {
    uint256 internal immutable mode;
    address public immutable token1;

    constructor(uint256 mode_, address goodToken) {
        mode = mode_;
        token1 = goodToken;
    }

    function observe(uint32[] calldata) external pure
        returns (int56[] memory ticks, uint160[] memory liquidity)
    {
        ticks = new int56[](2);
        liquidity = new uint160[](2);
    }

    fallback() external {
        uint256 selected = mode;
        assembly {
            switch selected
            case 0 { for {} 1 {} {} } // consumes all forwarded gas
            case 1 { mstore(0, 18) return(0, 0x10000) } // 64 KiB with a valid leading word
            case 2 { mstore(0, 18) return(0, 31) } // truncated ABI word
            default { mstore(0, 18) return(0, 0x100000) } // callee memory bomb
        }
    }
}

contract V3RouteDecimalNormalizationTest is Test {
    uint32 internal constant WINDOW = 3600;

    function _route(MockV3Pool p, bool forward) internal pure returns (V3PoolSelector.Route memory r) {
        r.length = 1;
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = address(p);
        r.fees[0] = 500;
        r.zeroForOne[0] = forward;
    }

    function _pool(uint8 d0, uint8 d1, int24 tick) internal returns (MockV3Pool p) {
        p = new MockV3Pool(address(new RouteDecimalToken(d0)), address(new RouteDecimalToken(d1)), 1e18);
        p.setMeanTick(tick, WINDOW);
        p.setHarmonicLiquidity(1e18, WINDOW);
    }

    function _assertBoth(V3PoolSelector.Route memory r, uint256 expected) internal view {
        assertEq(V3PoolSelector.getRouteTwap(r, WINDOW), expected, "TWAP");
        assertEq(V3PoolSelector.evalRoute(r, WINDOW).price18, expected, "health TWAP");
    }

    function _assertNearParity(uint8 d0, uint8 d1, int24 tick, bool forward) internal {
        V3PoolSelector.Route memory r = _route(_pool(d0, d1, tick), forward);
        uint256 px = V3PoolSelector.getRouteTwap(r, WINDOW);
        assertApproxEqRel(px, 1e18, 1e14, "one tick around whole-token parity");
        assertEq(V3PoolSelector.evalRoute(r, WINDOW).price18, px);
    }

    function test_18To6_BothPoolOrientations() public {
        _assertNearParity(18, 6, -276325, true);
        _assertNearParity(6, 18, 276325, false);
    }

    function test_6To18_BothPoolOrientations() public {
        _assertNearParity(6, 18, 276325, true);
        _assertNearParity(18, 6, -276325, false);
    }

    function test_NonParRates_AreNotClampedToOne() public {
        V3PoolSelector.Route memory two = _route(_pool(18, 6, -269393), true);
        V3PoolSelector.Route memory half = _route(_pool(18, 6, -283256), true);
        assertApproxEqRel(V3PoolSelector.getRouteTwap(two, WINDOW), 2e18, 1e14);
        assertApproxEqRel(V3PoolSelector.getRouteTwap(half, WINDOW), 5e17, 1e14);
        assertEq(V3PoolSelector.evalRoute(two, WINDOW).price18, V3PoolSelector.getRouteTwap(two, WINDOW));
        assertEq(V3PoolSelector.evalRoute(half, WINDOW).price18, V3PoolSelector.getRouteTwap(half, WINDOW));
    }

    function test_TwoHop_ComposesDifferentNativeDecimals() public {
        RouteDecimalToken asset = new RouteDecimalToken(18);
        RouteDecimalToken bridge = new RouteDecimalToken(8);
        RouteDecimalToken quote = new RouteDecimalToken(6);
        MockV3Pool p0 = new MockV3Pool(address(asset), address(bridge), 1e18);
        // Reverse orientation for the second hop.
        MockV3Pool p1 = new MockV3Pool(address(quote), address(bridge), 1e18);
        p0.setMeanTick(-230270, WINDOW);
        p1.setMeanTick(46054, WINDOW);
        V3PoolSelector.Route memory r;
        r.length = 2;
        r.pools = new address[](2);
        r.fees = new uint24[](2);
        r.zeroForOne = new bool[](2);
        r.pools[0] = address(p0);
        r.pools[1] = address(p1);
        r.zeroForOne[0] = true;
        r.zeroForOne[1] = false;
        uint256 price = V3PoolSelector.getRouteTwap(r, WINDOW);
        assertApproxEqRel(price, 1e18, 2e14);
        assertEq(V3PoolSelector.evalRoute(r, WINDOW).price18, price);
    }

    function test_EqualHighDecimals_255Supported() public {
        _assertBoth(_route(_pool(255, 255, 0), true), 1e18);
        _assertBoth(_route(_pool(0, 0, 0), false), 1e18);
    }

    function test_RepresentableTickEdges_ExactIntegerReference() public {
        // References calculated with Python Fraction from canonical TickMath
        // MIN/MAX_SQRT_RATIO, squaring first, applying decimal scale, flooring once.
        _assertBoth(_route(_pool(114, 18, -887272), true),
            2938956808774311200056207984069752269382013436249285713473448126004575030579);
        _assertBoth(_route(_pool(18, 114, 887272), false),
            2938956807585584838703417274768499786025567439426555202220423791171615250625);
        _assertBoth(_route(_pool(0, 50, 887272), true), 3402567);
        _assertBoth(_route(_pool(50, 0, -887272), false), 3402567);
        _assertBoth(_route(_pool(38, 0, -887272), true), 293895680877431120);
        _assertBoth(_route(_pool(0, 38, 887272), false), 293895680758558483);
    }

    function test_NonzeroTicks_DifferentialExactFractionReferences() public {
        // Independent Python Fraction references using canonical TickMath test
        // vectors: sqrt(1) = 79232123823359799118286999568 and
        // sqrt(-1) = 79224201403219477170569942574. For each case evaluate
        // Fraction(sqrt^2, 2^192) (or its reciprocal) * 10^(18+dIn-dOut),
        // then floor ONCE. Large outputs expose fractional precision loss.
        _assertBoth(_route(_pool(18, 6, 1), true), 1000100000000000000000000000016);
        _assertBoth(_route(_pool(18, 6, 1), false), 999900);
        _assertBoth(_route(_pool(6, 18, 1), true), 1000100);
        _assertBoth(_route(_pool(6, 18, 1), false), 999900009999000099990000999883);
        _assertBoth(_route(_pool(18, 6, -1), true), 999900009999000099990000999922);
        _assertBoth(_route(_pool(18, 6, -1), false), 1000099);
        _assertBoth(_route(_pool(6, 18, -1), true), 999900);
        _assertBoth(_route(_pool(6, 18, -1), false), 1000099999999999999999999999977);
        _assertBoth(_route(_pool(250, 240, 1), true), 10001000000000000000000000000);
        _assertBoth(_route(_pool(250, 240, -1), false), 100009999);
        _assertBoth(_route(_pool(77, 80, 1), false), 999900009999000099990);
        _assertBoth(_route(_pool(77, 80, -1), true), 999900009999000);
    }

    function test_UnrepresentablePrices_FailClosed() public {
        _assertBoth(_route(_pool(255, 0, 0), true), 0);
        _assertBoth(_route(_pool(0, 255, 0), true), 0);
        _assertBoth(_route(_pool(255, 0, 887272), true), 0);
        _assertBoth(_route(_pool(0, 255, -887272), false), 0);
    }

    function test_MetadataAbsentOrMalformed_FailsClosed() public {
        address good = address(new RouteDecimalToken(18));
        MockV3Pool noMetadata = new MockV3Pool(good, address(0xBAD), 1e18);
        _assertBoth(_route(noMetadata, true), 0);
        _assertBoth(_route(noMetadata, false), 0);
        MockV3Pool badMetadata = new MockV3Pool(good, address(new RouteInvalidDecimals()), 1e18);
        _assertBoth(_route(badMetadata, true), 0);
    }

    /// @dev Bounded outer call proves hostile metadata cannot exhaust the
    ///      route scan's entire gas allowance; both public price paths survive.
    function readBoth(address pool) external view returns (uint256, uint256) {
        V3PoolSelector.Route memory r = _route(MockV3Pool(pool), true);
        return (V3PoolSelector.getRouteTwap(r, WINDOW), V3PoolSelector.evalRoute(r, WINDOW).price18);
    }

    function test_HostileMetadata_GasAndReturndataFailClosed() public {
        address good = address(new RouteDecimalToken(18));
        for (uint256 mode = 0; mode < 4; ++mode) {
            MockV3Pool p = new MockV3Pool(good, address(new RouteHostileWord(mode, good)), 1e18);
            (uint256 twap, uint256 health) = this.readBoth{gas: 400_000}(address(p));
            assertEq(twap, 0);
            assertEq(health, 0);
        }
    }

    function test_HostilePoolTokenGetter_GasAndReturndataFailClosed() public {
        address good = address(new RouteDecimalToken(18));
        for (uint256 mode = 0; mode < 4; ++mode) {
            RouteHostileWord p = new RouteHostileWord(mode, good);
            (uint256 twap, uint256 health) = this.readBoth{gas: 400_000}(address(p));
            assertEq(twap, 0);
            assertEq(health, 0);
        }
    }

    function test_ReserveRemainsInTrustedNativeUnits() public {
        MockV3Pool p = _pool(18, 6, 0);
        V3PoolSelector.RouteEval memory e = V3PoolSelector.evalRoute(_route(p, true), WINDOW);
        assertEq(e.price18, 1e30);
        assertEq(e.trustedToken, p.token1());
        assertEq(e.trustedReserveRaw, 1e18);
    }

    function test_Volatility_UsesSameDecimalNormalization() public {
        MockV3Pool p = _pool(18, 6, 0);
        p.setSlot0SqrtPriceX96(uint160(1 << 96));
        assertEq(V3PoolSelector.routeVolProxy(_route(p, true), WINDOW), 0);
        assertEq(V3PoolSelector.routeVolProxy(_route(p, false), WINDOW), 0);
    }

    function test_Volatility_UnequalSpotAndTwap_BothOrientations() public {
        MockV3Pool p = _pool(18, 6, 0);
        // sqrtP=5/4 gives spot=25/16: forward deviation=9/16,
        // reverse spot=16/25 gives reverse deviation=9/25.
        p.setSlot0SqrtPriceX96(uint160((uint256(1) << 96) * 5 / 4));
        assertEq(V3PoolSelector.routeVolProxy(_route(p, true), WINDOW), 562500000000000000);
        assertEq(V3PoolSelector.routeVolProxy(_route(p, false), WINDOW), 360000000000000000);
    }

    function test_Volatility_ExtremeSpot_CapsWithoutMultiplicationOverflow() public {
        MockV3Pool p = _pool(18, 6, 0);
        p.setSlot0SqrtPriceX96(type(uint160).max);
        // A valid representable spot near 3e68 would overflow diff*1e18.
        assertEq(V3PoolSelector.routeVolProxy(_route(p, true), WINDOW), 1e18);
        p.setSlot0SqrtPriceX96(uint160(uint256(2) << 96));
        assertEq(V3PoolSelector.routeVolProxy(_route(p, true), WINDOW), 1e18);
        assertEq(V3PoolSelector.routeVolProxy(_route(p, false), WINDOW), 750000000000000000);
    }

    function test_TwoHop_ProductOverflow_FailsClosedWithoutRevert() public {
        MockV3Pool p0 = _pool(18, 18, 800000);
        MockV3Pool p1 = _pool(18, 18, 800000);
        V3PoolSelector.Route memory r;
        r.length = 2;
        r.pools = new address[](2);
        r.fees = new uint24[](2);
        r.zeroForOne = new bool[](2);
        r.pools[0] = address(p0);
        r.pools[1] = address(p1);
        r.zeroForOne[0] = true;
        r.zeroForOne[1] = true;
        _assertBoth(r, 0);
    }

    function testFuzz_AnyUint8Decimals_AtUnitAtomicRatio(uint8 d0, uint8 d1, bool forward) public {
        int256 exponent = forward ? int256(18 + uint256(d0)) - int256(uint256(d1))
            : int256(18 + uint256(d1)) - int256(uint256(d0));
        uint256 expected = exponent < 0 || exponent > 77 ? 0 : 10 ** uint256(exponent);
        _assertBoth(_route(_pool(d0, d1, 0), forward), expected);
    }
}
