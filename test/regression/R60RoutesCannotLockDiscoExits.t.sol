// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";

/// @title  R60_RoutesCannotLockDiscoExits
/// @notice INSTANCE REGRESSION for board defect R60 (Q80, run 2026-11-13).
///
///         `LtvDisco.proposeRoute` needs no stake and had no limit. Every
///         stake change of a voter looped over EVERY route ever proposed
///         (`_syncVotesToStake`, `_voterTotalWeight`, `_clearVoterVotes`,
///         `_recomputeActiveSet`). 6,865 proposals put `requestUnstake` over
///         the per-transaction gas cap, so the asset's Disco stake could not
///         leave. The attacker's cost was about 1.0 billion gas.
///
///         Owner, 2026-11-15: "make it O(1) or cap it". The fix: at most
///         `MAX_LIVE_ROUTES` routes of an asset are LIVE, and every loop runs
///         over the live routes only. A full set admits a new route only with
///         more votes than its weakest route has (`proposeRouteAndVote`).
///
///         REAL LtvDisco and Collateral, real MBRN stake. The route-health
///         gate is off, as in `test/Stream1/RouteVoting.t.sol` (the routes are
///         synthetic). The loop this measures does not depend on the gate.
contract R60RoutesCannotLockDiscoExitsTest is Test {
    /// @dev The per-transaction gas cap (EIP-7825).
    uint256 internal constant TX_GAS_CAP = 16_777_216;

    LtvDisco internal disco;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant ATTACKER = address(0xBAD);
    bytes32 internal ASSET;

    function setUp() public {
        vm.warp(1_000_000);
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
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
        Collateral col = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        vm.startPrank(OWNER);
        col.initialize(address(0), address(disco));
        address[] memory emptyQuotes;
        disco.initialize(
            address(0), address(0), address(0), address(col), address(0), address(0),
            address(0), address(0), emptyQuotes, address(0), address(0), address(0)
        );
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        mbrn.mint(ALICE, 1_000_000e18);
        mbrn.mint(BOB, 1_000_000e18);
        mbrn.mint(ATTACKER, 1_000_000e18);
        vm.stopPrank();
        vm.prank(GOV);
        disco.setRouteHealthGate(false);

        ASSET = bytes32(uint256(uint160(address(new MembraneToken("Asset", "AST", OWNER)))));
        disco.bootstrapAssetIfNeeded(ASSET);

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(ATTACKER);
        mbrn.approve(address(disco), type(uint256).max);
    }

    function _route(uint24 tag) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.length = 1;
        r.pools[0] = address(uint160(0x10000 + tag));
        r.fees[0] = 3000;
    }

    function _stake(address who, uint256 amount) internal returns (bytes32 key) {
        vm.prank(who);
        key = disco.submitDeposit(ASSET, 50, amount, address(0), address(0));
    }

    // -----------------------------------------------------------------
    // The instance. Old ABI only, so the same test runs on the old code.
    // -----------------------------------------------------------------

    /// @dev N10 direction: the attacker wants the exit to cost MORE gas than
    ///      one transaction may use. The control is the same exit with no
    ///      proposals (199,236 gas in the Q80 run). The exit must stay near
    ///      it whatever was proposed, and the stake must actually come back.
    function test_R60_FreeProposals_CannotRaiseTheCostOfAnExit_AndTheStakeLeaves() public {
        bytes32 key = _stake(ALICE, 1_000e18);

        // The attacker proposes as often as the contract lets it.
        uint256 accepted;
        vm.startPrank(ATTACKER);
        for (uint24 i = 0; i < 7_100; ++i) {
            try disco.proposeRoute(ASSET, _route(i)) {
                ++accepted;
            } catch {
                break;
            }
        }
        vm.stopPrank();
        emit log_named_uint("proposals the attacker got in", accepted);

        // ALICE asks to leave.
        vm.prank(ALICE);
        uint256 g = gasleft();
        bytes32 req = disco.requestUnstake(key, 1_000e18);
        uint256 used = g - gasleft();
        emit log_named_uint("requestUnstake gas", used);
        assertLt(used, 1_000_000, "the exit request costs what it costs with no proposals");
        assertLt(used, TX_GAS_CAP, "and fits in one transaction");

        // And the stake does leave.
        vm.warp(1_000_000 + 14 days);
        uint256 before = mbrn.balanceOf(ALICE);
        vm.prank(ALICE);
        g = gasleft();
        disco.completeUnstake(req);
        used = g - gasleft();
        emit log_named_uint("completeUnstake gas", used);
        assertLt(used, 1_000_000, "the exit itself is bounded too");
        assertEq(mbrn.balanceOf(ALICE) - before, 1_000e18, "ALICE received her stake");
    }

    // -----------------------------------------------------------------
    // The bound and how a route enters a full set.
    // -----------------------------------------------------------------

    /// @dev Fill the live set with unvoted routes from an account with no stake.
    function _fill() internal returns (uint256 max) {
        max = disco.MAX_LIVE_ROUTES();
        vm.startPrank(ATTACKER);
        for (uint24 i = uint24(disco.liveRouteCountFor(ASSET)); i < max; ++i) {
            disco.proposeRoute(ASSET, _route(i));
        }
        vm.stopPrank();
        assertEq(disco.liveRouteCountFor(ASSET), max, "the live set is full");
    }

    function test_R60_FullSet_RefusesAFreeProposal() public {
        _fill();
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.RouteSetFull.selector, ASSET));
        disco.proposeRoute(ASSET, _route(999));
    }

    /// @notice A staker always gets a route into a full set of unvoted
    ///         routes, and a route that has votes holds its place against a
    ///         route that brings fewer.
    function test_R60_FullSet_ARouteEntersOnlyWithMoreVotesThanTheWeakest() public {
        _stake(ALICE, 1_000e18);
        _stake(BOB, 100e18);
        uint256 max = _fill();
        uint256 idsBefore = disco.routeCountFor(ASSET);

        // ALICE brings 600 votes: the newest unvoted route makes room.
        vm.prank(ALICE);
        uint256 a = disco.proposeRouteAndVote(ASSET, _route(1000), 600e18);
        assertEq(a, idsBefore, "a new id, never a reused one");
        assertEq(disco.liveRouteCountFor(ASSET), max, "still at the bound");
        assertTrue(disco.isRouteLive(ASSET, a));
        assertFalse(disco.isRouteLive(ASSET, idsBefore - 1), "the newest unvoted route was evicted");
        assertEq(disco.totalVotesByRoute(ASSET, a), 600e18, "the votes are booked");
        assertEq(disco.activeRouteIndexAt(ASSET, 0), a, "and it leads the active set");

        // Every other place is filled with a voted route (ALICE: 400 left, 26 each).
        for (uint24 i = 1; i < max; ++i) {
            vm.prank(ALICE);
            disco.proposeRouteAndVote(ASSET, _route(2000 + i), 26e18);
        }
        // Now the weakest live route has 26 votes.

        // BOB cannot enter with 26 or fewer.
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.RouteVotesNotAboveWeakest.selector, 26e18, 26e18));
        disco.proposeRouteAndVote(ASSET, _route(3000), 26e18);

        // BOB enters with more, and the route he displaced is dead.
        uint256 newest = disco.routeCountFor(ASSET) - 1;
        vm.prank(BOB);
        uint256 b = disco.proposeRouteAndVote(ASSET, _route(3001), 27e18);
        assertTrue(disco.isRouteLive(ASSET, b));
        assertFalse(disco.isRouteLive(ASSET, newest), "the weakest (newest among equals) lost its place");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.RouteNotLive.selector, ASSET, newest));
        disco.voteRoute(ASSET, newest, 1e18);

        // ALICE's 26 votes on the evicted route are free again: she can vote
        // them elsewhere. (Her total over live routes is 600 + 14 x 26 = 964.)
        vm.prank(ALICE);
        disco.voteRoute(ASSET, a, 36e18);
        assertEq(disco.totalVotesByRoute(ASSET, a), 636e18, "freed weight was usable");
        vm.prank(ALICE);
        vm.expectRevert();
        disco.voteRoute(ASSET, a, 1); // 1,000 of 1,000 used
    }

    /// @notice The active set is the top 5 by votes, then by lowest id, over
    ///         the live routes — also when ids pass 255 (defect R43: a `uint8`
    ///         index named a different route).
    function test_R60_ActiveSet_IsTheTopFive_WithRouteIdsAbove255() public {
        _stake(ALICE, 1_000e18);
        uint256 max = _fill();

        // Push ids far past 255: each call evicts the newest unvoted route.
        uint256 last;
        for (uint24 i = 0; i < 300; ++i) {
            vm.prank(ALICE);
            last = disco.proposeRouteAndVote(ASSET, _route(5000 + i), 1);
            vm.prank(ALICE);
            disco.unvoteRoute(ASSET, last, 1);
        }
        assertGt(last, 255, "route ids are above 255");
        assertEq(disco.liveRouteCountFor(ASSET), max, "the bound held through 300 evictions");

        // Votes: `last` 500, id 1 gets 300, id 0 gets 100.
        vm.startPrank(ALICE);
        disco.voteRoute(ASSET, last, 500e18);
        disco.voteRoute(ASSET, 1, 300e18);
        disco.voteRoute(ASSET, 0, 100e18);
        vm.stopPrank();

        assertEq(disco.activeRouteCountFor(ASSET), 5);
        assertEq(disco.activeRouteIndexAt(ASSET, 0), last, "most votes first, id above 255 intact");
        assertEq(disco.activeRouteIndexAt(ASSET, 1), 1);
        assertEq(disco.activeRouteIndexAt(ASSET, 2), 0);
        // The two remaining places go to the unvoted live routes with the lowest ids.
        assertEq(disco.activeRouteIndexAt(ASSET, 3), 2);
        assertEq(disco.activeRouteIndexAt(ASSET, 4), 3);
    }

    /// @notice Worst case of the stake-change paths: the live set is full and
    ///         the voter has votes on every live route.
    function test_R60_StakeChange_WorstCaseGas_IsBounded() public {
        bytes32 key = _stake(ALICE, 1_600e18);
        uint256 max = disco.MAX_LIVE_ROUTES();
        for (uint24 i = 0; i < max; ++i) {
            vm.prank(ALICE);
            disco.proposeRouteAndVote(ASSET, _route(7000 + i), 100e18);
        }
        assertEq(disco.liveRouteCountFor(ASSET), max);

        vm.prank(ALICE);
        uint256 g = gasleft();
        bytes32 req = disco.requestUnstake(key, 800e18);
        uint256 used = g - gasleft();
        emit log_named_uint("requestUnstake gas, votes on 16 live routes", used);
        assertLt(used, TX_GAS_CAP / 8, "an eighth of the per-transaction cap");
        // Half the stake is on its way out, so every vote halved.
        assertEq(disco.totalVotesByRoute(ASSET, disco.liveRouteAt(ASSET, 0)), 50e18, "votes follow the stake");

        vm.warp(1_000_000 + 14 days);
        uint256 before = mbrn.balanceOf(ALICE);
        vm.prank(ALICE);
        g = gasleft();
        disco.completeUnstake(req);
        used = g - gasleft();
        emit log_named_uint("completeUnstake gas, votes on 16 live routes", used);
        assertLt(used, TX_GAS_CAP / 8, "an eighth of the per-transaction cap");
        assertEq(mbrn.balanceOf(ALICE) - before, 800e18, "the stake left");
    }
}
