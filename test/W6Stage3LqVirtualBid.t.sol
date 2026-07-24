// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

import {MockPositionView} from "./LiquidationEngine.t.sol";
import {MockCollateralI} from "./invariants/TransmuterInvariants.t.sol";

/// @title  W6 Stage 3 (REWORKED to HP-49) — transmuter VIRTUAL bids INSIDE the
///         LiquidationQueue.
/// @notice HP-49 SUPERSEDES HP-45. The prior build (commit 6175c3c) added a
///         SEPARATE cascade step `LiquidationEngine._step4b_lqProfileBackstop`
///         with its own engine-side 1/5/10% premium schedule, running after the
///         whole LiqQueue step. That was reverted: the engine is byte-identical
///         to pre-W6 again.
///
///         The transmuter's tranche CDT is now an ORDINARY BID in the queue's
///         own premium slots:
///           * consumed in the SAME `LiqQueue.liquidate()` slot walk,
///           * at the premium the DEPOSITOR ELECTED (`toggleLqBid(..., tier)`),
///           * splitting collateral at the SAME pro-rata rate as native bids.
///         The only special case is HP-51 virtual escrow: no CDT at
///         `submitBid`, depth believed only to `pot × 80%`, real CDT pulled at
///         fill time via `drawForLiquidation` (junior-first, HP-47).
contract W6Stage3LqVirtualBidTest is Test {
    LiqQueue internal q;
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
    address internal constant NAT = address(0xC1); // native bidder
    address internal constant SINK = address(0x5111); // stands in for the Auction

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
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg);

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
        //     HP-49: the QUEUE is the registry's liquidator and the transmuter's
        //     liquidationConsumer. The ENGINE is wired to NEITHER.
        registry.initialize(address(adapter)); // F1 external-pot mode
        registry.setLiquidator(address(q));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(registry), address(tr), SINK);

        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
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
    ///      premium, which IS the queue's premium slot.
    function _electAt(uint256 tier) internal {
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, JR, tier);
        vm.prank(BOB);
        tr.toggleLqBid(WETH, false, SR, tier);
    }

    function _nativeBid(uint256 premium, uint256 amount) internal returns (uint256 id) {
        vm.startPrank(NAT);
        cdt.approve(address(q), amount);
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
        uint256 juniorDraw;
        uint256 seniorDraw;
        uint256 collateral;
    }

    function _readVirtualFill() internal returns (VFill memory f, uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("LqVirtualFilled(bytes32,uint256,uint256,uint256,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != topic) continue;
            count++;
            f.premium = uint256(logs[i].topics[2]);
            (f.requested, f.filled, f.juniorDraw, f.seniorDraw, f.collateral) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
        }
    }

    // =================================================================
    // 1. The owner's requirement: a native bid and a transmuter virtual
    //    bid at the SAME premium slot are consumed PRO-RATA at the SAME
    //    rate and receive proportional collateral.
    // =================================================================

    function test_SamePremium_NativeAndVirtual_SameProRataRate() public {
        _electAt(1);
        uint256 natBid = 50e18;
        uint256 bidId = _nativeBid(1, natBid);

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

        // --- ... and the collateral is split in the same proportion as the CDT.
        assertApproxEqAbs(
            f.collateral, (sold * f.filled) / want, 1, "virtual collateral is its pro-rata share"
        );

        // --- The native bid's own claim came through the UNCHANGED P/S path.
        assertApproxEqAbs(q.pendingCollateral(WETH, bidId), nativeColl, 2, "native bid accrues via P/S");

        // --- HP-51: the CDT was pulled at FILL time out of the pot, not escrowed.
        assertEq(cdt.balanceOf(address(tr)), potBefore - f.filled, "pot drew exactly the filled amount");
        assertEq(cdt.totalSupply(), supplyBefore - want, "ALL consumed CDT burned (native + virtual)");
        assertEq(cdt.balanceOf(address(q)), natBid - expectNative, "queue holds only the un-consumed escrow");

        // --- F2: the aggregate position's winnings went to the ONE beneficiary.
        assertEq(weth.balanceOf(SINK), f.collateral, "virtual winnings routed to the recycle sink");
    }

    // =================================================================
    // 2. HP-47 junior-first draw ordering.
    // =================================================================

    function test_JuniorFirstDrawOrdering() public {
        _electAt(1);
        // No native bid: the whole (clamped) virtual depth is consumed.
        assertEq(q.totalBidSupply(WETH), USABLE, "virtual-only supply");

        vm.recordLogs();
        (, uint256 received) = _walk(USABLE, USABLE);
        (VFill memory f,) = _readVirtualFill();

        assertEq(received, USABLE, "the whole pot-clamped depth filled");
        assertEq(f.juniorDraw, JR, "junior tranche drained FIRST, up to its total_staked");
        assertEq(f.seniorDraw, USABLE - JR, "senior only covers the remainder");
        assertEq(f.juniorDraw + f.seniorDraw, f.filled, "the draw exactly funds the fill");
    }

    // =================================================================
    // 3. Never-overstate: the queue believes at most escrowed + pot×80%,
    //    and a drained pot deflates the fill (partial, never phantom).
    // =================================================================

    function test_NeverOverstate_DepthIsClampedToPotTimes80() public {
        _electAt(1);
        // 70 CDT elected, but only 56 is believable.
        assertEq(registry.seedDepthOf(WETH, 1), POT, "notional election is the full 70");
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
    }

    // =================================================================
    // 4. The premium is the DEPOSITOR's election — there is no engine-side
    //    schedule anywhere. Electing at tier 3 puts the virtual bid BEHIND a
    //    cheaper native bid in the queue's own lowest-premium-first walk.
    // =================================================================

    function test_ElectedPremiumIsTheSlot_LowestPremiumFirst() public {
        _electAt(3); // depositors chose the EXPENSIVE slot
        _nativeBid(1, 20e18); // a cheaper native bid

        assertEq(q.virtualDepthAt(WETH, 1), 0, "nothing virtual at premium 1");
        assertEq(q.virtualDepthAt(WETH, 3), USABLE, "the elected tier IS the LQ premium slot");

        // Consume only 20 — the cheaper native slot absorbs all of it and the
        // virtual bid at premium 3 is untouched.
        vm.recordLogs();
        (, uint256 received) = _walk(20e18, 20e18);
        (, uint256 n) = _readVirtualFill();
        assertEq(received, 20e18, "consumed the cheap slot");
        assertEq(n, 0, "the premium-3 virtual bid was NOT reached");

        // Now consume past it: the virtual bid fills at premium 3, not at some
        // engine-chosen tier.
        vm.recordLogs();
        _walk(30e18, 30e18);
        (VFill memory f, uint256 n2) = _readVirtualFill();
        assertEq(n2, 1, "virtual bid reached once the cheap slot is exhausted");
        assertEq(f.premium, 3, "filled at the ELECTED premium slot");
    }

    // =================================================================
    // 5. Debt actually decreases: the burn is backed by a real debt decrement.
    //    LiqQueue.amountReceived → LiquidationEngine.totalRepaid →
    //    _lastResult.debtRepaid, which Cdp LIFO-drains in
    //    `_applyPartialLiquidation` (contracts/Cdp.sol:2221-2240).
    // =================================================================

    function test_DebtDecrement_BacksTheBurn_ThroughTheRealCascade() public {
        _electAt(1);
        _nativeBid(1, 20e18);

        // Position: debt 100 (CDT @ 1), 100 WETH @ 1 ⇒ LTV 1.5 ⇒ seize-all,
        // repayTarget == 100. The engine runs in accounting-only fee mode, so we
        // pre-fund the queue with the collateral its STEP 2 balance check wants.
        view_.setDebt(100e18, 1e18, 0);
        bytes32[] memory ds = new bytes32[](1);
        uint256[] memory as_ = new uint256[](1);
        uint256[] memory rs = new uint256[](1);
        uint256[] memory ps = new uint256[](1);
        ds[0] = WETH;
        as_[0] = 100e18;
        rs[0] = 1e18;
        ps[0] = 1e18;
        view_.setCollateral(ds, as_, rs, ps, 5e17, 5e17, 1e17, 15e17, false);
        view_.setSellWall(0);
        _fundQueueCollateral(100e18);

        uint256 potBefore = cdt.balanceOf(address(tr));
        uint256 supplyBefore = cdt.totalSupply();

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);
        (VFill memory f,) = _readVirtualFill();

        (,, uint256 debtRepaid,,,,) = engine.lastLiquidationResult();

        // Escrowed 20 + virtual 56 = 76 believed; repayTarget 100 ⇒ all consumed.
        assertEq(debtRepaid, 20e18 + USABLE, "debt repaid = escrowed bid + virtual fill");
        assertEq(f.filled, USABLE, "the virtual leg carried its share of the repayment");

        // THE PROOF: the burn equals the debt decrement, and the virtual part of
        // that burn is CDT that physically left the transmuter pot.
        assertEq(cdt.totalSupply(), supplyBefore - debtRepaid, "burn == debt decrement, exactly");
        assertEq(cdt.balanceOf(address(tr)), potBefore - f.filled, "the virtual burn came out of the pot");
        assertEq(cdt.balanceOf(address(q)), 0, "queue holds no un-burned CDT");
        assertLe(debtRepaid, 100e18, "never past repayTarget");
    }

    // =================================================================
    // 6. Regression: with the seam UNWIRED the queue is behaviour-identical
    //    to pre-W6 (this is what makes the revert of HP-45 safe).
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
        LiqQueue bare = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg);
        vm.startPrank(OWNER);
        bare.initialize(address(engine));
        cdt.grantRole(cdt.BURNER_ROLE(), address(bare));
        bare.addQueue(WETH, 3, 1_000_000e18, IERC20(address(weth)));
        vm.stopPrank();

        _electAt(1); // elections exist, but this queue is not wired to them

        assertEq(bare.virtualBidSupply(WETH), 0, "unwired: zero virtual depth");
        vm.startPrank(NAT);
        cdt.approve(address(bare), 20e18);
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
    // 7. Auth: only the wired queue may consume the registry / draw the pot.
    // =================================================================

    function test_Auth_OnlyQueueMayConsumeAndDraw() public {
        _electAt(1);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.liquidateVirtual(WETH, 1, 1e18);

        vm.expectRevert(Transmuter.NotLiquidationConsumer.selector);
        tr.drawForLiquidation(WETH, true, 1e18);
    }

    function test_SetLqBackstop_IsSetOnce() public {
        vm.prank(OWNER);
        vm.expectRevert();
        q.setLqBackstop(address(registry), address(tr), SINK);
    }
}
