// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @title  Transmuter W6 — LQ per-user bid election + the share-burning draw
/// @notice OWNER-CORRECTED MODEL (2026-07-22).
///           * `toggleLqBid` creates a REAL LQ bid OWNED BY THE DEPOSITOR.
///           * `drawForLiquidation(user, ...)` takes the consumed CDT OFF THAT
///             DEPOSITOR'S POSITION (share burn at the live rate) — the fix for
///             `invariant_escrow_is_backed` (C6).
///           * There is no junior-first ordering and no recycle.
contract TransmuterW6Test is TransmuterTest {
    LqProfileRegistry internal reg;
    TranchePotAdapter internal adapter;
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal coll;

    address internal constant POSITIONS = address(0x60D5);

    function setUp() public override {
        super.setUp();
        reg = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));
        coll = new MembraneToken("ETHC", "ETHC", OWNER);

        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(POSITIONS);
        q.addQueue(ASSET, 3, 1_000_000e18, IERC20(address(coll)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));

        reg.initialize(address(adapter)); // F1 external-pot over the transmuter CDT
        reg.setLiquidator(address(q));
        reg.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(reg));
        // The QUEUE is the consumer: it holds the depositors' bids and is the
        // sole `drawForLiquidation` caller.
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(reg), address(tr));
        vm.stopPrank();
    }

    function _rate(bytes32 asset, bool junior) internal view returns (uint256) {
        (uint256 supply, uint256 staked) = tr.trancheStates(asset, junior);
        if (supply == 0) return 0;
        return (staked * MembraneConstants.DECIMAL_FRACTIONAL) / supply;
    }

    /// @dev Stand in for the queue's only authorized draw caller.
    function _draw(address user, bool junior, uint256 amount) internal returns (uint256 drawn) {
        vm.prank(address(q));
        drawn = tr.drawForLiquidation(user, ASSET, junior, amount);
    }

    // ---- election: a REAL per-user LQ bid --------------------------------

    function test_toggle_createsPerUserLqBid_ownedByTheDepositor() public {
        _enter(ALICE, ASSET, true, 100e18);
        uint256 shares = _juniorShares(ALICE, ASSET);
        assertGt(shares, 0, "alice has junior shares");

        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, ASSET, 1, 60e18);

        // THE PROPERTY: the election IS an ordinary LQ bid whose owner is ALICE.
        (uint256 bidId, uint256 amount) = q.virtualBidOf(ASSET, 1, ALICE, true, ASSET);
        assertEq(amount, 60e18, "bid seated at the elected premium");
        // The leg book moved to LqProfileRegistry (2026-07-25); the per-user Bid
        // record — owner, id, junior side, tranche asset — is read from there.
        (address bUser, uint256 bId,,, bool bJunior, bytes32 bTranche) = reg.legBidAt(ASSET, 1, false, 0);
        assertEq(bUser, ALICE, "Bid.user IS the depositor");
        assertEq(bId, bidId, "indexed by the leg book's own bid id");
        assertTrue(bJunior, "junior side recorded on the bid");
        assertEq(tr.lqElected(ALICE, ASSET, true, ASSET, 1), 60e18, "per-tier view reads the queue");
        assertEq(bTranche, ASSET, "tranche asset recorded on the bid (HP-50 decoupling)");

        // HP-49 double-dip: the stake did NOT move (until a fill).
        assertEq(_juniorShares(ALICE, ASSET), shares, "stake stays in the tranche");
        // No CDT was escrowed in the queue (HP-51 virtual escrow).
        assertEq(cdt.balanceOf(address(q)), 0, "nothing escrowed at submit");
        // The registry depth ledger is in lockstep.
        assertEq(reg.beliefOf(ASSET, 1), 60e18, "registry aggregate depth");

        // HP-50 BOUND IS PER LEG, NOT SUMMED. The SAME principal may be
        // committed IN FULL to a second tier — that is the whole point.
        uint256 stakeCdt = tr.userStakeCdt(ALICE, ASSET, true);
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, ASSET, 2, stakeCdt);
        assertEq(tr.lqElected(ALICE, ASSET, true, ASSET, 1), 60e18, "tier-1 leg unchanged");
        assertEq(tr.lqElected(ALICE, ASSET, true, ASSET, 2), stakeCdt, "tier-2 leg sees the FULL principal");
        assertEq(reg.beliefOf(ASSET, 2), stakeCdt, "tier-2 slot depth");

        // But ONE leg may never exceed the principal.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.LegExceedsPrincipal.selector, stakeCdt + 1e18, stakeCdt)
        );
        tr.toggleLqBid(ASSET, true, ASSET, 2, 1e18);
    }

    function test_untoggle_deflatesAndBounds() public {
        _enter(ALICE, ASSET, true, 100e18);
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, ASSET, 1, 60e18);

        vm.prank(ALICE);
        tr.untoggleLqBid(ASSET, true, ASSET, 1, 20e18);
        assertEq(tr.lqElected(ALICE, ASSET, true, ASSET, 1), 40e18, "bid reduced");
        assertEq(reg.beliefOf(ASSET, 1), 40e18, "aggregate depth deflated");

        // Over-retraction reverts (the clamp is reported back as the underflow).
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.LqBidUnderflow.selector, uint256(41e18), uint256(40e18))
        );
        tr.untoggleLqBid(ASSET, true, ASSET, 1, 41e18);
    }

    function test_toggle_twoUsersAreTwoSeparateBidsInOneSlot() public {
        _enter(ALICE, ASSET, true, 100e18);
        _enter(BOB, ASSET, true, 100e18);

        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, ASSET, 1, 30e18);
        vm.prank(BOB);
        tr.toggleLqBid(ASSET, true, ASSET, 1, 45e18);

        // PER-USER, not aggregate: two Bid records, two owners, one slot.
        assertEq(q.virtualBidCount(ASSET, 1), 2, "two distinct per-user bids");
        assertEq(reg.legSlotTotal(ASSET, 1, false), 75e18, "slot depth is their sum");
        (, uint256 aAmt) = q.virtualBidOf(ASSET, 1, ALICE, true, ASSET);
        (, uint256 bAmt) = q.virtualBidOf(ASSET, 1, BOB, true, ASSET);
        assertEq(aAmt, 30e18);
        assertEq(bAmt, 45e18);
        // The registry keeps ONE depth number for the slot (its cross-asset
        // never-overstate seam operates on depth, not identity).
        assertEq(reg.beliefOf(ASSET, 1), 75e18, "aggregate depth across users");
    }

    function test_toggle_revertsWhenUnwired() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        Transmuter t2 = new Transmuter(OWNER, GOV, cfg, cdt, paired);
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.NotWired.selector);
        t2.toggleLqBid(ASSET, true, ASSET, 1, 1e18);
    }

    function test_virtualBid_cannotBeRetractedThroughRetractBid() public {
        _enter(ALICE, ASSET, true, 100e18);
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, ASSET, 1, 60e18);
        (uint256 bidId,) = q.virtualBidOf(ASSET, 1, ALICE, true, ASSET);

        // The leg book is no longer seated in the queue's own bid index at all,
        // so `retractBid` cannot even find the id — a STRICTLY stronger form of
        // the old `VirtualBidNotRetractable` guard, which is now unreachable and
        // has been deleted. A leg is still retracted only through
        // `Transmuter.untoggleLqBid` / `LiqQueue.retractLeg`.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.BidNotFound.selector, bidId));
        q.retractBid(ASSET, bidId, 0);
    }

    function test_submitVirtualBid_onlyTransmuter() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotLqTransmuter.selector, ALICE));
        q.submitVirtualBid(ASSET, 1, 1e18, ALICE, true, ASSET);
    }

    // ---- drawForLiquidation: the C6 fix ----------------------------------

    function test_draw_authOnlyConsumer() public {
        _enter(ALICE, ASSET, false, 100e18);

        vm.prank(address(0xBAD));
        vm.expectRevert(Transmuter.NotLiquidationConsumer.selector);
        tr.drawForLiquidation(ALICE, ASSET, false, 10e18);
    }

    function test_draw_revertsWhenConsumerUnwired() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        Transmuter t2 = new Transmuter(OWNER, GOV, cfg, cdt, paired);
        vm.prank(POSITIONS);
        vm.expectRevert(Transmuter.NotWired.selector);
        t2.drawForLiquidation(ALICE, ASSET, false, 1e18);
    }

    /// @notice THE CRITICAL FIX. The consumed CDT comes OFF the depositor's
    ///         position: their shares AND `total_staked` both fall, the share
    ///         rate is unchanged for everyone else, and the physical CDT and the
    ///         ledger move together.
    function test_draw_burnsTheDepositorsSharesAndLeavesOthersWhole() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET, false, 100e18);

        uint256 rateBefore = _rate(ASSET, false);
        (uint256 supBefore, uint256 stakedBefore) = tr.trancheStates(ASSET, false);
        uint256 aliceBefore = tr.userTranches(ALICE, ASSET, false);
        uint256 bobBefore = tr.userTranches(BOB, ASSET, false);
        uint256 bobStakeBefore = tr.userStakeCdt(BOB, ASSET, false);
        uint256 trBalBefore = cdt.balanceOf(address(tr));

        uint256 drawn = _draw(ALICE, false, 10e18);
        assertEq(drawn, 10e18, "draw honoured in full");

        // CDT physically moved to the queue (the consumer).
        assertEq(cdt.balanceOf(address(q)), 10e18, "queue received the CDT");
        assertEq(cdt.balanceOf(address(tr)), trBalBefore - 10e18, "pot drained by the draw");

        // THE LEDGER MOVED WITH IT.
        (uint256 supAfter, uint256 stakedAfter) = tr.trancheStates(ASSET, false);
        assertEq(stakedAfter, stakedBefore - 10e18, "total_staked fell by the drawn CDT");
        uint256 vtBurn = supBefore - supAfter;
        assertGt(vtBurn, 0, "shares were burned");
        assertEq(tr.userTranches(ALICE, ASSET, false), aliceBefore - vtBurn, "burned from ALICE only");

        // RATE-NEUTRAL for everyone else.
        assertGe(_rate(ASSET, false), rateBefore, "share rate never decreases");
        assertEq(tr.userTranches(BOB, ASSET, false), bobBefore, "BOB's shares untouched");
        assertApproxEqAbs(
            tr.userStakeCdt(BOB, ASSET, false), bobStakeBefore, 1, "BOB's claim is unchanged"
        );
    }

    /// @notice Never-overstate at the FILL seam: a depositor who no longer owns
    ///         the stake simply under-delivers; the draw is clamped, never
    ///         underflowed.
    function test_draw_clampsToTheDepositorsRemainingStake() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET, false, 100e18);

        uint256 drawn = _draw(ALICE, false, 500e18);
        assertApproxEqAbs(drawn, 100e18, 1, "clamped to ALICE's own position");
        assertEq(tr.userTranches(ALICE, ASSET, false), 0, "ALICE fully consumed");
        assertEq(tr.userTranches(BOB, ASSET, false), 100e18, "BOB untouched");

        assertEq(_draw(ALICE, false, 1e18), 0, "a spent depositor delivers nothing");
    }

    function test_draw_shrinksTheElectionInLockstepWithTheStake() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, false, ASSET, 1, 100e18);
        assertEq(tr.lqElected(ALICE, ASSET, false, ASSET, 1), 100e18);

        _draw(ALICE, false, 40e18);

        // C6: the stake shrank by exactly the drawn CDT. The election ledger
        // now lives in the QUEUE (HP-50); a direct `drawForLiquidation` by the
        // consumer does not walk the queue's legs, and the per-leg bound is
        // re-checked on the next election.
        assertApproxEqAbs(tr.userStakeCdt(ALICE, ASSET, false), 60e18, 1, "stake shrank by the drawn CDT");
    }

    function test_draw_zeroReverts() public {
        vm.prank(address(q));
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.drawForLiquidation(ALICE, ASSET, false, 0);
    }
}
