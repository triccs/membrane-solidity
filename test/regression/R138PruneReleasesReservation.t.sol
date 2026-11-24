// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DiscoCapVoting} from "../../contracts/DiscoCapVoting.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {R136CapCdp} from "./R136CapVoteCountsEveryStaker.t.sol";

/// @title  R138_PruneReleasesReservation
/// @notice Board defect R138 (confirmed in Q97 by a run on the real LtvDisco.
///         Owner ruling 2026-09-10: a missed unstake window "leaves the
///         assets as bonded", and "LtvDisco expiry restores reservations").
///         `LtvDisco.pruneExpiredUnstakes` is open to anyone. It deleted an
///         expired unstake request and left the vault tokens the request had
///         reserved on the deposit (`depositPendingVt`). The owner could then
///         no longer cancel, because the request was gone. The stake had no
///         vote weight and the deposit could not move to another slot or
///         change owner. The MBRN was not lost: a new request and 14 more
///         days took it out.
///
///         The fix: a prune releases the reservation of each request it
///         removes, rescales the owner's route votes and tells the supply-cap
///         vote, exactly as a cancel by the owner does.
///
///         The REAL LtvDisco, the REAL Collateral and the REAL DiscoCapVoting
///         (wired as the Disco's cap-vote hook). The Cdp's cap seam is the
///         R136 stand-in and no test here calls it. Every assertion is a
///         balance or a state read.
///
///         CLASS DETECTOR (N1): `invariant_T6_reservation_equalsLiveRequests`
///         in `test/invariants/DiscoCapVotingInvariants.t.sol`. The class is
///         a path that removes an unstake request and keeps its reservation
///         (or the reverse). Under random call sequences that include the
///         prune, each deposit's reservation equals the sum of its live
///         requests. `_assertReservationMatches` is the same check here.
///         This suite must stay green.
contract R138PruneReleasesReservationTest is Test {
    LtvDisco internal disco;
    DiscoCapVoting internal voting;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CAROL = address(0xCA201);
    bytes32 internal ASSET;

    function setUp() public {
        vm.warp(1_700_000_000);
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
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        Collateral col = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        voting = new DiscoCapVoting(address(disco), address(new R136CapCdp()));

        vm.startPrank(OWNER);
        col.initialize(address(0), address(disco));
        address[] memory noQuotes;
        disco.initialize(
            address(0), address(0), address(0), address(col), address(0), address(0), address(0), address(0),
            noQuotes, address(0), address(0), address(0)
        );
        disco.setCapVoteHook(address(voting));
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        mbrn.mint(ALICE, 1_000_000e18);
        mbrn.mint(BOB, 1_000_000e18);
        vm.stopPrank();
        vm.prank(GOV);
        disco.setRouteHealthGate(false);

        ASSET = bytes32(uint256(uint160(address(new MembraneToken("Asset", "AST", OWNER)))));
        disco.bootstrapAssetIfNeeded(ASSET);

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
    }

    // ------------------------------------------------------------ helpers

    function _dep(address who, uint256 slot, uint256 amount) internal returns (bytes32 key) {
        vm.prank(who);
        key = disco.submitDeposit(ASSET, slot, amount, address(0), address(0));
    }

    function _request(address who, bytes32 key, uint256 vt) internal returns (bytes32 req) {
        vm.prank(who);
        req = disco.requestUnstake(key, vt);
    }

    function _prune(address who, bytes32 req) internal returns (uint256 pruned) {
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = req;
        vm.prank(who);
        pruned = disco.pruneExpiredUnstakes(keys);
    }

    function _active(bytes32 req) internal view returns (bool active) {
        (,,,,,, active) = disco.unstakeRequests(req);
    }

    function _requestVt(bytes32 req) internal view returns (uint256 vt) {
        (,, vt,,,,) = disco.unstakeRequests(req);
        if (!_active(req)) vt = 0;
    }

    function _route(uint24 tag) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.length = 1;
        r.pools[0] = address(uint160(0x10000 + tag));
        r.fees[0] = 3000;
    }

    /// @dev The class check. EQUALITY, so it is TWO-SIDED (N10).
    ///      Reservation ABOVE the live requests: the stake votes for less
    ///      than it is and the deposit cannot move or change owner. Anyone
    ///      can do that to any staker whose request ran out, and gains the
    ///      vote share the victim lost. Reservation BELOW the live requests:
    ///      stake that asked to leave still votes, on routes and on the
    ///      supply cap.
    function _assertReservationMatches(bytes32 key, bytes32[] memory reqs) internal view {
        uint256 live;
        for (uint256 i = 0; i < reqs.length; ++i) {
            live += _requestVt(reqs[i]);
        }
        assertEq(disco.depositPendingVt(key), live, "the deposit's reservation != the sum of its live requests");
    }

    function _one(bytes32 a) internal pure returns (bytes32[] memory r) {
        r = new bytes32[](1);
        r[0] = a;
    }

    function _two(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory r) {
        r = new bytes32[](2);
        r[0] = a;
        r[1] = b;
    }

    // -----------------------------------------------------------------
    // INSTANCE REGRESSIONS
    // -----------------------------------------------------------------

    /// INSTANCE REGRESSION 1. ALICE asks to unstake her whole deposit and lets
    /// the request run out. BOB prunes it. Red before the fix: the
    /// reservation stayed (1,000e18 != 0).
    function test_R138_pruneOfAnExpiredRequest_releasesTheReservation() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 req = _request(ALICE, key, 1_000e18);
        assertEq(disco.depositPendingVt(key), 1_000e18, "the request reserves the stake");
        assertEq(disco.depositVotingBalanceOf(key), 0, "reserved stake has no vote weight");
        assertEq(disco.voterStakeIn(ASSET, ALICE), 0, "nor does its owner");

        vm.warp(block.timestamp + 16 days + 1); // 14 days + the 2-day window, then 1 second

        uint256 aliceMbrn = mbrn.balanceOf(ALICE);
        uint256 bobMbrn = mbrn.balanceOf(BOB);
        uint256 discoMbrn = mbrn.balanceOf(address(disco));
        assertEq(_prune(BOB, req), 1, "one request pruned");

        assertFalse(_active(req), "the request is gone");
        assertEq(disco.depositPendingVt(key), 0, "the prune left the reservation on the deposit");
        assertEq(disco.pendingUnstakeVt(ALICE, ASSET), 0, "the owner's pending total is released too");
        assertEq(disco.depositVotingBalanceOf(key), 1_000e18, "the stake has its vote weight back");
        assertEq(disco.voterStakeIn(ASSET, ALICE), 1_000e18, "and so has its owner");
        assertEq(disco.depositBalanceOf(key), 1_000e18, "the deposit is whole");
        _assertReservationMatches(key, _one(req));
        // A prune moves no MBRN.
        assertEq(mbrn.balanceOf(ALICE), aliceMbrn, "ALICE's MBRN did not move");
        assertEq(mbrn.balanceOf(BOB), bobMbrn, "the pruner gained nothing");
        assertEq(mbrn.balanceOf(address(disco)), discoMbrn, "the Disco holds the same MBRN");
    }

    /// INSTANCE REGRESSION 2. After the prune the deposit is free again: it
    /// can move to a higher slot and it can change owner.
    /// Red before the fix: `DepositHasPendingUnstake(key)`.
    function test_R138_afterAPrune_theDepositCanMoveAndChangeOwner() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 req = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 16 days + 1);
        _prune(BOB, req);

        vm.prank(ALICE);
        disco.moveDeposit(key, 70, false);
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 70, "the deposit moved to slot 70");
        (uint256 m70,,,) = disco.slotOf(ASSET, 70);
        (uint256 m60,,,) = disco.slotOf(ASSET, 60);
        assertEq(m70, 1_000e18, "slot 70 holds the stake");
        assertEq(m60, 0, "slot 60 holds none");

        vm.prank(ALICE);
        disco.updateDeposit(key, CAROL, address(0), false);
        (address user,,,,,,) = disco.backingDeposits(key);
        assertEq(user, CAROL, "the deposit changed owner");
        assertEq(disco.voterStakeIn(ASSET, CAROL), 1_000e18, "the new owner holds the stake");
        assertEq(disco.voterStakeIn(ASSET, ALICE), 0, "the old owner holds none");
    }

    /// INSTANCE REGRESSION 3. The supply-cap vote. ALICE and BOB vote. ALICE
    /// asks to leave, so only BOB counts. Her request runs out and is
    /// pruned. Her stake counts again in the same transaction, with no sync.
    /// Red before the fix: the average stayed at BOB's proposal.
    function test_R138_prune_tellsTheSupplyCapVote_inTheSameTransaction() public {
        bytes32 a = _dep(ALICE, 60, 100e18);
        _dep(BOB, 60, 300e18);
        vm.warp(block.timestamp + voting.COMMITMENT_PERIOD_S() + 1);
        vm.prank(ALICE);
        voting.castVote(ASSET, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ASSET, 2_000e18);
        assertEq(voting.weightedAverage(ASSET), 1_750e18, "both count: (100 x 1,000 + 300 x 2,000) / 400");

        bytes32 req = _request(ALICE, a, 100e18);
        assertEq(voting.weightedAverage(ASSET), 2_000e18, "ALICE asked to leave: only BOB counts");
        assertEq(voting.countedWeight(ALICE, ASSET), 0);

        vm.warp(block.timestamp + 16 days + 1);
        _prune(BOB, req);

        assertEq(voting.countedWeight(ALICE, ASSET), 100e18, "the pruned request left ALICE's stake uncounted");
        assertEq(voting.weightedAverage(ASSET), 1_750e18, "ALICE's stake counts again, with no sync call");
        (uint256 vt,,,) = voting.countedOf(ASSET, a);
        assertEq(vt, disco.depositVotingBalanceOf(a), "the counted record equals the live voting stake");
    }

    /// INSTANCE REGRESSION 4. Route votes. ALICE votes 600 of her 1,000 on a
    /// route and asks to unstake 400. Her votes scale to 360. A cancel
    /// scales them back to 600. A prune of the expired request must do the
    /// same. Red before the fix: 360 after the prune.
    function test_R138_prune_restoresTheRouteVotes_asACancelDoes() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        vm.prank(ALICE);
        uint256 routeId = disco.proposeRouteAndVote(ASSET, _route(1), 600e18);
        assertEq(disco.totalVotesByRoute(ASSET, routeId), 600e18, "the votes are booked");

        bytes32 req = _request(ALICE, key, 400e18);
        assertEq(disco.totalVotesByRoute(ASSET, routeId), 360e18, "the votes follow the stake down: 600 x 600 / 1,000");
        assertEq(disco.voterStakeIn(ASSET, ALICE), 600e18);

        vm.warp(block.timestamp + 16 days + 1);

        // What a cancel by the owner gives. The prune must give the same.
        uint256 snap = vm.snapshotState();
        vm.prank(ALICE);
        disco.cancelUnstake(req);
        uint256 votesAfterCancel = disco.totalVotesByRoute(ASSET, routeId);
        uint256 stakeAfterCancel = disco.voterStakeIn(ASSET, ALICE);
        vm.revertToState(snap);
        assertEq(votesAfterCancel, 600e18, "a cancel restores the votes");

        _prune(BOB, req);
        assertEq(disco.totalVotesByRoute(ASSET, routeId), votesAfterCancel, "a prune must restore what a cancel restores");
        assertEq(disco.votes(ASSET, routeId, ALICE), votesAfterCancel, "ALICE's own votes too");
        assertEq(disco.voterStakeIn(ASSET, ALICE), stakeAfterCancel, "and the same voting stake");
        _assertReservationMatches(key, _one(req));
    }

    /// INSTANCE REGRESSION 5. Two requests on one deposit. The first runs out
    /// and is pruned while the second is still running. Only the first
    /// reservation is released. Red before the fix: 1,000e18 != 600e18.
    function test_R138_twoRequests_onlyThePrunedOneIsReleased() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 400e18);
        vm.warp(block.timestamp + 10 days);
        bytes32 r2 = _request(ALICE, key, 600e18);
        assertEq(disco.depositPendingVt(key), 1_000e18, "both requests reserve");
        vm.warp(block.timestamp + 6 days + 1); // r1 is 16 days old, r2 is 6

        bytes32[] memory both = _two(r1, r2);
        vm.prank(BOB);
        assertEq(disco.pruneExpiredUnstakes(both), 1, "only the expired one is pruned");

        assertFalse(_active(r1), "r1 is gone");
        assertTrue(_active(r2), "r2 is still there");
        assertEq(disco.depositPendingVt(key), 600e18, "only r2's reservation is left");
        assertEq(disco.depositVotingBalanceOf(key), 400e18, "r1's stake votes again");
        _assertReservationMatches(key, both);

        // r2 still completes in its window and pays what it asked for.
        vm.warp(block.timestamp + 8 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(r2);
        assertEq(mbrn.balanceOf(ALICE) - m0, 600e18, "r2 paid 600 MBRN");
        assertEq(disco.depositPendingVt(key), 0, "no reservation is left");
        _assertReservationMatches(key, both);
    }

    /// The owner's way out after a prune is unchanged and no MBRN is lost: a
    /// new request, 14 days, and the stake is paid. It passes before the fix
    /// too (the Q97 probe showed the MBRN was never lost).
    function test_R138_afterAPrune_theOwnerExitsWithAllItsMbrn() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 req = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 16 days + 1);
        _prune(BOB, req);

        bytes32 req2 = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 14 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        uint256 d0 = mbrn.balanceOf(address(disco));
        disco.completeUnstake(req2);
        assertEq(mbrn.balanceOf(ALICE) - m0, 1_000e18, "ALICE received all her MBRN");
        assertEq(d0 - mbrn.balanceOf(address(disco)), 1_000e18, "it left the Disco");
    }

    // -----------------------------------------------------------------
    // NEGATIVE CONTROLS: what a prune must NOT do. They pass before and
    // after the fix.
    // -----------------------------------------------------------------

    /// A request that has not run out is not pruned and keeps its
    /// reservation, up to and including the last second of its window.
    function test_R138_control_aRequestInsideItsWindow_isNotPruned() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        // Read through the cheatcode: under via-IR a `block.timestamp` kept
        // in a local is read again after each `vm.warp`.
        uint256 t0 = vm.getBlockTimestamp();
        bytes32 req = _request(ALICE, key, 1_000e18);

        vm.warp(t0 + 5 days); // in the cooldown
        assertEq(_prune(BOB, req), 0, "not pruned in the cooldown");
        vm.warp(t0 + 16 days); // the last second of the window
        assertEq(_prune(BOB, req), 0, "not pruned at the last second of the window");
        assertTrue(_active(req), "the request is still there");
        assertEq(disco.depositPendingVt(key), 1_000e18, "and so is its reservation");
        assertEq(disco.depositVotingBalanceOf(key), 0, "stake that is leaving does not vote");

        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - m0, 1_000e18, "it still completes at the last second");
    }

    /// A prune of a request whose deposit is already gone does not revert
    /// (one dead row must not block a batch) and changes no stake.
    function test_R138_control_requestOfARemovedDeposit_isPrunedWithNoEffect() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 other = _dep(ALICE, 60, 500e18);
        bytes32 r1 = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 1 days);
        bytes32 r2 = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 14 days); // r1 is 15 days old: in its window
        disco.completeUnstake(r1); // drains and removes the deposit
        (,,,,,, bool exists) = disco.backingDeposits(key);
        assertFalse(exists, "the deposit was removed");

        vm.warp(block.timestamp + 3 days); // r2 is 17 days old: expired
        uint256 stake = disco.voterStakeIn(ASSET, ALICE);
        uint256 discoMbrn = mbrn.balanceOf(address(disco));
        assertEq(_prune(BOB, r2), 1, "the dead row is pruned");
        assertFalse(_active(r2));
        assertEq(disco.depositPendingVt(key), 0, "a removed deposit has no reservation");
        assertEq(disco.depositPendingVt(other), 0, "ALICE's other deposit is not touched");
        assertEq(disco.voterStakeIn(ASSET, ALICE), stake, "ALICE's voting stake did not change");
        assertEq(stake, 500e18);
        assertEq(mbrn.balanceOf(address(disco)), discoMbrn, "no MBRN moved");
    }

    /// The owner's cancel is unchanged, also after the window.
    function test_R138_control_cancelByTheOwner_isUnchanged() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 req = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 16 days + 1);

        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.cancelUnstake(req);

        vm.prank(ALICE);
        disco.cancelUnstake(req);
        assertEq(disco.depositPendingVt(key), 0);
        assertEq(disco.depositVotingBalanceOf(key), 1_000e18);
        _assertReservationMatches(key, _one(req));
    }

    /// A broken cap-vote hook does not block a prune (owner rule 2026-11-17:
    /// a hook must not brick a transaction). The reservation is released
    /// all the same. Fault injection at the call boundary.
    function test_R138_aRevertingHook_doesNotBlockThePrune() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 req = _request(ALICE, key, 1_000e18);
        vm.warp(block.timestamp + 16 days + 1);
        vm.mockCallRevert(
            address(voting), abi.encodeWithSelector(DiscoCapVoting.onDepositChange.selector), "hook down"
        );
        assertEq(_prune(BOB, req), 1, "the prune lands");
        assertEq(disco.depositPendingVt(key), 0, "the reservation is released");
        assertEq(disco.depositVotingBalanceOf(key), 1_000e18);
    }
}
