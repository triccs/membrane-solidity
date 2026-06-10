// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {NormalMockERC20} from "./FeeOnTransferRejection.t.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): route-voting regression
///         tests. Mirrors qnt actions `ProposeRoute`, `Vote`, `Unvote`,
///         `RecomputeActive`, plus invariants `inv_route_max_2_hops`,
///         `inv_active_size_bounded`, `inv_vote_weight_bounded_by_stake`.
contract RouteVotingTest is Test {
    LtvDisco internal disco;
    Collateral internal col;
    Oracle internal oracle;
    IERC20 internal mbrn;
    IERC20 internal cdt;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant CAROL = address(0x3333);
    bytes32 internal ASSET;

    function setUp() public {
        mbrn = IERC20(address(new NormalMockERC20()));
        cdt = IERC20(address(new NormalMockERC20()));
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
        disco = new LtvDisco(OWNER, GOV, mbrn, cdt, cfg);
        col = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        // Phase O Stream 3.A — fold the cross-organ wiring into `initialize`.
        vm.prank(OWNER);
        col.initialize(address(0), address(disco));
        vm.prank(OWNER);
        oracle.initialize(address(disco));
        address[] memory emptyQuotes;
        vm.prank(OWNER);
        disco.initialize(
            address(0), address(0), address(0),
            address(col),       // collateralStream1
            address(0), address(0),
            address(oracle),    // oracleStream1
            address(0), emptyQuotes, address(0), address(0), address(0)
        );

        // Bootstrap an asset (no v3Factory wired ⇒ no routes added).
        NormalMockERC20 t = new NormalMockERC20();
        ASSET = bytes32(uint256(uint160(address(t))));
        disco.bootstrapAssetIfNeeded(ASSET);
    }

    function _freshTrioWithOracle(address oracleAddr) internal returns (LtvDisco d, Collateral c, Oracle o) {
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
        d = new LtvDisco(OWNER, GOV, mbrn, cdt, cfg);
        c = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        o = oracle; // unused but returned for signature compat
        vm.prank(OWNER);
        c.initialize(address(0), address(d));
        address[] memory emptyQuotes;
        vm.prank(OWNER);
        d.initialize(
            address(0), address(0), address(0),
            address(c),       // collateralStream1
            address(0), address(0),
            oracleAddr,       // oracleStream1
            address(0), emptyQuotes, address(0), address(0), address(0)
        );
    }

    function _hop(uint8 length) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](length);
        r.fees = new uint24[](length);
        r.zeroForOne = new bool[](length);
        r.length = length;
    }

    function test_ProposeRoute_AddsToRegistry() public {
        uint256 before_ = disco.routeCountFor(ASSET);
        uint256 idx = disco.proposeRoute(ASSET, _hop(1));
        assertEq(disco.routeCountFor(ASSET), before_ + 1);
        assertEq(idx, before_);
    }

    function test_ProposeRoute_RejectsHopCountThree() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.RouteHopCountOutOfRange.selector, uint8(3)));
        disco.proposeRoute(ASSET, _hop(3));
    }

    function test_VoteRoute_RejectsWithoutStake() public {
        uint256 idx = disco.proposeRoute(ASSET, _hop(1));
        // ALICE has zero Disco stake — VoteWeightExceedsStake.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.VoteWeightExceedsStake.selector, 1, 0));
        disco.voteRoute(ASSET, idx, 1);
    }

    function test_UnvoteRoute_RejectsAboveCurrent() public {
        uint256 idx = disco.proposeRoute(ASSET, _hop(1));
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.VoteUnderflow.selector, 5, 0));
        disco.unvoteRoute(ASSET, idx, 5);
    }

    function test_VoteRoute_OutOfRangeIdxReverts() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.RouteIndexOutOfRange.selector, 99));
        disco.voteRoute(ASSET, 99, 1);
    }

    function test_RecomputeActive_NonBootstrappedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetNotBootstrapped.selector, bytes32("nope")));
        disco.recomputeActiveRoutes(bytes32("nope"));
    }

    function test_ActiveSet_BoundedAt5() public {
        for (uint256 i = 0; i < 7; i++) {
            disco.proposeRoute(ASSET, _hop(1));
        }
        disco.recomputeActiveRoutes(ASSET);
        // Even with 7 routes (all zero votes), the active count saturates
        // at 5 — qnt `inv_active_size_bounded`.
        assertLe(disco.activeRouteCountFor(ASSET), 5);
    }

    // REGRESSION (Phase O.1.C): if the Oracle reverts on
    // `setRouteOracle`, voting still succeeds, but we now MUST emit
    // `OracleRouteSyncFailed` and set `oracleSyncDiverged[asset] = true`.
    function test_OracleSync_FailureEmitsEventAndSetsDivergenceFlag() public {
        // Phase O Stream 3.A — stand up a fresh disco wired to a reverting
        // oracle (the legacy `setOracleContractStream1` setter is gone).
        RevertingOracle bad = new RevertingOracle();
        (LtvDisco disco2, Collateral col2,) = _freshTrioWithOracle(address(bad));
        bytes32 a = ASSET; // mirrors original test asset (genesis assetset is empty for col2 so we bootstrap)
        // Bootstrap via the fresh disco.
        disco2.bootstrapAssetIfNeeded(a);
        disco2.proposeRoute(a, _hop(1));
        vm.expectEmit(true, false, false, true, address(disco2));
        emit LtvDisco.OracleRouteSyncFailed(a, 1);
        disco2.recomputeActiveRoutes(a);
        assertTrue(disco2.oracleSyncDiverged(a), "diverged flag must be set");
        col2; // silence unused
    }

    // REGRESSION (Phase O.1.C): permissionless retry via
    // `pokeOracleSync` re-pushes the active set and emits the
    // `OracleRouteSyncRecovered` event once the Oracle no longer reverts.
    function test_PokeOracleSync_RecoversAfterTransientFailure() public {
        // Phase O Stream 3.A — stand up a fresh disco wired to a toggleable
        // oracle.
        ToggleableOracle togg = new ToggleableOracle();
        (LtvDisco discoLocal, Collateral colLocal,) = _freshTrioWithOracle(address(togg));
        LtvDisco disco_old = disco;
        disco = discoLocal;
        colLocal; // silence
        disco.bootstrapAssetIfNeeded(ASSET);
        disco_old;

        disco.proposeRoute(ASSET, _hop(1));
        // Phase 1 — oracle is reverting → divergence set.
        togg.setReverting(true);
        disco.recomputeActiveRoutes(ASSET);
        assertTrue(disco.oracleSyncDiverged(ASSET));

        // Phase 2 — oracle now accepts pushes. Pokes recover the state.
        togg.setReverting(false);
        vm.expectEmit(true, false, false, true, address(disco));
        emit LtvDisco.OracleRouteSyncRecovered(ASSET, 1);
        disco.pokeOracleSync(ASSET);
        assertFalse(disco.oracleSyncDiverged(ASSET), "diverged flag must clear");
    }
}

// Minimal reverting Oracle for the silent-divergence regression.
contract RevertingOracle {
    error AlwaysReverts();
    function setRouteOracle(bytes32, V3PoolSelector.Route[] memory, uint32) external pure {
        revert AlwaysReverts();
    }
    function setLtvDiscoContract(address) external pure {}
}

// Oracle whose accept/revert behavior is toggleable.
contract ToggleableOracle {
    bool public reverting;
    function setReverting(bool v) external { reverting = v; }
    function setRouteOracle(bytes32, V3PoolSelector.Route[] memory, uint32) external view {
        if (reverting) revert("toggled");
    }
    function setLtvDiscoContract(address) external pure {}
}
