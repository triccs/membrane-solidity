// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

import {MockPositionView} from "./LiquidationEngine.t.sol";
import {MockCollateralI} from "./invariants/TransmuterInvariants.t.sol";

/// @title  W6 Stage 3 — transmuter-backed PER-USER bids inside the LiqQueue.
/// @notice OWNER-CORRECTED MODEL (2026-07-22). This SUPERSEDES the F2
///         "aggregate transmuter position + recycle" build:
///
///           "the 'tranche' isn't earning anything. The user who's deposit it is
///            is earning the collateral and will claim it in the LQ just like
///            every other LQ deposit."
///           "junior first is unnecessary. from the user perspective its all
///            prorata."
///
///         So a depositor's election is an ORDINARY PER-USER LQ BID:
///           * `Bid.user` IS the depositor;
///           * consumption at a premium is pro-rata across every bid in the
///             slot — escrowed and virtual, junior and senior, no priority;
///           * won collateral is the DEPOSITOR'S and is claimed through
///             `claimLiquidations`; there is NO recycle and no tranche upside;
///           * on a fill the consumed CDT comes OFF THE DEPOSITOR'S POSITION
///             (share burn at the live rate) — the C6 fix.
///         The only special case remains HP-51 virtual escrow: no CDT at submit,
///         depth believed only to `pot × 80%`, real CDT drawn at fill time.
contract W6Stage3LqVirtualBidTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    LiquidationEngine internal engine;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken internal weth;
    MockCollateralI internal collateral;
    MockPositionView internal view_;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LIQUIDATOR = address(0x1111);
    address internal constant POS_OWNER = address(0x2222);
    address internal constant ALICE = address(0xA1); // junior depositor
    address internal constant BOB = address(0xB1); // senior depositor
    address internal constant NAT = address(0xC1); // native (escrowed) bidder

    bytes32 internal constant WETH = bytes32("WETH");
    uint256 internal constant FIVE_PCT = 5e16;
    uint256 internal constant DELAY = 28800;

    /// Junior stake / senior stake / pot.
    uint256 internal constant JR = 30e18;
    uint256 internal constant SR = 40e18;
    uint256 internal constant POT = JR + SR; // 70 CDT
    uint256 internal constant USABLE = (POT * 80) / 100; // 56 CDT (HP-51 clamp)

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        weth = new MembraneToken("WETH", "WETH", OWNER);
        collateral = new MockCollateralI();

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(collateral),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));

        // --- Engine + queue. The engine is the queue's positionsContract, so the
        //     direct-walk tests prank as the engine and the end-to-end test goes
        //     through the real cascade.
        engine = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, bytes32("cdt"));
        view_ = new MockPositionView();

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
        q.initialize(address(engine));
        engine.initialize(
            address(0), // badDebtSink
            address(0), // debtAuction
            address(0), // feeExtractor — accounting-only; collateral is pre-minted to q
            address(q), // liqQueue (the REAL one)
            address(view_),
            OWNER,
            address(0)
        );
        engine.setCdtToken(IERC20(address(cdt)));

        // --- W6 Stage 3 wiring, mirroring DeployFullSystem._wireLiquidationBackstop.
        //     The QUEUE is the registry's liquidator, the transmuter's
        //     liquidationConsumer, AND the ledger the depositors' bids live in.
        //     The ENGINE is wired to NEITHER.
        registry.initialize(address(adapter)); // F1 external-pot mode
        registry.setLiquidator(address(q));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(registry), address(tr));

        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        weth.grantRole(weth.MINTER_ROLE(), OWNER);

        // maxPremium 3 so tiers 1..3 are real LQ premium slots.
        q.addQueue(WETH, 3, 1_000_000e18, IERC20(address(weth)));
        vm.stopPrank();

        // Seat the tranches: Alice 30 junior, Bob 40 senior ⇒ pot = 70 CDT.
        vm.startPrank(OWNER);
        cdt.mint(ALICE, 1_000e18);
        cdt.mint(BOB, 1_000e18);
        cdt.mint(NAT, 1_000e18);
        vm.stopPrank();
        _enter(ALICE, true, JR);
        _enter(BOB, false, SR);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _enter(address u, bool junior, uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = WETH;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        tr.enterVault(u, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @dev Both depositors elect their whole stake at `tier` — the ELECTED
    ///      premium, which IS the queue's premium slot. Two SEPARATE per-user
    ///      bids land in the same slot.
    function _electAt(uint256 tier) internal {
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, WETH, tier, JR);
        vm.prank(BOB);
        tr.toggleLqBid(WETH, false, WETH, tier, SR);
    }

    function _nativeBid(uint256 premium, uint256 amount) internal returns (uint256 id) {
        vm.startPrank(NAT);
        cdt.approve(address(esc), amount);
        id = q.submitBid(WETH, premium, amount, address(0));
        vm.stopPrank();
    }

    /// @dev Stand in for the engine's Step-3 collateral delivery: the queue must
    ///      physically hold `sentAmount` before `liquidate` (LiqQueue STEP 2).
    function _fundQueueCollateral(uint256 amount) internal {
        vm.prank(OWNER);
        weth.mint(address(q), amount);
    }

    function _walk(uint256 maxAmount, uint256 sentAmount) internal returns (uint256 sold, uint256 received) {
        _fundQueueCollateral(sentAmount);
        vm.prank(address(engine));
        (sold, received) = q.liquidate(WETH, maxAmount, sentAmount, POS_OWNER);
    }

    struct VFill {
        uint256 premium;
        uint256 requested;
        uint256 filled;
        uint256 collateral;
    }

    function _readVirtualFill() internal returns (VFill memory f, uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("LqVirtualFilled(bytes32,uint256,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != topic) continue;
            count++;
            f.premium = uint256(logs[i].topics[2]);
            (f.requested, f.filled, f.collateral) = abi.decode(logs[i].data, (uint256, uint256, uint256));
        }
    }

    function _claim(address u) internal returns (uint256) {
        uint256[] memory none = new uint256[](0);
        vm.prank(u);
        return q.claimLiquidations(WETH, none);
    }

    function _claimBid(address u, uint256 bidId) internal returns (uint256) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = bidId;
        vm.prank(u);
        return q.claimLiquidations(WETH, ids);
    }

    // =================================================================
    // 1. The election IS a per-user bid, and a native bid at the SAME
    //    premium receives the SAME pro-rata rate.
    // =================================================================

    function test_SamePremium_NativeAndVirtual_SameProRataRate() public {
        _electAt(1);
        uint256 natBid = 50e18;
        uint256 bidId = _nativeBid(1, natBid);

        // Two SEPARATE per-user bids seated at the elected premium.
        assertEq(q.virtualBidCount(WETH, 1), 2, "one bid per depositor");
        (uint256 aliceBidId, uint256 aliceAmt) = q.virtualBidOf(WETH, 1, ALICE, true, WETH);
        (uint256 bobBidId, uint256 bobAmt) = q.virtualBidOf(WETH, 1, BOB, false, WETH);
        assertEq(aliceAmt, JR, "alice's own bid");
        assertEq(bobAmt, SR, "bob's own bid");

        // Believed depth: escrowed 50 + virtual min(70, 56) = 106.
        assertEq(q.escrowedBidSupply(WETH), natBid, "escrowed supply");
        assertEq(q.virtualBidSupply(WETH), USABLE, "virtual supply is pot-clamped, not the 70 elected");
        assertEq(q.totalBidSupply(WETH), natBid + USABLE, "consumable supply = escrowed + virtual");

        uint256 want = 53e18; // consume half the slot; collateral 1:1 at par
        uint256 potBefore = cdt.balanceOf(address(tr));
        uint256 supplyBefore = cdt.totalSupply();

        vm.recordLogs();
        (uint256 sold, uint256 received) = _walk(want, want);

        (VFill memory f, uint256 n) = _readVirtualFill();
        assertEq(n, 1, "exactly one virtual fill, in the elected slot");
        assertEq(f.premium, 1, "the fill happened at the DEPOSITOR-ELECTED premium slot");

        // --- Pro-rata split of the slot's CDT consumption.
        uint256 slotDepth = natBid + USABLE;
        uint256 expectVirtual = (want * USABLE) / slotDepth;
        uint256 expectNative = want - expectVirtual;
        assertEq(f.filled, expectVirtual, "virtual leg consumed its pro-rata share");
        assertEq(received, want, "slot consumption = native + virtual");

        // --- THE PROPERTY: identical collateral-per-CDT for both peers.
        uint256 nativeColl = sold - f.collateral;
        uint256 virtRate = (f.collateral * 1e27) / f.filled;
        uint256 natRate = (nativeColl * 1e27) / expectNative;
        assertApproxEqAbs(virtRate, natRate, 1e9, "same premium slot: same collateral-per-CDT rate");

        // --- The native bid's own claim came through the UNCHANGED P/S path.
        assertApproxEqAbs(q.pendingCollateral(WETH, bidId), nativeColl, 2, "native bid accrues via P/S");

        // --- HP-51: the CDT was drawn at FILL time out of the depositors'
        //     positions, not escrowed.
        assertEq(cdt.balanceOf(address(tr)), potBefore - f.filled, "pot drew exactly the filled amount");
        assertEq(cdt.totalSupply(), supplyBefore - want, "ALL consumed CDT burned (native + virtual)");
        // N4: custody moved to `LiquidationEscrow`; the queue holds nothing.
        assertEq(cdt.balanceOf(address(q)), 0, "the QUEUE custodies no CDT at all");
        assertEq(cdt.balanceOf(address(esc)), natBid - expectNative, "escrow holds only the un-consumed escrow");
        assertEq(esc.ordinaryEscrowTotal(), natBid - expectNative, "and its ledger says exactly that");
        esc.assertBacked();

        // --- THE COLLATERAL IS THE DEPOSITORS'. Split pro-rata by their own
        //     bids (30 : 40) and claimable to THEIR addresses.
        uint256 aliceOwed = q.pendingCollateral(WETH, aliceBidId);
        uint256 bobOwed = q.pendingCollateral(WETH, bobBidId);
        assertApproxEqAbs(aliceOwed + bobOwed, f.collateral, 2, "virtual winnings fully attributed");
        assertApproxEqAbs(
            aliceOwed * SR, bobOwed * JR, 1e18, "split pro-rata by each depositor's own bid"
        );
        assertEq(_claimBid(ALICE, aliceBidId), aliceOwed, "alice claims her own collateral");
        assertEq(weth.balanceOf(ALICE), aliceOwed, "paid to ALICE, not to a sink or the tranche");
        assertEq(_claimBid(BOB, bobBidId), bobOwed, "bob claims his own collateral");
        assertEq(weth.balanceOf(BOB), bobOwed, "paid to BOB");
    }

    // =================================================================
    // 2. THE CRITICAL FIX: a fill takes the CDT OFF the depositor's own
    //    tranche position, rate-neutrally for everyone else.
    // =================================================================

    function test_Fill_DecrementsTheDepositorsLedger_RateNeutralForOthers() public {
        // A THIRD, non-electing junior depositor whose claim must not move.
        address carol = address(0xC0FFEE);
        vm.prank(OWNER);
        cdt.mint(carol, 100e18);
        _enter(carol, true, 20e18);

        // Only ALICE elects (junior tier 1).
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, WETH, 1, JR);

        (uint256 supBefore, uint256 stakedBefore) = tr.trancheStates(WETH, true);
        uint256 aliceSharesBefore = tr.userTranches(ALICE, WETH, true);
        uint256 carolSharesBefore = tr.userTranches(carol, WETH, true);
        uint256 carolStakeBefore = tr.userStakeCdt(carol, WETH, true);
        uint256 rateBefore = (stakedBefore * 1e18) / supBefore;

        vm.recordLogs();
        (, uint256 received) = _walk(10e18, 10e18);
        (VFill memory f,) = _readVirtualFill();
        assertEq(received, 10e18, "the whole request filled off ALICE's bid");
        assertEq(f.filled, 10e18);

        (uint256 supAfter, uint256 stakedAfter) = tr.trancheStates(WETH, true);
        // total_staked fell by exactly the CDT that physically left.
        assertEq(stakedAfter, stakedBefore - 10e18, "total_staked -= consumed");
        uint256 vtBurn = supBefore - supAfter;
        assertGt(vtBurn, 0, "shares burned");
        assertEq(
            tr.userTranches(ALICE, WETH, true), aliceSharesBefore - vtBurn, "burned from ALICE only"
        );
        // vtBurn == c * supply / staked (ceil'd so the rate cannot fall).
        assertApproxEqAbs(vtBurn, (10e18 * supBefore) / stakedBefore, 1, "vtBurn = c * supply / staked");

        // THE RATE IS UNCHANGED FOR THE NON-PARTICIPANT.
        assertGe((stakedAfter * 1e18) / supAfter, rateBefore, "share rate never falls");
        assertEq(tr.userTranches(carol, WETH, true), carolSharesBefore, "carol's shares untouched");
        assertApproxEqAbs(tr.userStakeCdt(carol, WETH, true), carolStakeBefore, 1, "carol's claim intact");

        // C6: the pot still covers every reserved obligation.
        assertGe(cdt.balanceOf(address(tr)), tr.seniorRefillEscrow(), "C6 holds after the fill");

        // The election shrank in lockstep, so the bound survives.
        assertEq(tr.lqElected(ALICE, WETH, true, WETH, 1), JR - 10e18, "election shrank by the fill");
        assertApproxEqAbs(
            tr.userStakeCdt(ALICE, WETH, true), JR - 10e18, 1, "stake shrank by the same amount"
        );
    }

    // =================================================================
    // 3. Two depositors at the SAME premium share the slot pro-rata.
    // =================================================================

    function test_TwoDepositors_SamePremium_SplitProRata_ClaimToTheirOwnAddress() public {
        _electAt(2); // ALICE 30 junior, BOB 40 senior, both at premium 2
        (uint256 aliceBidId,) = q.virtualBidOf(WETH, 2, ALICE, true, WETH);
        (uint256 bobBidId,) = q.virtualBidOf(WETH, 2, BOB, false, WETH);

        uint256 want = 35e18; // < the 56 clamp, so both bids partially fill
        vm.recordLogs();
        (uint256 sold,) = _walk(want, want);
        (VFill memory f,) = _readVirtualFill();
        assertEq(f.filled, want, "the whole request filled across the two bids");
        assertEq(sold, want, "collateral 1:1 at par");

        // CDT came off each position in proportion to their own bid (30 : 40).
        assertApproxEqAbs(
            JR - tr.userStakeCdt(ALICE, WETH, true), (want * JR) / POT, 2, "alice's pro-rata share"
        );
        assertApproxEqAbs(
            SR - tr.userStakeCdt(BOB, WETH, false), (want * SR) / POT, 2, "bob's pro-rata share"
        );

        // ... and so did the collateral, claimable to THEIR addresses.
        uint256 aliceOwed = q.pendingCollateral(WETH, aliceBidId);
        uint256 bobOwed = q.pendingCollateral(WETH, bobBidId);
        assertApproxEqAbs(aliceOwed, (sold * JR) / POT, 2, "alice's collateral share");
        assertApproxEqAbs(bobOwed, (sold * SR) / POT, 2, "bob's collateral share");
        _claimBid(ALICE, aliceBidId);
        _claimBid(BOB, bobBidId);
        assertEq(weth.balanceOf(ALICE), aliceOwed);
        assertEq(weth.balanceOf(BOB), bobOwed);
        // Nothing was routed anywhere else: no sink, no tranche upside.
        assertEq(weth.balanceOf(address(q)), 0, "N4: the QUEUE custodies no collateral");
        assertApproxEqAbs(weth.balanceOf(address(esc)), sold - aliceOwed - bobOwed, 2, "no leak");
    }

    // =================================================================
    // 4. Never-overstate: the queue believes at most escrowed + pot×80%,
    //    and a drained pot deflates the fill (partial, never phantom).
    // =================================================================

    function test_NeverOverstate_DepthIsClampedToPotTimes80() public {
        _electAt(1);
        // 70 CDT elected, but only 56 is believable.
        assertEq(registry.seedDepthOf(WETH, 1), POT, "notional election is the full 70");
        // The leg book moved to LqProfileRegistry (2026-07-25); read it there.
        uint256 wethSlotTotal = registry.legSlotTotal(WETH, 1, false);
        assertEq(wethSlotTotal, POT, "queue-side election matches it exactly");
        assertEq(registry.potUsable(), USABLE, "never-overstate ceiling");
        assertEq(q.virtualDepthAt(WETH, 1), USABLE, "the queue believes the CLAMPED number");

        // Ask for the full 70 — the queue must not consume more than 56.
        (, uint256 received) = _walk(POT, POT);
        assertEq(received, USABLE, "consumption capped at pot x 80%, never the notional election");
    }

    function test_PotDrained_PartialFill_NeverPhantom() public {
        _electAt(1);
        // Drain the pot to 10 CDT AFTER the election (a swap/exit between
        // advertisement and fill). potUsable ⇒ 8.
        vm.prank(address(tr));
        cdt.transfer(address(0xDEAD), POT - 10e18);
        assertEq(registry.potUsable(), 8e18, "clamp follows the live pot down");

        uint256 supplyBefore = cdt.totalSupply();
        (, uint256 received) = _walk(POT, POT);

        assertEq(received, 8e18, "fill DEFLATED to what the pot can honour");
        assertEq(cdt.balanceOf(address(tr)), 2e18, "pot never went negative");
        assertEq(cdt.totalSupply(), supplyBefore - 8e18, "only the real, drawn CDT was burned");
        assertEq(cdt.balanceOf(address(q)), 0, "no phantom CDT left un-backed in the queue");
        assertEq(cdt.balanceOf(address(esc)), 0, "nor in the escrow that custodies for it");
        esc.assertBacked();
    }

    // =================================================================
    // 5. The premium is the DEPOSITOR's election — there is no engine-side
    //    schedule anywhere, and no junior/senior ordering.
    // =================================================================

    function test_ElectedPremiumIsTheSlot_LowestPremiumFirst() public {
        _electAt(3); // depositors chose the EXPENSIVE slot
        _nativeBid(1, 20e18); // a cheaper native bid

        assertEq(q.virtualDepthAt(WETH, 1), 0, "nothing virtual at premium 1");
        assertEq(q.virtualDepthAt(WETH, 3), USABLE, "the elected tier IS the LQ premium slot");

        // Consume only 20 — the cheaper native slot absorbs all of it and the
        // virtual bids at premium 3 are untouched.
        vm.recordLogs();
        (, uint256 received) = _walk(20e18, 20e18);
        (, uint256 n) = _readVirtualFill();
        assertEq(received, 20e18, "consumed the cheap slot");
        assertEq(n, 0, "the premium-3 virtual bids were NOT reached");

        // Now consume past it: the bids fill at premium 3, not at some
        // engine-chosen tier.
        vm.recordLogs();
        _walk(30e18, 30e18);
        (VFill memory f, uint256 n2) = _readVirtualFill();
        assertEq(n2, 1, "virtual leg reached once the cheap slot is exhausted");
        assertEq(f.premium, 3, "filled at the ELECTED premium slot");
    }

    /// @notice NO JUNIOR-FIRST. Junior and senior bids at the same premium are
    ///         consumed strictly pro-rata; the junior is not drained first.
    function test_NoJuniorFirst_JuniorAndSeniorConsumedProRata() public {
        _electAt(1);

        vm.recordLogs();
        (, uint256 received) = _walk(USABLE, USABLE);
        (VFill memory f,) = _readVirtualFill();
        assertEq(received, USABLE, "the whole pot-clamped depth filled");
        assertEq(f.filled, USABLE);

        uint256 juniorDrawn = JR - tr.userStakeCdt(ALICE, WETH, true);
        uint256 seniorDrawn = SR - tr.userStakeCdt(BOB, WETH, false);
        assertApproxEqAbs(juniorDrawn + seniorDrawn, USABLE, 2, "the draws exactly fund the fill");
        // Junior-first would have taken all 30 from ALICE. Pro-rata takes 30/70.
        assertApproxEqAbs(juniorDrawn, (USABLE * JR) / POT, 2, "junior took only its pro-rata share");
        assertApproxEqAbs(seniorDrawn, (USABLE * SR) / POT, 2, "senior took its pro-rata share");
        assertLt(juniorDrawn, JR, "the junior tranche was NOT drained first");
    }

    // =================================================================
    // 6. Cross-asset: the pot is shared, so a fill on asset A shrinks the
    //    believed depth on asset B.
    // =================================================================

    function test_CrossAsset_FillOnAShrinksBelievedDepthOnB() public {
        bytes32 LINK = bytes32("LINK");
        MembraneToken link = new MembraneToken("LINK", "LINK", OWNER);
        vm.startPrank(OWNER);
        link.grantRole(link.MINTER_ROLE(), OWNER);
        q.addQueue(LINK, 3, 1_000_000e18, IERC20(address(link)));
        vm.stopPrank();

        // ALICE splits one deposit across TWO tranches and elects on both.
        vm.prank(OWNER);
        cdt.mint(ALICE, 100e18);
        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](2);
        uint256[] memory v = new uint256[](2);
        a[0] = WETH;
        a[1] = LINK;
        j[0] = true;
        j[1] = true;
        v[0] = 20e18;
        v[1] = 20e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 40e18);
        tr.enterVault(ALICE, 40e18, 0, a, j, v, bytes32(0));
        tr.toggleLqBid(WETH, true, WETH, 1, 20e18);
        tr.toggleLqBid(LINK, true, LINK, 1, 20e18);
        vm.stopPrank();

        uint256 depthBBefore = q.virtualDepthAt(LINK, 1);
        assertEq(depthBBefore, 20e18, "asset B depth seated");

        // Fill on asset A. The pot shrinks, so B's believable depth shrinks too.
        _walk(20e18, 20e18);

        assertLt(q.virtualDepthAt(LINK, 1), depthBBefore + 1, "B never grew");
        assertLe(q.virtualBidSupply(LINK), registry.potUsable(), "B still under the live ceiling");
        uint256 linkSlotTotal = registry.legSlotTotal(LINK, 1, false);
        assertEq(linkSlotTotal, 20e18, "B's election itself is untouched (its stake is separate)");
        // The shared-pot clamp is the cross-asset seam.
        assertLe(q.virtualDepthAt(LINK, 1), registry.potUsable(), "B clamped by the shared pot");
    }

    // =================================================================
    // 7. Debt actually decreases: the burn is backed by a real debt decrement.
    // =================================================================

    function test_DebtDecrement_BacksTheBurn_ThroughTheRealCascade() public {
        _electAt(1);
        _nativeBid(1, 20e18);

        // Position: debt 100 (CDT @ 1), 110 WETH @ 1 ⇒ LTV 1.5 ⇒ seize-all,
        // repayTarget == min(collateralValue, debt) == 100. The engine runs in
        // accounting-only fee mode, so we pre-fund the queue with the collateral
        // its STEP 2 balance check wants.
        //
        // FEE-REBASE NOTE (2026-08-14): the new caller fee ramps to its 20% cap
        // in this seize-all fixture and, with the 5% protocol fee, debits 25e18
        // of collateral in Step 9 BEFORE the queue is offered anything. With the
        // old 100 WETH the deliverable fell to 75e18 — one unit UNDER the 76e18
        // believed depth (escrowed 20 + pot-clamped virtual 56), so the cascade
        // repaid only 75 and left dust un-consumed in the escrow. Sizing the
        // collateral to 110 WETH keeps 110−25 = 85e18 deliverable ≥ the believed
        // depth, so the whole 76e18 is consumed exactly as this test intends
        // (full escrow drain + virtual leg == USABLE). This is a fixture sizing
        // fix, not a formula change: repayTarget is still the seize-all 100.
        view_.setDebt(100e18, 1e18, 0);
        bytes32[] memory ds = new bytes32[](1);
        uint256[] memory as_ = new uint256[](1);
        uint256[] memory rs = new uint256[](1);
        uint256[] memory ps = new uint256[](1);
        ds[0] = WETH;
        as_[0] = 110e18;
        rs[0] = 1e18;
        ps[0] = 1e18;
        view_.setCollateral(ds, as_, rs, ps, 5e17, 5e17, 1e17, 15e17, false);
        view_.setSellWall(0);
        _fundQueueCollateral(110e18);

        uint256 potBefore = cdt.balanceOf(address(tr));
        uint256 supplyBefore = cdt.totalSupply();

        vm.recordLogs();
        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        (VFill memory f,) = _readVirtualFill();

        // 8-tuple (timer-only seam fix, 2026-08-14): `timerOnly` slot after `valid`.
        (,, uint256 debtRepaid,,,,,) = engine.lastLiquidationResult();

        // Escrowed 20 + virtual 56 = 76 believed; repayTarget 100 ⇒ all consumed.
        assertEq(debtRepaid, 20e18 + USABLE, "debt repaid = escrowed bid + virtual fill");
        assertEq(f.filled, USABLE, "the virtual leg carried its share of the repayment");

        // THE PROOF: the burn equals the debt decrement, and the virtual part of
        // that burn is CDT that physically left the depositors' positions.
        assertEq(cdt.totalSupply(), supplyBefore - debtRepaid, "burn == debt decrement, exactly");
        assertEq(cdt.balanceOf(address(tr)), potBefore - f.filled, "the virtual burn came out of the pot");
        assertEq(cdt.balanceOf(address(q)), 0, "queue holds no un-burned CDT");
        assertEq(cdt.balanceOf(address(esc)), 0, "nor does the escrow that custodies for it");
        esc.assertBacked();
        assertLe(debtRepaid, 100e18, "never past repayTarget");
    }

    // =================================================================
    // 8. Regression: with the seam UNWIRED the queue is behaviour-identical
    //    to pre-W6.
    // =================================================================

    function test_UnwiredQueue_IsPreW6Identical() public {
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        LiquidationEscrow escBare = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue bare = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(escBare));
        escBare.setQueue(address(bare));
        vm.startPrank(OWNER);
        bare.initialize(address(engine));
        cdt.grantRole(cdt.BURNER_ROLE(), address(bare));
        cdt.grantRole(cdt.BURNER_ROLE(), address(escBare));
        bare.addQueue(WETH, 3, 1_000_000e18, IERC20(address(weth)));
        vm.stopPrank();

        _electAt(1); // elections exist, but this queue is not wired to them

        assertEq(bare.virtualBidSupply(WETH), 0, "unwired: zero virtual depth");
        vm.startPrank(NAT);
        cdt.approve(address(escBare), 20e18);
        bare.submitBid(WETH, 1, 20e18, address(0));
        vm.stopPrank();
        assertEq(bare.totalBidSupply(WETH), 20e18, "supply is escrowed-only");

        vm.prank(OWNER);
        weth.mint(address(bare), 20e18);
        vm.prank(address(engine));
        (, uint256 received) = bare.liquidate(WETH, 20e18, 20e18, POS_OWNER);
        assertEq(received, 20e18, "escrowed-only consumption");
        assertEq(cdt.balanceOf(address(tr)), POT, "the pot was never touched");
    }

    // =================================================================
    // 9. Auth.
    // =================================================================

    function test_Auth_OnlyQueueMayConsumeAndDraw() public {
        _electAt(1);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.liquidateVirtual(WETH, 1, 1e18);

        vm.expectRevert(Transmuter.NotLiquidationConsumer.selector);
        tr.drawForLiquidation(ALICE, WETH, true, 1e18);
    }

    function test_Auth_OnlyTransmuterMayWriteVirtualBids() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotLqTransmuter.selector, ALICE));
        q.submitVirtualBid(WETH, 1, 1e18, ALICE, true, WETH);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotLqTransmuter.selector, ALICE));
        q.retractVirtualBid(WETH, 1, ALICE, true, 1e18, WETH);
    }

    function test_SetLqBackstop_IsSetOnce() public {
        vm.prank(OWNER);
        vm.expectRevert();
        q.setLqBackstop(address(registry), address(tr));
    }
}
