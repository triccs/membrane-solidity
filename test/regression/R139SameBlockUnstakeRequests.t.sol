// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DiscoCapVoting} from "../../contracts/DiscoCapVoting.sol";
import {R136CapCdp} from "./R136CapVoteCountsEveryStaker.t.sol";

/// @title  R139_SameBlockUnstakeRequests
/// @notice Board defect R139 (found in Q101 by a run on the real LtvDisco,
///         probe `design/q101/Q101SameBlockRequestProbe.t.sol` on the board).
///         `LtvDisco.requestUnstake` built the request key from the deposit
///         key, the caller and the block time. Two requests on one deposit in
///         one block got the same key. The second row overwrote the first.
///         Both reservations stayed on the deposit. Only one row existed, so
///         only one reservation could ever be released. The other stayed for
///         as long as the deposit lived: that stake had no vote weight, and
///         the deposit could not move to another slot or change owner. Only
///         the deposit's owner could cause it. No MBRN was lost.
///
///         The fix: a counter is part of the key, so every request has its
///         own key and its own row. A second request in the same block is
///         accepted, as before. No new revert exists.
///
///         The REAL LtvDisco, the REAL Collateral and the REAL DiscoCapVoting
///         (wired as the Disco's cap-vote hook). The Cdp's cap seam is the
///         R136 stand-in and no test here calls it. Every assertion is a
///         balance or a state read.
///
///         CLASS DETECTOR (N1): `invariant_T6_reservation_equalsLiveRequests`
///         in `test/invariants/DiscoCapVotingInvariants.t.sol`. The class is
///         a reservation that no live request stands for (or the reverse).
///         Its handler skipped a second request in one block until this
///         fix. The skip is removed, and the handler now forces that shape.
///         `_assertReservationMatches` is the same check here.
///         This suite must stay green.
contract R139SameBlockUnstakeRequestsTest is Test {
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

    function _active(bytes32 req) internal view returns (bool active) {
        (,,,,,, active) = disco.unstakeRequests(req);
    }

    function _requestVt(bytes32 req) internal view returns (uint256 vt) {
        (,, vt,,,,) = disco.unstakeRequests(req);
        if (!_active(req)) vt = 0;
    }

    /// @dev The class check. EQUALITY, so it is TWO-SIDED (N10).
    ///      Reservation ABOVE the live requests: the stake votes for less
    ///      than it is and the deposit cannot move or change owner. Nobody
    ///      gains MBRN. The other voters of the asset gain the vote share
    ///      the owner lost. Reservation BELOW the live requests: stake that
    ///      asked to leave still votes, on routes and on the supply cap. The
    ///      owner gains a vote with stake that is on its way out.
    function _assertReservationMatches(bytes32 key, bytes32[] memory reqs) internal view {
        uint256 live;
        for (uint256 i = 0; i < reqs.length; ++i) {
            for (uint256 j = 0; j < i; ++j) {
                assertTrue(reqs[i] != reqs[j], "two requests share one key");
            }
            live += _requestVt(reqs[i]);
        }
        assertEq(disco.depositPendingVt(key), live, "the deposit's reservation != the sum of its live requests");
    }

    function _two(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory r) {
        r = new bytes32[](2);
        r[0] = a;
        r[1] = b;
    }

    // -----------------------------------------------------------------
    // INSTANCE REGRESSIONS (red before the fix)
    // -----------------------------------------------------------------

    /// INSTANCE REGRESSION 1. Two requests on one deposit in one block get
    /// two keys and two rows. Red before the fix: the two keys were equal.
    function test_R139_twoRequestsInOneBlock_getTwoKeysAndTwoRows() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        uint256 t0 = vm.getBlockTimestamp();
        bytes32 r1 = _request(ALICE, key, 300e18);
        bytes32 r2 = _request(ALICE, key, 200e18);
        assertEq(vm.getBlockTimestamp(), t0, "both requests are in one block");

        assertTrue(r1 != r2, "the two requests share one key");
        assertEq(_requestVt(r1), 300e18, "the first row holds the first request");
        assertEq(_requestVt(r2), 200e18, "the second row holds the second request");
        assertEq(disco.depositPendingVt(key), 500e18, "both reservations are on the deposit");
        assertEq(disco.pendingUnstakeVt(ALICE, ASSET), 500e18, "and in the owner's pending total");
        assertEq(disco.depositVotingBalanceOf(key), 500e18, "500 of the 1,000 still vote");
        _assertReservationMatches(key, _two(r1, r2));
    }

    /// INSTANCE REGRESSION 2. The owner cancels both. The whole reservation
    /// comes back, and the deposit can move and change owner again.
    /// Red before the fix: `UnstakeRequestMissing(r1)` at the second cancel,
    /// with 300 vault tokens reserved by no request.
    function test_R139_cancelOfBoth_releasesTheWholeReservation_andFreesTheDeposit() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 300e18);
        bytes32 r2 = _request(ALICE, key, 200e18);

        vm.prank(ALICE);
        disco.cancelUnstake(r2);
        assertEq(disco.depositPendingVt(key), 300e18, "the first request still reserves its 300");
        _assertReservationMatches(key, _two(r1, r2));
        vm.prank(ALICE);
        disco.cancelUnstake(r1);

        assertEq(disco.depositPendingVt(key), 0, "no reservation is left");
        assertEq(disco.pendingUnstakeVt(ALICE, ASSET), 0, "the owner's pending total is 0");
        assertEq(disco.depositVotingBalanceOf(key), 1_000e18, "the whole stake votes again");
        assertEq(disco.voterStakeIn(ASSET, ALICE), 1_000e18, "and so does its owner");
        _assertReservationMatches(key, _two(r1, r2));

        vm.prank(ALICE);
        disco.moveDeposit(key, 70, false);
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 70, "the deposit moved to slot 70");
        vm.prank(ALICE);
        disco.updateDeposit(key, CAROL, address(0), false);
        (address user,,,,,,) = disco.backingDeposits(key);
        assertEq(user, CAROL, "the deposit changed owner");
    }

    /// INSTANCE REGRESSION 3. Both requests complete in their window, and each
    /// pays the MBRN it asked for. Red before the fix: only the second row
    /// existed, so 200 MBRN was paid and the first completion reverted.
    function test_R139_bothRequestsComplete_andEachPaysItsMbrn() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 300e18);
        bytes32 r2 = _request(ALICE, key, 200e18);
        vm.warp(vm.getBlockTimestamp() + 14 days);

        uint256 a0 = mbrn.balanceOf(ALICE);
        uint256 d0 = mbrn.balanceOf(address(disco));
        disco.completeUnstake(r1);
        assertEq(mbrn.balanceOf(ALICE) - a0, 300e18, "the first request paid 300 MBRN");
        assertEq(disco.depositPendingVt(key), 200e18, "the second request still reserves its 200");
        disco.completeUnstake(r2);
        assertEq(mbrn.balanceOf(ALICE) - a0, 500e18, "the two requests paid 500 MBRN");
        assertEq(d0 - mbrn.balanceOf(address(disco)), 500e18, "500 MBRN left the Disco");

        assertEq(disco.completedUnstakePayout(r1), 300e18, "the payout record of the first request");
        assertEq(disco.completedUnstakePayout(r2), 200e18, "the payout record of the second request");
        assertEq(disco.depositPendingVt(key), 0, "no reservation is left");
        assertEq(disco.depositBalanceOf(key), 500e18, "the deposit keeps the other 500");
        assertEq(disco.depositVotingBalanceOf(key), 500e18, "and all of it votes");
        _assertReservationMatches(key, _two(r1, r2));
    }

    /// INSTANCE REGRESSION 4. Both requests run out and anyone prunes them.
    /// Both reservations come back. Red before the fix: one row was pruned
    /// and 300 vault tokens stayed reserved.
    function test_R139_pruneOfBoth_releasesBoth() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 300e18);
        bytes32 r2 = _request(ALICE, key, 200e18);
        vm.warp(vm.getBlockTimestamp() + 16 days + 1);

        uint256 aliceMbrn = mbrn.balanceOf(ALICE);
        uint256 discoMbrn = mbrn.balanceOf(address(disco));
        vm.prank(BOB);
        assertEq(disco.pruneExpiredUnstakes(_two(r1, r2)), 2, "two requests pruned");
        assertEq(disco.depositPendingVt(key), 0, "no reservation is left");
        assertEq(disco.depositVotingBalanceOf(key), 1_000e18, "the whole stake votes again");
        assertEq(mbrn.balanceOf(ALICE), aliceMbrn, "a prune moves no MBRN");
        assertEq(mbrn.balanceOf(address(disco)), discoMbrn, "the Disco holds the same MBRN");
        _assertReservationMatches(key, _two(r1, r2));
    }

    /// INSTANCE REGRESSION 5. The supply-cap vote counts the stake again when
    /// both same-block requests are cancelled. Red before the fix: 300 of
    /// ALICE's stake stayed uncounted for ever.
    function test_R139_theCapVote_countsTheWholeStakeAgain() public {
        bytes32 a = _dep(ALICE, 60, 1_000e18);
        _dep(BOB, 60, 1_000e18);
        vm.warp(vm.getBlockTimestamp() + voting.COMMITMENT_PERIOD_S() + 1);
        vm.prank(ALICE);
        voting.castVote(ASSET, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ASSET, 2_000e18);
        assertEq(voting.weightedAverage(ASSET), 1_500e18, "both count: (1,000 x 1,000 + 1,000 x 2,000) / 2,000");

        bytes32 r1 = _request(ALICE, a, 300e18);
        bytes32 r2 = _request(ALICE, a, 200e18);
        assertEq(voting.countedWeight(ALICE, ASSET), 500e18, "500 of ALICE's stake asked to leave");
        vm.startPrank(ALICE);
        disco.cancelUnstake(r1);
        disco.cancelUnstake(r2);
        vm.stopPrank();
        assertEq(voting.countedWeight(ALICE, ASSET), 1_000e18, "ALICE's whole stake counts again");
        assertEq(voting.weightedAverage(ASSET), 1_500e18, "the average is back, with no sync call");
    }

    /// INSTANCE REGRESSION 6. Ten requests in one block, on two deposits of
    /// two owners. Every key is its own, and each deposit's reservation is
    /// the sum of its own requests. Red before the fix: the keys of one
    /// deposit were equal.
    function test_R139_tenRequestsInOneBlock_everyKeyIsItsOwn() public {
        bytes32 ka = _dep(ALICE, 60, 1_000e18);
        bytes32 kb = _dep(BOB, 60, 1_000e18);
        bytes32[] memory ra = new bytes32[](5);
        bytes32[] memory rb = new bytes32[](5);
        for (uint256 i = 0; i < 5; ++i) {
            ra[i] = _request(ALICE, ka, (i + 1) * 10e18);
            rb[i] = _request(BOB, kb, (i + 1) * 20e18);
        }
        assertEq(disco.depositPendingVt(ka), 150e18, "10 + 20 + 30 + 40 + 50");
        assertEq(disco.depositPendingVt(kb), 300e18, "20 + 40 + 60 + 80 + 100");
        _assertReservationMatches(ka, ra);
        _assertReservationMatches(kb, rb);
        for (uint256 i = 0; i < 5; ++i) {
            for (uint256 j = 0; j < 5; ++j) {
                assertTrue(ra[i] != rb[j], "requests of two deposits share one key");
            }
        }
    }

    // -----------------------------------------------------------------
    // CONTROLS (pass before and after the fix)
    // -----------------------------------------------------------------

    /// Two requests in two blocks were two rows before, and still are.
    function test_R139_control_twoRequestsInTwoBlocks_areTwoRows() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 300e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 r2 = _request(ALICE, key, 200e18);
        assertTrue(r1 != r2);
        assertEq(disco.depositPendingVt(key), 500e18);
        _assertReservationMatches(key, _two(r1, r2));
    }

    /// One request completes and pays as before.
    function test_R139_control_oneRequest_completesAndPays() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 1_000e18);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        uint256 a0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(r1);
        assertEq(mbrn.balanceOf(ALICE) - a0, 1_000e18, "the whole stake is paid");
        (,,,,,, bool exists) = disco.backingDeposits(key);
        assertFalse(exists, "the deposit is removed");
    }

    /// A request is still its owner's alone: another address cannot cancel
    /// it, and a request inside its window is not pruned.
    function test_R139_control_onlyTheOwnerCancels_andALiveRequestIsNotPruned() public {
        bytes32 key = _dep(ALICE, 60, 1_000e18);
        bytes32 r1 = _request(ALICE, key, 300e18);
        bytes32 r2 = _request(ALICE, key, 200e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.cancelUnstake(r1);
        vm.prank(BOB);
        assertEq(disco.pruneExpiredUnstakes(_two(r1, r2)), 0, "nothing is pruned inside the window");
        assertEq(disco.depositPendingVt(key), 500e18);
    }
}
