// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool, MockV3Factory} from "./mocks/MockV3.sol";
import {NormalMockERC20} from "./FeeOnTransferRejection.t.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): regression tests for the
///         starting-LTV cap at MAX_STARTING_LTV (40%) on the Disco-driven
///         `maybeOnboard` entry. Mirrors qnt
///         `onboarding_oracle_voting.qnt` action `RegisterAsset` invariant
///         that the bootstrap LTV is bounded.
contract StartingLtvTest is Test {
    Collateral internal col;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);
    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        col = new Collateral(OWNER, GOV, genesis);
        // Phase O Stream 3.A — fold setLtvDiscoContract into `initialize`.
        vm.prank(OWNER);
        col.initialize(address(0), MOCK_DISCO);
    }

    function _dummyRoute() internal pure returns (V3PoolSelector.Route memory route) {
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
    }

    function test_MaybeOnboard_AcceptsCapAt40Pct() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _dummyRoute(), MembraneConstants.MAX_STARTING_LTV, we);
        assertTrue(col.assetExists(OSMO));
        assertEq(col.currentMaxLTV(OSMO), MembraneConstants.MAX_STARTING_LTV);
    }

    function test_MaybeOnboard_RejectsAbove40Pct() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        vm.expectRevert(
            abi.encodeWithSelector(
                Collateral.StartingLtvAboveCap.selector,
                MembraneConstants.MAX_STARTING_LTV + 1,
                MembraneConstants.MAX_STARTING_LTV
            )
        );
        col.maybeOnboard(OSMO, _dummyRoute(), MembraneConstants.MAX_STARTING_LTV + 1, we);
    }

    function test_MaybeOnboard_AcceptsAt39Pct() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _dummyRoute(), 39e16, we);
        assertEq(col.currentMaxLTV(OSMO), 39e16);
    }

    function test_MaybeOnboard_AcceptsZero() public {
        // Zero is a valid bootstrap LTV (asset cannot be borrowed against
        // until Disco supply lands post-window; the on-chain LTV is the
        // floor not the cap).
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _dummyRoute(), 0, we);
        assertEq(col.currentMaxLTV(OSMO), 0);
    }
}

// =====================================================================
// REMEDIATION (Phase O.1.A): peer-ranked projectedStartingLtv tests.
// =====================================================================

/// @notice Phase O.1.A regression suite for `LtvDisco.projectedStartingLtv`'s
///         peer-ranking algorithm. The setup wires Disco + Collateral +
///         MockV3Factory with three genesis peer assets registered, then
///         exercises the rank-percentile path under controlled liquidity
///         differentials. Each peer asset's V3 pool exposes a fixed
///         `liquidity()` reading and zero spot-vs-twap deviation so the
///         score reduces to TVL.
///
///         Math:
///           score(asset)  := bestTvl × volInverse / 1e18
///                          = liquidity  (when volInverse = 1e18)
///           rank          := |{p ∈ peers : score(p) < score(asset)}|
///           result        := rank × MAX_STARTING_LTV / |peers|,
///                            capped at MAX_STARTING_LTV.
contract ProjectedStartingLtvPeerRankedTest is Test {
    LtvDisco internal disco;
    Collateral internal col;
    MockV3Factory internal factory;
    NormalMockERC20 internal mbrn;
    NormalMockERC20 internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    // Quote token used as the right-leg of every direct-pair pool.
    address internal constant QUOTE = address(0xC0DE);

    // Peer tokens (genesis-onboarded so they qualify in peersForOnboarding).
    address internal PEER_LOW;
    address internal PEER_MID;
    address internal PEER_HIGH;

    // Candidate asset (NOT registered — peersForOnboarding excludes it).
    address internal NEW_ASSET;

    // Per-asset pools, indexed by the asset's address.
    mapping(address => MockV3Pool) internal poolOf;

    function setUp() public {
        mbrn = new NormalMockERC20();
        cdt = new NormalMockERC20();
        factory = new MockV3Factory();

        // Use vm.addr() so each token address is non-zero, well-defined,
        // and lexicographically ordered for predictable pool key hashing.
        PEER_LOW = address(new NormalMockERC20());
        PEER_MID = address(new NormalMockERC20());
        PEER_HIGH = address(new NormalMockERC20());
        NEW_ASSET = address(new NormalMockERC20());

        // Disco config (minimal — only the bootstrap surface matters here).
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 1e18
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        // Peer genesis: three onboarded-and-out-of-window assets so
        // peersForOnboarding returns them all when ranking NEW_ASSET.
        Collateral.AssetParams[] memory g = new Collateral.AssetParams[](3);
        g[0].denom = bytes32(uint256(uint160(PEER_LOW)));
        g[1].denom = bytes32(uint256(uint160(PEER_MID)));
        g[2].denom = bytes32(uint256(uint160(PEER_HIGH)));
        for (uint256 i = 0; i < 3; i++) {
            g[i].temp_ltv = 5e17;
            g[i].max_threshold_to_delay = 95e16;
            g[i].oracle_source = address(0xFEED);
            g[i].enabled = true;
        }
        col = new Collateral(OWNER, GOV, g);

        // Phase O Stream 3.A — all cross-organ wiring through `initialize`.
        vm.prank(OWNER);
        col.initialize(address(0), address(disco));

        address[] memory quotes = new address[](1);
        quotes[0] = QUOTE;
        vm.prank(OWNER);
        disco.initialize(
            address(0), address(0), address(0), address(col),
            address(0), address(0), address(0), address(0), quotes,
            address(0), address(factory), address(0)
        );

        // Per-peer liquidity differential — score directly tracks TVL.
        _wirePool(PEER_LOW, 100);
        _wirePool(PEER_MID, 1_000);
        _wirePool(PEER_HIGH, 10_000);
    }

    /// @dev Wires a direct-pair pool at fee=500 (FEE_LOW). Sets TWAP == spot
    ///      at tick 0 so volInverse = 1e18 and score = liquidity.
    function _wirePool(address asset, uint128 liquidity) internal {
        MockV3Pool pool = new MockV3Pool(asset, QUOTE, liquidity);
        pool.setMeanTick(0, 3600); // observe returns [0, 0]
        // H12: routeTvl now ranks by harmonic-mean TWAP liquidity, so set it to
        // match the spot liquidity (score = liquidity, as before).
        pool.setHarmonicLiquidity(liquidity, 3600);
        // sqrtPriceX96 at tick 0 = 2**96 ⇒ slot0 reads the same price as
        // the TWAP. dev = 0 ⇒ volInverse = 1e18 ⇒ score = liquidity.
        pool.setSlot0SqrtPriceX96(uint160(1) << 96);
        factory.setPool(asset, QUOTE, 500, address(pool));
        poolOf[asset] = pool;
    }

    function test_ProjectedStartingLtv_ZeroPeersReturnsHalfCap() public {
        // Phase O Stream 3.A — stand up an entirely fresh trio with empty
        // collateral genesis (the one-shot `initialize` prevents rewiring
        // the setUp's `disco` to a different collateral).
        Collateral emptyCol = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 1e18
        });
        LtvDisco freshDisco = new LtvDisco(OWNER, GOV, IERC20(address(new NormalMockERC20())), IERC20(address(new NormalMockERC20())), cfg);
        vm.prank(OWNER);
        emptyCol.initialize(address(0), address(freshDisco));
        address[] memory quotes = new address[](1);
        quotes[0] = QUOTE;
        vm.prank(OWNER);
        freshDisco.initialize(
            address(0), address(0), address(0), address(emptyCol),
            address(0), address(0), address(0), address(0), quotes,
            address(0), address(factory), address(0)
        );

        bytes32 newAsset = bytes32(uint256(uint160(NEW_ASSET)));
        uint256 ltv = freshDisco.projectedStartingLtv(newAsset);
        assertEq(ltv, MembraneConstants.MAX_STARTING_LTV / 2, "zero peers -> half cap");
    }

    function test_ProjectedStartingLtv_ThreePeers_NewIsMedian() public {
        // NEW_ASSET liquidity = 5_000 — beats PEER_LOW (100) and
        // PEER_MID (1_000) but loses to PEER_HIGH (10_000). rank = 2.
        _wirePool(NEW_ASSET, 5_000);
        bytes32 newAsset = bytes32(uint256(uint160(NEW_ASSET)));

        uint256 ltv = disco.projectedStartingLtv(newAsset);
        // percentile = 2 × 1e18 / 3 ≈ 0.6666e18.
        // result    = percentile × 4e17 / 1e18 ≈ 2.6666e17.
        // Bounds-check using integer math: rank=2, peers=3.
        uint256 expected = (uint256(2) * 1e18 / 3) * MembraneConstants.MAX_STARTING_LTV / 1e18;
        assertEq(ltv, expected, "rank=2 of 3 -> ~26.6%");
    }

    function test_ProjectedStartingLtv_ThreePeers_NewBeatsAll() public {
        // NEW_ASSET liquidity 100_000 — beats every peer (rank = 3).
        _wirePool(NEW_ASSET, 100_000);
        bytes32 newAsset = bytes32(uint256(uint160(NEW_ASSET)));

        uint256 ltv = disco.projectedStartingLtv(newAsset);
        // percentile = 3 × 1e18 / 3 = 1e18.
        // result    = 1e18 × 4e17 / 1e18 = 4e17 (full cap).
        assertEq(ltv, MembraneConstants.MAX_STARTING_LTV, "rank=3 of 3 -> full 40% cap");
    }

    function test_ProjectedStartingLtv_UnscoreableReturnsZero() public {
        // No pool wired for NEW_ASSET ⇒ enumerate returns []; _scoreAsset
        // returns 0. With peers != 0 and myScore = 0, projectedStartingLtv
        // returns 0 (cannot bootstrap with non-zero risk capacity).
        //
        // Critical: do NOT wire NEW_ASSET in the factory. peersForOnboarding
        // returns the 3 genesis peers, so we take the peers != 0 branch.
        bytes32 newAsset = bytes32(uint256(uint160(NEW_ASSET)));

        uint256 ltv = disco.projectedStartingLtv(newAsset);
        assertEq(ltv, 0, "unscoreable -> 0");
    }
}
