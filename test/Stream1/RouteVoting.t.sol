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
        // These tests exercise route-voting MECHANICS with synthetic (zero-pool)
        // routes; the §4/§5 health gate is on by default but is covered by
        // RouteHealth/QuoteGovernance — opt out here.
        vm.prank(GOV);
        disco.setRouteHealthGate(false);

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
        vm.prank(GOV);
        d.setRouteHealthGate(false); // mechanics-only trio (see setUp note)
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

    // Board R43 regression: the winning proposal retains its full registry identity.
    function test_R43_WinningRoute256PreservesIdentity() public {
        for (uint256 i = 0; i < 257; i++) {
            V3PoolSelector.Route memory route = _hop(1);
            route.pools[0] = address(uint160(i + 1));
            assertEq(disco.proposeRoute(ASSET, route), i);
        }
        assertEq(disco.routeCountFor(ASSET), 257);

        // Boundary control: the same ranking path preserves index 255.
        _fundStakeVote(ALICE, 1000e18, 255, 1000e18);
        disco.recomputeActiveRoutes(ASSET);
        assertEq(disco.activeRouteIndexAt(ASSET, 0), 255, "index 255 is selected without truncation");
        vm.startPrank(ALICE);
        disco.unvoteRoute(ASSET, 255, 1000e18);
        disco.voteRoute(ASSET, 256, 1000e18);
        vm.stopPrank();
        for (uint256 i = 0; i < 256; i++) {
            assertEq(disco.totalVotesByRoute(ASSET, i), 0, "only route 256 has votes");
        }
        assertEq(disco.totalVotesByRoute(ASSET, 256), 1000e18);

        disco.recomputeActiveRoutes(ASSET);
        assertEq(disco.activeRouteCountFor(ASSET), 5);
        uint256 selected = disco.activeRouteIndexAt(ASSET, 0);
        assertEq(selected, 256, "R43: winning index must not wrap to zero");
        V3PoolSelector.Route memory active = disco.routeAt(ASSET, selected);
        V3PoolSelector.Route memory voted = disco.routeAt(ASSET, 256);
        assertEq(active.pools[0], address(257), "active identity is route 256");
        assertEq(voted.pools[0], address(257), "voted identity is route 256");
        assertEq(keccak256(abi.encode(active)), keccak256(abi.encode(voted)));
        assertTrue(active.pools[0] != disco.routeAt(ASSET, 0).pools[0]);
        assertEq(disco.totalVotesByRoute(ASSET, selected), 1000e18, "selected route owns the winning votes");
    }

    // Class detector: public proposal/vote paths must preserve identities on
    // both sides of the byte boundary, including every top-5 slot and retry.
    function test_R43_RouteIdentityAcrossByteBoundary() public {
        for (uint256 i = 0; i < 258; i++) {
            V3PoolSelector.Route memory route = _hop(1);
            route.pools[0] = address(uint160(i + 1));
            assertEq(disco.proposeRoute(ASSET, route), i);
        }
        uint256[6] memory candidates = [uint256(0), 1, 254, 255, 256, 257];
        _fundStakeVote(ALICE, 1000e18, 0, 0);
        for (uint256 sample = 0; sample < candidates.length; sample++) {
            uint256 winner = candidates[sample];
            vm.prank(ALICE);
            disco.voteRoute(ASSET, winner, 1000e18);
            assertEq(disco.activeRouteCountFor(ASSET), 5);
            assertEq(disco.activeRouteIndexAt(ASSET, 0), winner, "winning identity changed");

            V3PoolSelector.Route[] memory expected = new V3PoolSelector.Route[](5);
            for (uint8 slot = 0; slot < 5; slot++) {
                // Zero-vote ties retain ascending registry order after the winner.
                uint256 idx = slot == 0 ? winner : uint256(slot - 1);
                if (slot > 0 && idx >= winner) idx++;
                assertEq(disco.activeRouteIndexAt(ASSET, slot), idx, "top-5 identity changed");
                expected[slot] = _hop(1);
                expected[slot].pools[0] = address(uint160(idx + 1));
                assertEq(
                    keccak256(abi.encode(disco.routeAt(ASSET, idx))),
                    keccak256(abi.encode(expected[slot])),
                    "selected route contents changed"
                );
            }
            bytes memory pushed = abi.encodeCall(
                Oracle.setRouteOracle, (ASSET, expected, disco.ROUTE_TWAP_SECS())
            );
            vm.expectCall(address(oracle), pushed);
            disco.recomputeActiveRoutes(ASSET);
            vm.expectCall(address(oracle), pushed);
            disco.pokeOracleSync(ASSET);
            assertFalse(disco.oracleSyncDiverged(ASSET));
            vm.prank(ALICE);
            disco.unvoteRoute(ASSET, winner, 1000e18);
        }

        // A mixed ranked set places byte-boundary identities in later slots,
        // so preserving only the winner cannot satisfy this class detector.
        vm.startPrank(ALICE);
        for (uint256 slot = 0; slot < 5; slot++) {
            disco.voteRoute(ASSET, 253 + slot, (5 - slot) * 10e18);
        }
        vm.stopPrank();
        assertEq(disco.activeRouteCountFor(ASSET), 5);
        V3PoolSelector.Route[] memory ranked = new V3PoolSelector.Route[](5);
        for (uint8 slot = 0; slot < 5; slot++) {
            uint256 idx = 253 + uint256(slot);
            assertEq(disco.activeRouteIndexAt(ASSET, slot), idx, "later-slot identity changed");
            ranked[slot] = _hop(1);
            ranked[slot].pools[0] = address(uint160(idx + 1));
        }
        bytes memory rankedPush = abi.encodeCall(
            Oracle.setRouteOracle, (ASSET, ranked, disco.ROUTE_TWAP_SECS())
        );
        vm.expectCall(address(oracle), rankedPush);
        disco.recomputeActiveRoutes(ASSET);
        vm.expectCall(address(oracle), rankedPush);
        disco.pokeOracleSync(ASSET);
        assertFalse(disco.oracleSyncDiverged(ASSET));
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

    // -----------------------------------------------------------------
    // M6 — event-driven vote-power tracking (unstake ↓ / restake ↑ / deposit ↑)
    // -----------------------------------------------------------------

    function _fundStakeVote(address voter, uint256 amount, uint256 routeIdx, uint256 weight)
        internal
        returns (bytes32 depositKey)
    {
        // NormalMockERC20.transferFrom always succeeds; VT accounting is
        // internal to LtvDisco, so no real funding/approve is needed here.
        vm.startPrank(voter);
        depositKey = disco.submitDeposit(ASSET, 0, amount, address(0), address(0));
        if (weight > 0) disco.voteRoute(ASSET, routeIdx, weight);
        vm.stopPrank();
    }

    function test_M6_unstakeStart_dropsVotePower() public {
        disco.proposeRoute(ASSET, _hop(1));
        bytes32 dk = _fundStakeVote(ALICE, 1000e18, 0, 1000e18);
        assertEq(disco.totalVotesByRoute(ASSET, 0), 1000e18, "full vote pre-unstake");

        // Unstake 40% ⇒ vote power scales to 60% and the reservation is recorded.
        vm.prank(ALICE);
        disco.requestUnstake(dk, 400e18);
        assertEq(disco.pendingUnstakeVt(ALICE, ASSET), 400e18, "reservation recorded at unstake start");
        assertEq(disco.votes(ASSET, 0, ALICE), 600e18, "vote scaled down at unstake start");
        assertEq(disco.totalVotesByRoute(ASSET, 0), 600e18, "route total tracks the drop");
        assertLe(disco.votes(ASSET, 0, ALICE), disco.voterStakeIn(ASSET, ALICE), "M6 invariant: weight <= stake");
    }

    function test_M6_restake_restoresVotePower() public {
        disco.proposeRoute(ASSET, _hop(1));
        bytes32 dk = _fundStakeVote(ALICE, 1000e18, 0, 1000e18);
        vm.prank(ALICE);
        bytes32 rk = disco.requestUnstake(dk, 400e18);
        assertEq(disco.votes(ASSET, 0, ALICE), 600e18);

        // Restake (== cancelUnstake) returns the reserved stake and its vote power.
        vm.prank(ALICE);
        disco.restake(rk);
        assertEq(disco.pendingUnstakeVt(ALICE, ASSET), 0, "reservation cleared on restake");
        assertEq(disco.votes(ASSET, 0, ALICE), 1000e18, "vote power restored on restake");
        assertEq(disco.totalVotesByRoute(ASSET, 0), 1000e18, "route total restored");
    }

    function test_M6_deposit_scalesVotePowerUp() public {
        disco.proposeRoute(ASSET, _hop(1));
        _fundStakeVote(ALICE, 1000e18, 0, 1000e18);
        assertEq(disco.votes(ASSET, 0, ALICE), 1000e18);

        // A second deposit (no new explicit vote) scales the existing vote up.
        _fundStakeVote(ALICE, 1000e18, 0, 0);
        assertEq(disco.votes(ASSET, 0, ALICE), 2000e18, "vote power scaled up on deposit");
        assertLe(disco.votes(ASSET, 0, ALICE), disco.voterStakeIn(ASSET, ALICE), "M6 invariant: weight <= stake");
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
