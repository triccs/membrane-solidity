// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ChainlinkAdapter} from "../contracts/oracle/ChainlinkAdapter.sol";
import {UniswapV3Adapter} from "../contracts/oracle/UniswapV3Adapter.sol";
import {IAggregatorV3} from "../contracts/interfaces/IAggregatorV3.sol";
import {DenomResolver} from "../contracts/oracle/DenomResolver.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @notice Mock Chainlink aggregator with settable round data.
contract MockAggregator is IAggregatorV3 {
    uint8 public dec;
    int256 public answer;
    uint256 public updatedAt;
    bool public doRevert;

    constructor(uint8 dec_) {
        dec = dec_;
    }

    function set(int256 a, uint256 u) external {
        answer = a;
        updatedAt = u;
    }

    function setRevert(bool r) external {
        doRevert = r;
    }

    // H13: allow tests to set roundId / answeredInRound and a distinct startedAt.
    uint80 public roundId_ = 1;
    uint80 public answeredInRound_ = 1;
    uint256 public startedAt_;
    bool internal startedAtSet;

    function setRounds(uint80 r, uint80 air) external {
        roundId_ = r;
        answeredInRound_ = air;
    }

    function setStartedAt(uint256 s) external {
        startedAt_ = s;
        startedAtSet = true;
    }

    function decimals() external view returns (uint8) {
        return dec;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!doRevert, "agg revert");
        uint256 sa = startedAtSet ? startedAt_ : updatedAt;
        return (roundId_, answer, sa, updatedAt, answeredInRound_);
    }
}

contract OracleAdaptersTest is Test {
    ChainlinkAdapter cl;
    UniswapV3Adapter uni;
    MockAggregator agg;
    address admin = address(0xA11CE);
    bytes32 constant ASSET = keccak256("ASSET");

    function setUp() public {
        cl = new ChainlinkAdapter(admin);
        uni = new UniswapV3Adapter(admin);
        agg = new MockAggregator(8);
        vm.warp(1_000_000);
    }

    // ----------------------------------------------------------------- Chainlink

    function test_chainlink_kind_and_notPrimary() public view {
        assertEq(cl.sourceKind(), 1);
        assertFalse(cl.canBePrimary());
    }

    function test_chainlink_unsetFeed_returnsNotOk() public view {
        (uint256 p, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok);
        assertEq(p, 0);
    }

    function test_chainlink_scales8DecimalsTo18() public {
        vm.prank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        agg.set(1e8, block.timestamp); // $1.00 at 8 decimals
        (uint256 p, bool ok) = cl.readPrice(ASSET);
        assertTrue(ok);
        assertEq(p, 1e18);
    }

    function test_chainlink_rejectsStale() public {
        vm.prank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        agg.set(1e8, block.timestamp - 2 hours);
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok);
    }

    function test_chainlink_rejectsNonPositive() public {
        vm.prank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        agg.set(0, block.timestamp);
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok);
    }

    /// @notice REGRESSION (H13): a carried-forward stale round
    ///         (`answeredInRound < roundId`) is rejected.
    function test_chainlink_H13_RejectsIncompleteRound() public {
        vm.prank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        agg.set(100e8, block.timestamp);
        agg.setRounds(5, 4); // answeredInRound(4) < roundId(5)
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok, "H13: carried-forward stale round rejected");
    }

    /// @notice REGRESSION (H13): with an L2 sequencer feed wired, a DOWN
    ///         sequencer rejects the price.
    function test_chainlink_H13_SequencerDownRejected() public {
        vm.startPrank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        MockAggregator seq = new MockAggregator(0);
        seq.set(1, block.timestamp - 2 hours); // answer==1 ⇒ sequencer down
        cl.setSequencerUptimeFeed(address(seq));
        vm.stopPrank();
        agg.set(100e8, block.timestamp);
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok, "H13: sequencer down rejected");
    }

    /// @notice REGRESSION (H13): a price read inside the post-restart grace
    ///         window is rejected; after the window it is accepted.
    function test_chainlink_H13_SequencerGracePeriod() public {
        vm.startPrank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        MockAggregator seq = new MockAggregator(0);
        cl.setSequencerUptimeFeed(address(seq));
        vm.stopPrank();
        agg.set(100e8, block.timestamp);

        // Up, but restarted only 100s ago (< 1h grace) ⇒ reject.
        seq.set(0, 0);
        seq.setStartedAt(block.timestamp - 100);
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok, "H13: within grace window rejected");

        // Up, restarted 2h ago (> grace) ⇒ accept.
        seq.setStartedAt(block.timestamp - 2 hours);
        (, bool ok2) = cl.readPrice(ASSET);
        assertTrue(ok2, "H13: after grace window accepted");
    }

    function test_chainlink_revertingFeed_returnsNotOk() public {
        vm.prank(admin);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
        agg.set(1e8, block.timestamp);
        agg.setRevert(true);
        (, bool ok) = cl.readPrice(ASSET);
        assertFalse(ok);
    }

    function test_chainlink_onlyAdminSetsFeed() public {
        vm.expectRevert(ChainlinkAdapter.NotAdmin.selector);
        cl.setFeed(ASSET, address(agg), 8, 1 hours);
    }

    // ----------------------------------------------------------------- Uniswap

    function test_uni_kind_and_isPrimary() public view {
        assertEq(uni.sourceKind(), 0);
        assertTrue(uni.canBePrimary());
    }

    function test_uni_unconfigured_returnsNotOk() public view {
        (uint256 p, bool ok) = uni.readPrice(ASSET);
        assertFalse(ok);
        assertEq(p, 0);
    }

    function test_uni_onlyAdminSetsRoute() public {
        V3PoolSelector.Route memory r = _emptyRoute();
        vm.expectRevert(UniswapV3Adapter.NotAdmin.selector);
        uni.setAssetRoute(ASSET, r, 8 hours);
    }

    function test_uni_zeroLengthRoute_returnsNotOk() public view {
        V3PoolSelector.Route memory r = _emptyRoute();
        (uint256 p, bool ok) = uni.readRoute(r, 8 hours);
        assertFalse(ok);
        assertEq(p, 0);
    }

    // ----------------------------------------------------------------- DenomResolver

    function test_denom_usd_passthrough() public pure {
        assertEq(DenomResolver.toUsd(123e16, DenomResolver.DENOM_USD, 0), 123e16);
    }

    function test_denom_usdc_par() public pure {
        assertEq(DenomResolver.toUsd(123e16, DenomResolver.DENOM_USDC, 0), 123e16);
    }

    function test_denom_usdc_convertedByQuotePrice() public pure {
        // quote token worth $0.99 ⇒ reading scaled down.
        assertEq(DenomResolver.toUsd(1e18, DenomResolver.DENOM_USDC, 99e16), 99e16);
    }

    function _emptyRoute() internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](0);
        r.fees = new uint24[](0);
        r.zeroForOne = new bool[](0);
        r.length = 0;
    }

    // ----------------------------------------------------------------- L0: external-boundary conformance
    // The Chainlink IAggregatorV3 is a HAND-DECLARED interface to a contract we
    // do NOT own/vendor. A green mock-based suite is L0-blind: the mock matches
    // OUR interface, so it cannot catch interface↔real-ABI drift. These gate
    // the boundary itself (formal-verification skill, L0).

    /// @notice Pinned-selector: function name + arity match the canonical
    ///         Chainlink AggregatorV3Interface (chainlink/contracts
    ///         src/v0.8/shared/interfaces/AggregatorV3Interface.sol).
    function test_IAggregatorV3_AbiMatches_Selectors() public pure {
        assertEq(IAggregatorV3.latestRoundData.selector, bytes4(keccak256("latestRoundData()")));
        assertEq(IAggregatorV3.decimals.selector, bytes4(keccak256("decimals()")));
    }

    /// @notice Live-ABI conformance: decode the 5-tuple from a REAL mainnet
    ///         Chainlink feed through our hand-declared interface — the only
    ///         check that proves the return-tuple layout (which the no-arg
    ///         selector cannot). Skipped when FORK_URL is unset; run in CI.
    function test_IAggregatorV3_ForkConformance() public {
        string memory rpc = vm.envOr("FORK_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        // Mainnet USDC/USD feed.
        IAggregatorV3 feed = IAggregatorV3(0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6);
        (uint80 roundId, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertGt(roundId, 0);
        assertGt(answer, 0);
        assertGt(updatedAt, 0);
        assertEq(feed.decimals(), 8);
    }
}
