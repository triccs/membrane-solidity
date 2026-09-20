// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

import {MockCollateralI} from "./invariants/TransmuterInvariants.t.sol";

/// @title  HP-50 — SHARED-PRINCIPAL CROSS-ASSET LQ BIDDING
/// @notice OWNER RULING (2026-07-22):
///           "Decouple to realize [HP-50], and then extensively test. And I want
///            it for direct depositors too. It shouldn't be much harder as the
///            LQ contract simply becomes the escrow."
///
///         WHAT HP-50 MEANS. ONE principal is committed IN FULL to EVERY leg it
///         elects — NOT split across them. A principal `P` elected on
///         `(WETH,t1)`, `(WBTC,t2)`, `(ATOM,t1)` makes each of those three slots
///         see depth `P`. When a liquidation on WETH consumes `X`, the principal
///         becomes `P-X` and the OTHER TWO legs must IMMEDIATELY see `P-X`. That
///         eager cross-leg depletion is the entire point, and the safety
///         property is:
///
///             Σ(fills across ALL legs of a principal)  <=  that principal
///
///         TWO CAPITAL SOURCES, IDENTICAL PRINCIPAL ACCOUNTING, DIFFERENT ESCROW
///         LOCATION (HP-53):
///           * VIRT — a Transmuter tranche position. `toggleLqBid` now takes the
///             TRANCHE asset and the QUEUE asset separately, so a WETH-tranche
///             stake can back WBTC liquidations.
///           * PHY  — CDT deposited straight into the LiqQueue, which IS the
///             escrow. `depositForBidding` / `electLeg` / `retractLeg` /
///             `withdrawBiddingPrincipal`.
contract Hp50SharedPrincipalTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken internal wethTok;
    MembraneToken internal wbtcTok;
    MembraneToken internal atomTok;
    MockCollateralI internal collateral;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE11);
    address internal constant POS_OWNER = address(0x2222);

    address internal constant ALICE = address(0xA1); // transmuter depositor
    address internal constant BOB = address(0xB1); // transmuter depositor
    address internal constant DIRECT = address(0xD1); // direct (PHY) depositor
    address internal constant DIRECT2 = address(0xD2);
    address internal constant NAT = address(0xC1); // ordinary escrowed bidder

    bytes32 internal constant WETH = bytes32("WETH");
    bytes32 internal constant WBTC = bytes32("WBTC");
    bytes32 internal constant ATOM = bytes32("ATOM");

    // =================================================================
    // Setup
    // =================================================================

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        wethTok = new MembraneToken("WETH", "WETH", OWNER);
        wbtcTok = new MembraneToken("WBTC", "WBTC", OWNER);
        atomTok = new MembraneToken("ATOM", "ATOM", OWNER);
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
        q.initialize(ENGINE);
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
        wethTok.grantRole(wethTok.MINTER_ROLE(), OWNER);
        wbtcTok.grantRole(wbtcTok.MINTER_ROLE(), OWNER);
        atomTok.grantRole(atomTok.MINTER_ROLE(), OWNER);

        q.addQueue(WETH, 3, 1_000_000e18, IERC20(address(wethTok)));
        q.addQueue(WBTC, 3, 1_000_000e18, IERC20(address(wbtcTok)));
        q.addQueue(ATOM, 3, 1_000_000e18, IERC20(address(atomTok)));

        cdt.mint(ALICE, 10_000e18);
        cdt.mint(BOB, 10_000e18);
        cdt.mint(DIRECT, 10_000e18);
        cdt.mint(DIRECT2, 10_000e18);
        cdt.mint(NAT, 10_000e18);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _enter(address u, bytes32 asset, bool junior, uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        tr.enterVault(u, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function _deposit(address u, uint256 amount) internal {
        vm.startPrank(u);
        cdt.approve(address(esc), amount);
        q.depositForBidding(amount);
        vm.stopPrank();
    }

    function _elect(address u, bytes32 asset, uint256 tier, uint256 amount) internal {
        vm.prank(u);
        q.electLeg(asset, tier, amount);
    }

    /// @dev Fatten the HP-51 pot with UNELECTED tranche stake so `pot x 80%` is
    ///      not the binding constraint (that clamp has its own tests).
    function _fatPot() internal {
        _enter(BOB, WBTC, false, 500e18);
    }

    /// @dev The bid id of a principal's bid at `slotIdx`. Real premiums live in
    ///      the queue's own slots; the two shadow bases (`VIRTUAL_SLOT_BASE` /
    ///      `PHY_SLOT_BASE`) address the HP-50 LEG BOOK, which lives in
    ///      `LqProfileRegistry` since the 2026-07-25 move.
    function _legBidId(bytes32 asset, uint256 slotIdx, address u) internal view returns (uint256) {
        if (slotIdx < q.VIRTUAL_SLOT_BASE()) {
            (,,,,, uint256 nq,) = q.getSlot(asset, slotIdx);
            for (uint256 i = 0; i < nq; ++i) {
                LiqQueue.Bid memory b = q.getActiveBid(asset, slotIdx, i);
                if (b.user == u) return b.id;
            }
            return 0;
        }
        bool phy = slotIdx >= q.PHY_SLOT_BASE();
        uint256 premium = slotIdx - (phy ? q.PHY_SLOT_BASE() : q.VIRTUAL_SLOT_BASE());
        uint256 n = registry.legBidCount(asset, premium, phy);
        for (uint256 i = 0; i < n; ++i) {
            (address user, uint256 id,,,,) = registry.legBidAt(asset, premium, phy, i);
            if (user == u) return id;
        }
        return 0;
    }

    /// @dev Claim BOTH the drained aggregate and any still-open bid record.
    function _claimAll(address u, bytes32 asset, uint256 base) internal returns (uint256 total) {
        uint256 id = _legBidId(asset, base, u);
        uint256[] memory ids = id == 0 ? new uint256[](0) : new uint256[](1);
        if (id != 0) ids[0] = id;
        vm.prank(u);
        try q.claimLiquidations(asset, ids) returns (uint256 got) {
            total = got;
        } catch {}
    }

    function _collateralToken(bytes32 asset) internal view returns (MembraneToken) {
        if (asset == WETH) return wethTok;
        if (asset == WBTC) return wbtcTok;
        return atomTok;
    }

    function _walk(bytes32 asset, uint256 maxAmount, uint256 sentAmount)
        internal
        returns (uint256 sold, uint256 received)
    {
        vm.prank(OWNER);
        _collateralToken(asset).mint(address(q), sentAmount);
        vm.prank(ENGINE);
        (sold, received) = q.liquidate(asset, maxAmount, sentAmount, POS_OWNER);
    }

    /// @dev PHY leg depth as the queue believes it, for one principal.
    function _phyLeg(address u, bytes32 asset, uint256 tier) internal view returns (uint256) {
        return q.legDepthOf(u, bytes32(0), false, true, asset, tier);
    }

    /// @dev VIRT leg depth as the queue believes it, for one (tranche, junior).
    function _virtLeg(address u, bytes32 trancheAsset, bool junior, bytes32 asset, uint256 tier)
        internal
        view
        returns (uint256)
    {
        return q.legDepthOf(u, trancheAsset, junior, false, asset, tier);
    }

    function _slotTotal(bytes32 asset, uint256 premium) internal view returns (uint256 t) {
        (t,,,,,,) = q.getSlot(asset, premium);
    }

    // =================================================================
    // 1. CROSS-LEG DEPLETION — the HP-50 core
    // =================================================================

    /// @notice One principal, THREE legs across THREE assets. Every leg sees the
    ///         FULL principal. A fill on leg A shrinks the believed depth on B
    ///         and C by EXACTLY the consumed amount, and repeats until the
    ///         principal is exhausted.
    function test_CrossLegDepletion_FillOnOneLegShrinksEveryOtherLeg() public {
        uint256 P = 90e18;
        _deposit(DIRECT, P);
        _elect(DIRECT, WETH, 1, P);
        _elect(DIRECT, WBTC, 2, P);
        _elect(DIRECT, ATOM, 1, P);

        // HP-50: the principal is committed IN FULL to each leg — not split.
        assertEq(_phyLeg(DIRECT, WETH, 1), P, "leg A sees the FULL principal");
        assertEq(_phyLeg(DIRECT, WBTC, 2), P, "leg B sees the FULL principal");
        assertEq(_phyLeg(DIRECT, ATOM, 1), P, "leg C sees the FULL principal");
        assertEq(q.biddingPrincipal(DIRECT), P, "principal escrowed once");
        assertEq(q.biddingEscrowTotal(), P, "and counted once");

        // --- Fill 30 on leg A (WETH tier 1).
        (, uint256 got1) = _walk(WETH, 30e18, 30e18);
        assertEq(got1, 30e18, "leg A filled");

        assertEq(_phyLeg(DIRECT, WETH, 1), P - 30e18, "filled leg shrank");
        assertEq(_phyLeg(DIRECT, WBTC, 2), P - 30e18, "EAGER: leg B shrank by the SAME amount");
        assertEq(_phyLeg(DIRECT, ATOM, 1), P - 30e18, "EAGER: leg C shrank by the SAME amount");
        assertEq(q.biddingPrincipal(DIRECT), P - 30e18, "principal shrank once");

        // --- Fill 25 on leg B (WBTC tier 2).
        (, uint256 got2) = _walk(WBTC, 25e18, 25e18);
        assertEq(got2, 25e18, "leg B filled");
        assertEq(_phyLeg(DIRECT, WETH, 1), P - 55e18, "leg A shrank from B's fill");
        assertEq(_phyLeg(DIRECT, WBTC, 2), P - 55e18, "leg B shrank");
        assertEq(_phyLeg(DIRECT, ATOM, 1), P - 55e18, "leg C shrank from B's fill");

        // --- Drain the rest on leg C (ATOM tier 1).
        (, uint256 got3) = _walk(ATOM, 1_000e18, 1_000e18);
        assertEq(got3, P - 55e18, "leg C delivers exactly what is left, no more");

        assertEq(q.biddingPrincipal(DIRECT), 0, "principal exhausted");
        assertEq(_phyLeg(DIRECT, WETH, 1), 0, "every leg is empty");
        assertEq(_phyLeg(DIRECT, WBTC, 2), 0);
        assertEq(_phyLeg(DIRECT, ATOM, 1), 0);
        assertEq(got1 + got2 + got3, P, "SIGMA fills == the principal, never more");
        assertEq(q.biddingEscrowTotal(), 0, "escrow ledger drained in lockstep");
    }

    /// @notice NO DOUBLE-SPEND. Elect the SAME principal on N legs and then ask
    ///         every one of them for far more than the principal. `Σ fills` can
    ///         never exceed `P`.
    function test_NoDoubleSpend_SumOfFillsNeverExceedsThePrincipal() public {
        uint256 P = 40e18;
        _deposit(DIRECT, P);
        _elect(DIRECT, WETH, 1, P);
        _elect(DIRECT, WBTC, 1, P);
        _elect(DIRECT, ATOM, 1, P);

        uint256 total;
        // Each walk asks for the FULL principal on a different asset.
        for (uint256 round = 0; round < 3; ++round) {
            (, uint256 r1) = _walk(WETH, P, P);
            (, uint256 r2) = _walk(WBTC, P, P);
            (, uint256 r3) = _walk(ATOM, P, P);
            total += r1 + r2 + r3;
            assertLe(total, P, "SIGMA fills across ALL legs never exceeds the principal");
        }
        assertEq(total, P, "and it converges to exactly the principal");
        assertEq(q.biddingPrincipal(DIRECT), 0, "principal fully spent, exactly once");
        assertEq(cdt.balanceOf(address(q)), 0, "no CDT left over, none conjured");
        assertEq(cdt.balanceOf(address(esc)), 0, "nor in the escrow that custodies for it");
        esc.assertBacked();
    }

    /// @notice A leg may never be elected above the shared principal.
    function test_ElectLeg_BoundIsPerLeg_NotSummed() public {
        _deposit(DIRECT, 50e18);
        _elect(DIRECT, WETH, 1, 50e18);
        // The SAME principal on a second leg at FULL size — allowed (HP-50).
        _elect(DIRECT, WBTC, 1, 50e18);
        assertEq(_phyLeg(DIRECT, WETH, 1), 50e18);
        assertEq(_phyLeg(DIRECT, WBTC, 1), 50e18);

        // ONE leg above the principal — rejected.
        vm.prank(DIRECT);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.LegExceedsPrincipal.selector, uint256(51e18), uint256(50e18)));
        q.electLeg(ATOM, 1, 51e18);
    }

    /// @notice The eager cross-leg walk is bounded: a principal may hold at most
    ///         `MAX_LEGS_PER_PRINCIPAL` legs.
    function test_LegCap_IsEnforced() public {
        _deposit(DIRECT, 100e18);
        uint256 cap = q.MAX_LEGS_PER_PRINCIPAL();
        bytes32[3] memory assets = [WETH, WBTC, ATOM];
        uint256 seated;
        for (uint256 t = 0; t <= 3 && seated < cap; ++t) {
            for (uint256 i = 0; i < 3 && seated < cap; ++i) {
                _elect(DIRECT, assets[i], t, 10e18);
                seated++;
            }
        }
        assertEq(seated, cap, "filled the cap");
        // One more DISTINCT slot must be refused.
        vm.prank(DIRECT);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.TooManyLegs.selector, cap));
        q.electLeg(WETH, 3, 10e18);
    }

    // =================================================================
    // 2. DIRECT-DEPOSITOR PATH — THE LQ IS THE ESCROW
    // =================================================================

    /// @notice deposit -> elect several legs -> fill -> the DEPOSITOR claims the
    ///         collateral through the ordinary `claimLiquidations` path.
    function test_DirectPath_DepositElectFillClaim() public {
        _deposit(DIRECT, 60e18);
        _elect(DIRECT, WETH, 1, 60e18);
        _elect(DIRECT, WBTC, 2, 60e18);

        assertEq(cdt.balanceOf(address(q)), 0, "N4: the QUEUE never custodies");
        assertEq(cdt.balanceOf(address(esc)), 60e18, "the LiquidationEscrow IS the escrow");
        assertEq(esc.biddingEscrowTotal(), 60e18, "on the PHY ledger, not the ordinary one");
        assertEq(esc.ordinaryEscrowTotal(), 0, "the two ledgers stayed disjoint");
        esc.assertBacked();

        (uint256 sold, uint256 received) = _walk(WETH, 60e18, 12e18);
        assertEq(received, 60e18, "the whole leg filled from escrow");
        assertEq(sold, 12e18, "all the collateral was allocated");
        assertEq(cdt.balanceOf(address(esc)), 0, "the escrow was spent and BURNED with the rest");
        assertEq(esc.biddingEscrowTotal(), 0, "and its ledger drained in lockstep");
        esc.assertBacked();

        uint256[] memory none = new uint256[](0);
        vm.prank(DIRECT);
        uint256 claimed = q.claimLiquidations(WETH, none);
        assertEq(claimed, 12e18, "the DEPOSITOR gets the collateral");
        assertEq(wethTok.balanceOf(DIRECT), 12e18, "paid out to the depositor's own address");
    }

    /// @notice `withdrawBiddingPrincipal` must reduce believed depth on EVERY
    ///         active leg BEFORE the CDT leaves — never leave a leg believing
    ///         withdrawn capital.
    function test_Withdraw_ShrinksEveryLegBeforeTheCdtMoves() public {
        _deposit(DIRECT, 100e18);
        _elect(DIRECT, WETH, 1, 100e18);
        _elect(DIRECT, WBTC, 1, 100e18);
        _elect(DIRECT, ATOM, 1, 80e18);

        uint256 balBefore = cdt.balanceOf(DIRECT);
        vm.prank(DIRECT);
        q.withdrawBiddingPrincipal(40e18);

        assertEq(cdt.balanceOf(DIRECT) - balBefore, 40e18, "capital returned");
        assertEq(q.biddingPrincipal(DIRECT), 60e18, "principal reduced");
        assertEq(_phyLeg(DIRECT, WETH, 1), 60e18, "leg A no longer believes the withdrawn capital");
        assertEq(_phyLeg(DIRECT, WBTC, 1), 60e18, "leg B likewise");
        assertEq(_phyLeg(DIRECT, ATOM, 1), 40e18, "leg C likewise (saturating)");
        // No leg may exceed the remaining principal.
        assertLe(_phyLeg(DIRECT, WETH, 1), q.biddingPrincipal(DIRECT));
        assertLe(_phyLeg(DIRECT, WBTC, 1), q.biddingPrincipal(DIRECT));
        assertLe(_phyLeg(DIRECT, ATOM, 1), q.biddingPrincipal(DIRECT));

        // Over-withdrawal is refused.
        vm.prank(DIRECT);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.LegExceedsPrincipal.selector, uint256(61e18), uint256(60e18)));
        q.withdrawBiddingPrincipal(61e18);
    }

    /// @notice `retractLeg` removes depth from ONE leg only; the principal stays
    ///         escrowed and keeps backing the others.
    function test_RetractLeg_TouchesOneLegOnly() public {
        _deposit(DIRECT, 50e18);
        _elect(DIRECT, WETH, 1, 50e18);
        _elect(DIRECT, WBTC, 1, 50e18);

        vm.prank(DIRECT);
        uint256 out = q.retractLeg(WETH, 1, 20e18);
        assertEq(out, 20e18);
        assertEq(_phyLeg(DIRECT, WETH, 1), 30e18, "only this leg shrank");
        assertEq(_phyLeg(DIRECT, WBTC, 1), 50e18, "the other leg is untouched");
        assertEq(q.biddingPrincipal(DIRECT), 50e18, "principal untouched");
    }

    /// @notice THE TWO CDT LEDGERS ARE DISJOINT. `submitBid` escrow and
    ///         bidding-principal escrow never overlap, and consuming one never
    ///         moves the other.
    function test_BiddingPrincipal_IsDisjointFromSubmitBidEscrow() public {
        // Ordinary escrowed bid at tier 1.
        vm.startPrank(NAT);
        cdt.approve(address(esc), 70e18);
        q.submitBid(WETH, 1, 70e18, address(0));
        vm.stopPrank();

        _deposit(DIRECT, 30e18);
        _elect(DIRECT, WETH, 1, 30e18);

        assertEq(q.escrowedBidSupply(WETH), 70e18, "submitBid ledger");
        assertEq(q.biddingEscrowTotal(), 30e18, "bidding-principal ledger");
        assertEq(esc.ordinaryEscrowTotal(), 70e18, "the escrow mirrors the submitBid ledger");
        assertEq(esc.biddingEscrowTotal(), 30e18, "the escrow mirrors the PHY ledger");
        assertEq(cdt.balanceOf(address(q)), 0, "N4: the QUEUE holds neither");
        assertEq(cdt.balanceOf(address(esc)), 100e18, "and the balance covers BOTH, exactly once");
        assertGe(cdt.balanceOf(address(esc)), esc.ordinaryEscrowTotal() + esc.biddingEscrowTotal());
        esc.assertBacked();

        // Consume only part of the slot; both ledgers must move proportionally
        // and independently.
        _walk(WETH, 50e18, 10e18);
        assertEq(
            cdt.balanceOf(address(esc)),
            esc.ordinaryEscrowTotal() + esc.biddingEscrowTotal(),
            "the two ledgers still exactly account for the balance"
        );
        assertEq(esc.ordinaryEscrowTotal(), q.escrowedBidSupply(WETH), "custody ledger == queue accounting");
        assertEq(esc.biddingEscrowTotal(), q.biddingEscrowTotal(), "custody ledger == queue accounting");
        esc.assertBacked();
    }

    // =================================================================
    // 3. TRANSMUTER PATH — QUEUE ASSET DECOUPLED FROM TRANCHE ASSET
    // =================================================================

    /// @notice A WETH-tranche stake backs a WBTC-queue bid. The fill decrements
    ///         the WETH tranche ledger (C6 intact) and pays the depositor WBTC.
    function test_TransmuterPath_WethTrancheStakeBacksWbtcQueueBid() public {
        _enter(ALICE, WETH, true, 100e18);
        uint256 sharesBefore = tr.userTranches(ALICE, WETH, true);

        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, WBTC, 1, 60e18);

        // The bid is in the WBTC queue, but the escrow is the WETH tranche.
        assertEq(_virtLeg(ALICE, WETH, true, WBTC, 1), 60e18, "leg seated in the WBTC queue");
        assertEq(registry.beliefOf(WBTC, 1), 60e18, "registry depth is on the WBTC slot");
        assertEq(registry.beliefOf(WETH, 1), 0, "nothing was seeded on the WETH slot");
        assertEq(tr.userTranches(ALICE, WETH, true), sharesBefore, "stake not moved before a fill");

        (uint256 sold, uint256 received) = _walk(WBTC, 40e18, 8e18);
        assertEq(received, 40e18, "WBTC queue consumed 40 CDT");
        assertEq(sold, 8e18, "collateral fully allocated");

        // C6: the CDT came OFF THE WETH TRANCHE LEDGER, not out of thin air.
        assertLt(tr.userTranches(ALICE, WETH, true), sharesBefore, "the WETH tranche ledger was decremented");
        assertApproxEqAbs(tr.userStakeCdt(ALICE, WETH, true), 60e18, 1, "stake shrank by exactly the drawn CDT");
        assertGe(cdt.balanceOf(address(tr)), tr.seniorRefillEscrow(), "C6: escrow still backed");

        // The DEPOSITOR is paid in WBTC collateral.
        uint256 claimed = _claimAll(ALICE, WBTC, q.VIRTUAL_SLOT_BASE() + 1);
        assertEq(claimed, 8e18, "depositor claims the WBTC collateral");
        assertEq(wbtcTok.balanceOf(ALICE), 8e18);
    }

    /// @notice ONE tranche stake, THREE queue legs across THREE assets: a fill on
    ///         any one of them eagerly shrinks the other two.
    function test_TransmuterPath_CrossLegDepletionAcrossThreeQueues() public {
        _enter(ALICE, WETH, true, 100e18);
        uint256 P = tr.userStakeCdt(ALICE, WETH, true);

        vm.startPrank(ALICE);
        tr.toggleLqBid(WETH, true, WETH, 1, P);
        tr.toggleLqBid(WETH, true, WBTC, 2, P);
        tr.toggleLqBid(WETH, true, ATOM, 1, P);
        vm.stopPrank();

        assertEq(_virtLeg(ALICE, WETH, true, WETH, 1), P, "leg A: full principal");
        assertEq(_virtLeg(ALICE, WETH, true, WBTC, 2), P, "leg B: full principal");
        assertEq(_virtLeg(ALICE, WETH, true, ATOM, 1), P, "leg C: full principal");

        (, uint256 got) = _walk(WBTC, 30e18, 6e18);
        assertEq(got, 30e18, "leg B filled");

        assertEq(_virtLeg(ALICE, WETH, true, WETH, 1), P - 30e18, "EAGER: leg A shrank");
        assertEq(_virtLeg(ALICE, WETH, true, WBTC, 2), P - 30e18, "filled leg shrank");
        assertEq(_virtLeg(ALICE, WETH, true, ATOM, 1), P - 30e18, "EAGER: leg C shrank");
        // The registry's per-slot belief moved in lockstep on the OTHER slots.
        assertEq(registry.beliefOf(WETH, 1), P - 30e18, "registry patched leg A's slot");
        assertEq(registry.beliefOf(ATOM, 1), P - 30e18, "registry patched leg C's slot");
    }

    // =================================================================
    // 4. THE MIXED SLOT — three capital sources, ONE pro-rata rate
    // =================================================================

    /// @notice An ordinary escrowed bid, a PHY profile leg and a VIRT profile leg
    ///         at the SAME premium all receive the SAME pro-rata rate and
    ///         proportional collateral. No priority, no junior/senior ordering.
    function test_MixedSlot_AllThreeSourcesGetTheSameProRataRate() public {
        // 1) escrowed
        vm.startPrank(NAT);
        cdt.approve(address(esc), 30e18);
        q.submitBid(ATOM, 1, 30e18, address(0));
        vm.stopPrank();
        // 2) PHY
        _deposit(DIRECT, 30e18);
        _elect(DIRECT, ATOM, 1, 30e18);
        // 3) VIRT
        _fatPot();
        _enter(ALICE, WETH, true, 30e18);
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, ATOM, 1, 30e18);

        assertEq(q.escrowedBidSupply(ATOM), 30e18);
        assertEq(q.physicalBidSupply(ATOM), 30e18);
        assertEq(q.virtualDepthAt(ATOM, 1), 30e18);

        // Consume the whole slot against 90 collateral => rate is 1:1.
        (uint256 sold, uint256 received) = _walk(ATOM, 90e18, 90e18);
        assertEq(received, 90e18, "all three legs consumed");
        assertEq(sold, 90e18, "all collateral allocated");

        uint256 natColl = _claimAll(NAT, ATOM, 1);
        uint256 phyColl = _claimAll(DIRECT, ATOM, q.PHY_SLOT_BASE() + 1);
        uint256 virtColl = _claimAll(ALICE, ATOM, q.VIRTUAL_SLOT_BASE() + 1);

        // Each funded 30 of the 90 CDT, so each earns ~30 of the 90 collateral.
        assertApproxEqAbs(natColl, 30e18, 3, "escrowed bidder's share");
        assertApproxEqAbs(phyColl, 30e18, 3, "direct depositor's share");
        assertApproxEqAbs(virtColl, 30e18, 3, "transmuter depositor's share");
        // SAME RATE: cross-multiplied equality within floor-division dust.
        assertApproxEqAbs(natColl, phyColl, 3, "escrowed and PHY got the same rate");
        assertApproxEqAbs(natColl, virtColl, 3, "escrowed and VIRT got the same rate");
    }

    /// @notice Partial consumption of a mixed slot still splits pro-rata by depth
    ///         (no source is served first).
    function test_MixedSlot_PartialConsumptionIsProRataByDepth() public {
        vm.startPrank(NAT);
        cdt.approve(address(esc), 40e18);
        q.submitBid(ATOM, 1, 40e18, address(0));
        vm.stopPrank();
        _deposit(DIRECT, 40e18);
        _elect(DIRECT, ATOM, 1, 40e18);
        _fatPot();
        _enter(ALICE, WETH, true, 40e18);
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, ATOM, 1, 40e18);

        uint256 phyBefore = q.biddingPrincipal(DIRECT);
        uint256 escBefore = q.escrowedBidSupply(ATOM);
        uint256 stakeBefore = tr.userStakeCdt(ALICE, WETH, true);

        // Consume 60 of the 120 available — each source should give ~20.
        (, uint256 received) = _walk(ATOM, 60e18, 60e18);
        assertEq(received, 60e18);

        assertApproxEqAbs(phyBefore - q.biddingPrincipal(DIRECT), 20e18, 2, "PHY gave its pro-rata third");
        assertApproxEqAbs(escBefore - q.escrowedBidSupply(ATOM), 20e18, 2, "escrowed gave its pro-rata third");
        assertApproxEqAbs(stakeBefore - tr.userStakeCdt(ALICE, WETH, true), 20e18, 2, "VIRT gave its pro-rata third");
    }

    // =================================================================
    // 5. DEFLATION PATHS — partial, never phantom
    // =================================================================

    /// @notice A pot drained between advertisement and fill deflates the VIRT leg
    ///         (partial fill), and the PHY leg beside it is unaffected — its CDT
    ///         is escrowed here, not in the pot.
    function test_PotDrained_VirtDeflates_PhyUnaffected() public {
        _enter(ALICE, WETH, true, 100e18);
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, ATOM, 1, 100e18);
        _deposit(DIRECT, 50e18);
        _elect(DIRECT, ATOM, 1, 50e18);

        // Drain the pot so `usableCdt x 80%` collapses.
        vm.prank(address(tr));
        cdt.transfer(address(0xDEAD), 95e18);
        assertLt(registry.potUsable(), 10e18, "pot ceiling collapsed");

        (, uint256 received) = _walk(ATOM, 200e18, 200e18);
        // The PHY leg is fully honoured; the VIRT leg is clamped by the pot.
        assertGe(received, 50e18, "PHY escrow honoured in full");
        assertLe(received, 50e18 + 5e18, "VIRT leg deflated to the live pot ceiling");
        assertEq(q.biddingPrincipal(DIRECT), 0, "PHY principal spent");
    }

    /// @notice An UNWIRED queue is behaviour-identical for the direct-depositor
    ///         path: no registry, no transmuter, PHY still works standalone.
    function test_DirectPath_WorksWithNoTransmuterWiring() public {
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        LiquidationEscrow esc2 = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue q2 = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc2));
        esc2.setQueue(address(q2));
        // The HP-50 leg book (both capital sources) lives in the registry, so a
        // PHY-only queue still needs one — but NO Transmuter, which is what this
        // test is actually about: the direct-depositor path must fill with no
        // transmuter, no pot and no VIRT depth anywhere in sight.
        LqProfileRegistry reg2 = new LqProfileRegistry(OWNER, GOV);
        vm.startPrank(OWNER);
        reg2.initialize(address(0));
        reg2.setLiquidator(address(q2));
        q2.setLqBackstop(address(reg2), address(0));
        q2.initialize(ENGINE);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q2));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc2));
        q2.addQueue(ATOM, 3, 1_000_000e18, IERC20(address(atomTok)));
        vm.stopPrank();

        vm.startPrank(DIRECT);
        cdt.approve(address(esc2), 25e18);
        q2.depositForBidding(25e18);
        q2.electLeg(ATOM, 1, 25e18);
        vm.stopPrank();
        assertEq(q2.physicalBidSupply(ATOM), 25e18, "PHY depth with NO backstop wiring");

        vm.prank(OWNER);
        atomTok.mint(address(q2), 5e18);
        vm.prank(ENGINE);
        (, uint256 received) = q2.liquidate(ATOM, 25e18, 5e18, POS_OWNER);
        assertEq(received, 25e18, "filled from escrow with no registry/transmuter at all");
    }

    /// @notice Two direct depositors in the same slot split pro-rata by depth and
    ///         each claims to their OWN address.
    function test_TwoDirectDepositors_SplitProRata() public {
        _deposit(DIRECT, 30e18);
        _elect(DIRECT, ATOM, 1, 30e18);
        _deposit(DIRECT2, 60e18);
        _elect(DIRECT2, ATOM, 1, 60e18);

        (, uint256 received) = _walk(ATOM, 45e18, 45e18);
        assertEq(received, 45e18);

        assertApproxEqAbs(q.biddingPrincipal(DIRECT), 30e18 - 15e18, 2, "1/3 of the consumption");
        assertApproxEqAbs(q.biddingPrincipal(DIRECT2), 60e18 - 30e18, 2, "2/3 of the consumption");

        uint256 c1 = _claimAll(DIRECT, ATOM, q.PHY_SLOT_BASE() + 1);
        uint256 c2 = _claimAll(DIRECT2, ATOM, q.PHY_SLOT_BASE() + 1);
        assertApproxEqAbs(c1, 15e18, 2, "collateral follows the CDT, per user");
        assertApproxEqAbs(c2, 30e18, 2);
    }

    // =================================================================
    // 6. REGISTRY BEHAVIOURS PRESERVED
    // =================================================================

    /// @notice Combo dedupe and displacement-by-size on the registry surface
    ///         are untouched by the HP-50 rework.
    /// @dev    SCA-L11 (2026-09-19): `registerProfile` is now `onlyLiquidator`,
    ///         so this test pranks as the wired liquidator (`q`) rather than
    ///         calling from the test contract. NOTHING ELSE CHANGED — same
    ///         combos, same principals, same assertions. The gate is about WHO
    ///         may write `slotRegistry`, not about what the dedupe and
    ///         displacement rules do once written, and those rules must keep
    ///         behaving exactly as before for the invariant suite (which drives
    ///         them through its own liquidator-wired handler) to mean anything.
    function test_Registry_ComboDedupeAndDisplacementStillBehave() public {
        bytes32[] memory assets = new bytes32[](1);
        uint256[] memory tiers = new uint256[](1);
        bytes32 X = bytes32(uint256(1));
        assets[0] = X;
        tiers[0] = 1;

        vm.startPrank(address(q)); // the registry's wired `liquidator`
        registry.registerProfile(assets, tiers, 0, 10e18);
        vm.expectRevert(LqProfileRegistry.DuplicateCombo.selector);
        registry.registerProfile(assets, tiers, 0, 20e18);

        // Fill the slot to C, then displace the smallest incumbent.
        bytes32[] memory a2 = new bytes32[](2);
        uint256[] memory t2 = new uint256[](2);
        a2[0] = X;
        t2[0] = 1;
        uint256 C = registry.C();
        for (uint256 i = 1; i < C; ++i) {
            a2[1] = bytes32(uint256(0x1000 + i));
            t2[1] = 1;
            registry.registerProfile(a2, t2, 0, 20e18 + i);
        }
        assertEq(registry.slotRegistryLength(X, 1), C, "slot full at C");
        uint256 beliefBefore = registry.beliefOf(X, 1);

        a2[1] = bytes32(uint256(0x9999));
        registry.registerProfile(a2, t2, 0, 1_000e18);
        vm.stopPrank();
        assertEq(registry.slotRegistryLength(X, 1), C, "still capped at C");
        assertGt(registry.beliefOf(X, 1), beliefBefore, "the bigger newcomer displaced the smallest");
        assertLe(
            registry.beliefOf(X, 1),
            registry.trueContribOf(X, 1),
            "never-overstate still holds after displacement"
        );

        // SCA-L11: the same call from anybody else never reaches the body. The
        // combo is already used, so a pre-gate tree would have answered
        // `DuplicateCombo`; the modifier runs first, so the selector is
        // `NotLiquidator` — which is the proof that AUTH, not an incidental
        // precondition, is what refused.
        vm.prank(ALICE);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.registerProfile(a2, t2, 0, 1_000_000e18);
    }

    /// @notice Only the Transmuter may write VIRT legs; only the queue may adjust
    ///         the registry seed.
    function test_Auth_LegWritesAreGated() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotLqTransmuter.selector, ALICE));
        q.submitVirtualBid(ATOM, 1, 1e18, ALICE, true, WETH);

        vm.prank(ALICE);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.adjustSeed(ATOM, 1, 1e18);
    }
}
