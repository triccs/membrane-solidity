// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

// Reuse the audited mocks rather than re-declaring them.
import {MockPositionView, MockLiqQueue} from "./LiquidationEngine.t.sol";
import {MockCollateralI} from "./invariants/TransmuterInvariants.t.sol";

/// @title  W6 Stage 3 — transmuter-as-liquidator cascade backstop
/// @notice Integration test of the `LiquidationEngine._step4b_lqProfileBackstop`
///         path against the REAL Transmuter + LqProfileRegistry +
///         TranchePotAdapter (Stage 1/2 contracts). Exercises the required
///         flow: LiqQueue underfills → registry backstop repays the rest
///         (drawing tranche CDT junior-first, burning it) → won collateral is
///         seized out of the position toward the HP-46B recycle sink → the
///         proceeds credit the tranche (share rate rises).
contract W6Stage3BackstopTest is Test {
    LiquidationEngine internal engine;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MockCollateralI internal collateral;
    MockPositionView internal view_;
    MockLiqQueue internal lq;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LIQUIDATOR = address(0x1111);
    address internal constant POS_OWNER = address(0x2222);
    address internal constant ALICE = address(0xA1); // junior depositor
    address internal constant BOB = address(0xB1); // senior depositor
    address internal constant SINK = address(0x5111); // stands in for the Auction

    bytes32 internal constant WETH = bytes32("WETH");
    uint256 internal constant FIVE_PCT = 5e16;
    uint256 internal constant DELAY = 28800;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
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

        engine = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, bytes32("cdt"));
        view_ = new MockPositionView();
        lq = new MockLiqQueue();

        // Engine core wiring (accounting-only fee mode: feeExtractor == 0 ⇒
        // collateral moves are in-memory, matching the LiqQueue accounting path).
        vm.prank(OWNER);
        engine.initialize(
            address(0), // badDebtSink
            address(0), // debtAuction
            address(0), // feeExtractor (accounting-only)
            address(lq), // liqQueue
            address(view_), // positionView
            OWNER, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        vm.prank(OWNER);
        engine.setCdtToken(IERC20(address(cdt)));

        // ---- W6 Stage 3 wiring (mirrors DeployFullSystem._wireLiquidationBackstop) ----
        vm.startPrank(OWNER);
        registry.initialize(address(adapter)); // external-pot (F1) mode
        registry.setLiquidator(address(engine));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(engine));
        engine.setLqBackstop(address(registry), address(tr), SINK);

        // Roles: debt mints; tr burns on absorb; the ENGINE burns the drawn CDT.
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        cdt.grantRole(cdt.BURNER_ROLE(), address(engine));
        vm.stopPrank();

        // Fund + seat the tranches: Alice 30 junior, Bob 40 senior → pot = 70 CDT.
        vm.prank(OWNER);
        cdt.mint(ALICE, 1_000e18);
        vm.prank(OWNER);
        cdt.mint(BOB, 1_000e18);
        _enter(ALICE, true, 30e18);
        _enter(BOB, false, 40e18);

        // Elect virtual bid depth at tier 1 (both fold into the (WETH, tier1)
        // slot): 30 + 40 = 70 depth. Bounded by each user's own tranche stake.
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, 30e18, 1);
        vm.prank(BOB);
        tr.toggleLqBid(WETH, false, 40e18, 1);
    }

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

    function _arrB(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _arrU(uint256 x) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = x;
    }

    /// @notice The headline test: LiqQueue covers only half the target, the
    ///         registry backstop draws the rest from the transmuter pot
    ///         (junior-first), burns it to repay, and seizes the won collateral.
    function test_Backstop_CoversLiqQueueUnderfill() public {
        // Position: debt 100 (CDT@1), 100 WETH @ price 1 ⇒ CDT-value 100, LTV
        // 1.5 ⇒ seize-all ⇒ repayTarget == 100.
        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(_arrB(WETH), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 15e17, false);

        // LiqQueue underfills: repays only 50, seizing 50 collateral.
        lq.setReturn(WETH, 50e18, 50e18);
        view_.setSellWall(0);

        uint256 potBefore = cdt.balanceOf(address(tr));
        uint256 supplyBefore = cdt.totalSupply();
        uint256 juniorStake = _stake(true);
        assertEq(potBefore, 70e18, "pot funded to 70");

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        // Read the ACTUAL consumed off the event: the registry clamps to virtual
        // depth AND floors the per-profile pro-rata (never-overstate ⇒ can land
        // just under the ask), so every downstream figure is derived from it.
        (uint256 tier, uint256 consumed, uint256 juniorDraw, uint256 seniorDraw, uint256 wonColl, address sink) =
            _readRecycled();

        // The backstop covered essentially all of the LiqQueue's 50 shortfall
        // (only the registry's floor-rounding sits between 49 and 50).
        assertEq(tier, 1, "cheapest tier consumed first");
        assertGe(consumed, 49e18, "backstop covered ~all of the 50 shortfall");
        assertLe(consumed, 50e18, "backstop never over-consumes the remaining target");

        // --- Junior-first split (HP-47): junior up to its stake, senior the rest.
        uint256 expectJunior = consumed <= juniorStake ? consumed : juniorStake;
        assertEq(juniorDraw, expectJunior, "junior tranche drawn first");
        assertEq(seniorDraw, consumed - expectJunior, "senior drawn for the remainder");
        assertEq(sink, SINK, "won collateral routed to the recycle sink");

        // --- Repayment: queue 50 + backstop consumed. ---
        (,, uint256 debtRepaid,,,,) = engine.lastLiquidationResult();
        assertEq(debtRepaid, 50e18 + consumed, "totalRepaid == queue(50) + backstop(consumed)");
        assertLe(debtRepaid, 100e18, "never past repayTarget");

        // --- Draw: `consumed` CDT left the transmuter pot. ---
        assertEq(cdt.balanceOf(address(tr)), potBefore - consumed, "pot drew exactly `consumed`");
        // --- Burn: the drawn CDT that repaid debt is burned. ---
        assertEq(cdt.totalSupply(), supplyBefore - consumed, "drawn CDT burned on repay");
        assertEq(cdt.balanceOf(address(engine)), 0, "engine burned everything it drew");

        // --- Won collateral is bounded: at least the CDT fronted (`consumed`),
        //     at most consumed*(1 + tier-1 premium 1%). The upper bound can be
        //     unreached when the position's remaining collateral is scarcer than
        //     the premium claim (pro-protocol floor + cap — the tranche can't win
        //     more collateral than the position holds).
        assertGe(wonColl, consumed, "won collateral covers at least the CDT fronted");
        assertLe(wonColl, consumed + consumed / 100 + 1, "won collateral <= consumed*(1+premium)");
    }

    function _stake(bool junior) internal view returns (uint256 stake) {
        (, stake) = tr.trancheStates(WETH, junior);
    }

    function _readRecycled()
        internal
        returns (uint256 tier, uint256 consumed, uint256 juniorDraw, uint256 seniorDraw, uint256 wonColl, address sink)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic =
            keccak256("LqBackstopRecycled(uint256,bytes32,uint256,uint256,uint256,uint256,uint256,address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != topic) continue;
            // topics: [sig, positionId, asset]; data: tier, consumed, juniorDraw, seniorDraw, wonColl, sink
            return abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, address));
        }
        revert("LqBackstopRecycled must fire");
    }


    /// @notice Closes the HP-46B loop: the auction proceeds returning via
    ///         addRevenue (junior-first) raise the tranche share rate — the
    ///         backstop is net-positive to the tranche once recycled.
    function test_Backstop_RecycleProceedsRaiseShareRate() public {
        uint256 rateJrBefore = _rate(true);

        // Simulate the auction settling: proceeds (draw + 1% premium) return to
        // the junior tranche the draw hit first.
        uint256 proceeds = 30e18 + (30e18 * 1e16) / 1e18; // 30.3
        vm.prank(OWNER);
        cdt.mint(SINK, proceeds);
        vm.startPrank(SINK);
        cdt.approve(address(tr), proceeds);
        tr.addRevenue(WETH, true, proceeds);
        vm.stopPrank();

        assertGe(_rate(true), rateJrBefore, "recycle proceeds never lower the junior rate");
        assertGt(_rate(true), rateJrBefore, "premium-bearing proceeds raise the junior rate");
    }

    function _rate(bool junior) internal view returns (uint256) {
        (uint256 vts, uint256 stake) = tr.trancheStates(WETH, junior);
        return vts == 0 ? 0 : (stake * 1e18) / vts;
    }

    /// @notice Regression: with the backstop UNWIRED, `_step4b` is a pure no-op
    ///         and the underfill flows straight to the (absent) sell wall / bad
    ///         debt — i.e. the frozen cascade is behaviour-identical to pre-W6.
    function test_Backstop_UnwiredIsNoOp() public {
        LiquidationEngine bare = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, bytes32("cdt"));
        vm.prank(OWNER);
        bare.initialize(address(0), address(0), address(0), address(lq), address(view_), OWNER, address(0));

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(_arrB(WETH), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 15e17, false);
        lq.setReturn(WETH, 50e18, 50e18);
        view_.setSellWall(0);

        vm.prank(LIQUIDATOR);
        bare.liquidate(1, POS_OWNER);

        (,, uint256 debtRepaid,,,,) = bare.lastLiquidationResult();
        assertEq(debtRepaid, 50e18, "unwired: only the LiqQueue repays; no backstop");
    }
}
