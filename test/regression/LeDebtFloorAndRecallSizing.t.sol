// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CS3MockTransmuter} from "../CS3Fixture.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

import {Collateral} from "../../contracts/Collateral.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";

import {LEPartialHarness} from "../Stream4/PartialLiquidation.t.sol";
import {Stream4LEFixture} from "../Stream4/Stream4LEFixture.t.sol";
import {HonestVenue} from "../Stream4/Stream4Fixture.t.sol";

/// @title  Owner rulings 2026-10-04 — liquidation sizing, END TO END through
///         `Cdp.liquidate`.
///
/// @notice (A) DEBT-FLOOR DUST. "Leaving below minimum is a bug." A liquidation
///         must never leave `0 < remaining debt < dMin`
///         (`dMin = max(liqDebtMinimum, CHUNK_GAS_MULT x stipend)`); if the
///         restore-to-borrow-LTV target would, the liquidation repays ALL of
///         the debt. Master only applies the floor when the formula target is
///         itself BELOW dMin (`LiquidationEngine._getRepayQuantities` floor
///         block), so a target >= dMin that leaves a sub-minimum remainder
///         stands.
///
///         (B) RECALL SIZING. "Master should only attempt to liquidate and
///         therefore recall from LLTV to borrowable LTV." The Step 1.5 venue
///         recall must ask only for what restores the position from its
///         pre-recall LTV to the borrow LTV (max LTV - BORROW_LTV_GAP). A
///         recall repays debt WITHOUT moving collateral, so that amount is
///         `debt - B x collateralValue` (= loan x (L - B) / L). Master asks for
///         the FULL debt (`p.repayTarget = td` in Step 1, walked by Step 1.5).
///
/// @dev    REAL: `Cdp`, `Collateral`, `Debt`, `LiquidationEngine` (feeExtractor
///         = Cdp, so fees are real transfers), `LiqQueue`, `LiquidationEscrow`,
///         `CuratorRegistry`, `CuratorAllocator`, `CuratorVaultFactory`,
///         `CuratorVault`, `DeploymentVaultFactory`, `DeploymentVault4626`.
///         DOUBLES (all outside the repo boundary, same as
///         `test/regression/StableRecallCureKeeperPaid.t.sol`, whose fixture
///         this file copies): the price feed (`RW_Oracle`), `MockExternalVenue`
///         (the external ERC-4626) and `CS3MockTransmuter` (the CV's
///         `drawTracker`).
///
///         Every scenario borrows and liquidates in the SAME block (the
///         fixture's one `skip` happens before any position exists), so no
///         interest accrues and debt figures are exact.
contract LeDebtFloorAndRecallSizingTest is RealWiringFixture {
    // ---- denoms -----------------------------------------------------
    /// @dev No-delay listing (cap 96% > 90% hard cap) ⇒ zero window ⇒ instant
    ///      mode: liquidatable at the line, no timer.
    bytes32 internal constant USDS = bytes32("USDS");

    uint256 internal constant STABLE_LTV = 90e16;
    uint256 internal constant BORROW_LTV = STABLE_LTV - MembraneConstants.BORROW_LTV_GAP; // 87%

    // ---- actors -----------------------------------------------------
    address internal constant KEEPER = address(0x4EE9);
    address internal constant PROTO = address(0x9F0E);
    address internal constant BIDDER = address(0x5555);
    address internal constant SEEDER = address(0x5EED);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);
    address internal constant SELL_WALL = address(0x50AA);
    address internal constant REVDIST_SINK = address(0xDDDD);

    // ---- containment chain ------------------------------------------
    uint256 internal constant DV_SEED = 10_000e18;
    uint256 internal constant FEE_WAD = 1e16; // 1% Transmuter usage fee
    uint256 internal constant CV_TIMELOCK = 1 days;
    bytes32 internal constant IMPL_ID = bytes32("erc4626");

    // ---- organs -----------------------------------------------------
    MembraneToken internal usdsToken;
    LiqQueue internal queue;
    LiquidationEscrow internal esc;

    CS3MockTransmuter internal tm;
    MockExternalVenue internal extVenue;
    DeploymentVaultFactory internal dvFactory;
    DeploymentVault4626 internal dvImpl;
    DeploymentVault4626 internal dvPaired;
    CuratorVaultFactory internal cvFactory;
    CuratorRegistry internal registry;
    CuratorAllocator internal curatorAllocator;
    CuratorVault internal cv;

    /// @dev `CuratorRegistry.initialize` takes this contract as its
    ///      `redemptionEngine`; the listing probe reads `servedAsset()`.
    function servedAsset() external view returns (address) {
        return address(usdc);
    }

    // =================================================================
    // setUp — copied from StableRecallCureKeeperPaid.t.sol (USDS only)
    // =================================================================

    function setUp() public override {
        super.setUp();
        // Stipend leg of the fee and of dMin is basefee-linear; pin it to 0 so
        // dMin == liqDebtMinimum exactly.
        vm.fee(0);

        usdsToken = _listAsset(USDS, "USDS", STABLE_LTV, 0, 96e16, 1e18);
        _wireRealEngine();
        _buildContainmentChain();
    }

    function _listAsset(
        bytes32 denom,
        string memory sym,
        uint256 ltv,
        uint256 window,
        uint256 cap,
        uint256 price
    ) internal returns (MembraneToken token) {
        token = new MembraneToken(sym, sym, OWNER);
        oracle.setPrice(denom, price);

        Collateral.AssetParams memory p;
        p.denom = denom;
        p.temp_ltv = ltv;
        p.max_threshold_to_delay = window;
        p.oracle_source = address(oracle);
        p.enabled = true;
        p.max_ltv_cap = cap;

        vm.startPrank(OWNER);
        collateral.addAssetAtInstantiate(p);
        cdp.registerSupplyCap(denom, type(uint128).max);
        cdp.setAssetToken(denom, address(token));
        token.grantRole(token.MINTER_ROLE(), OWNER);
        token.mint(ALICE, 10_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        token.approve(address(cdp), type(uint256).max);
    }

    function _wireRealEngine() internal {
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(queue));

        vm.startPrank(OWNER);
        queue.initialize(address(engine));
        queue.addQueue(USDS, 3, 1_000_000e18, IERC20(address(usdsToken)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor  <- real fee settlement
            address(queue), // liqQueue
            address(cdp), // positionView
            PROTO, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(USDS, IERC20(address(usdsToken)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, 100_000e18);
        vm.stopPrank();

        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 100_000e18);
        queue.submitBid(USDS, 1, 50_000e18, address(0));
        vm.stopPrank();
    }

    function _buildContainmentChain() internal {
        tm = new CS3MockTransmuter(IERC20(address(usdc)), IERC20(address(cdt)), FEE_WAD);
        extVenue = new MockExternalVenue(IERC20(address(usdc)));
        dvImpl = new DeploymentVault4626();
        cvFactory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        curatorAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));

        dvFactory = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(usdc), address(tm), address(engine), address(cdp), SELL_WALL
        );

        vm.startPrank(OWNER);
        registry.initialize(REVDIST_SINK, address(cvFactory), address(this), address(curatorAllocator));
        dvFactory.registerImplementation(IMPL_ID, address(dvImpl));
        dvFactory.setCuratorRegistry(address(registry));
        cdt.mint(address(tm), 100_000_000e18);
        usdc.mint(SEEDER, DV_SEED);
        usdc.mint(ALICE, 100_000e18);
        cdp.setDeploymentVaultFactory(address(dvFactory));
        vm.stopPrank();

        vm.startPrank(SEEDER);
        usdc.approve(address(dvFactory), type(uint256).max);
        dvPaired = DeploymentVault4626(
            dvFactory.createVault(IMPL_ID, address(usdc), "dvUSD", "dvUSD", abi.encode(address(extVenue)), DV_SEED)
        );
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cv",
            symbol: "cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(tm),
            revenueDistributor: REVDIST_SINK,
            timelock: CV_TIMELOCK,
            bufferTargetWad: 0
        });
        cv = CuratorVault(payable(cvFactory.createCuratorVault(p, bytes32("chain"))));
        registry.list(address(cv));

        vm.startPrank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(cv));
        cv.setCdpContract(address(cdp));
        cv.setCurator(CURATOR);
        cv.setIsAllocator(ALLOC, true);
        vm.stopPrank();

        vm.prank(CURATOR);
        cv.submitCap(address(dvPaired), 1_000_000e18);
        // The ONLY time advance in the fixture, before any position exists.
        skip(CV_TIMELOCK);
        cv.acceptCap(address(dvPaired));
        address[] memory q = new address[](1);
        q[0] = address(dvPaired);
        vm.prank(ALLOC);
        cv.setSupplyQueue(q);
    }

    // =================================================================
    // helpers
    // =================================================================

    function _open(uint256 amount, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(USDS, amount));
        cdp.increaseDebt(pid, USDS, borrow);
        vm.stopPrank();
    }

    function _allocateAndRegister(uint256 pid, uint256 stake) internal {
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), stake);
        curatorAllocator.allocate(address(cv), stake);
        cdp.registerDeploymentVenue(pid, address(cv), stake);
        vm.stopPrank();
        assertEq(cdp.deployedToLength(pid), 1, "fixture: one recall pointer");
    }

    function _ltv(uint256 pid) internal view returns (uint256 ltv) {
        (,,,,,,, ltv,) = cdp.positionCollateral(pid, ALICE);
    }

    // =================================================================
    // (A) DEBT-FLOOR DUST — plain collateral sale, no venue
    // =================================================================

    /// @notice SCENARIO ARITHMETIC ($ = oracle numeraire, credit price 1).
    ///
    ///   dMin              liqDebtMinimum = $2,000 (the deploy value), stipend 0
    ///   Position          4,600 USDS @ $1.00, borrow 4,000 CDT = 86.96% <= 87%
    ///   Price shock       $1.00 -> $0.93  ⇒ collateral $4,278, L = 93.50%
    ///                     (past the 90% line; instant mode, no timer)
    ///   Restore target    4,000 × (L − B) / (L × (1 − B))
    ///                     = 4,000 × 0.06502 / (0.93502 × 0.13) = ~2,139.7
    ///                     >= dMin, so master's floor (`repayValue < dMin`) is
    ///                     never consulted.
    ///   Remainder         4,000 − 2,139.7 = ~1,860 < $2,000  ⇐ THE BUG
    ///
    ///   Ruling            "a liquidation must never leave 0 < remaining < dMin
    ///                     — if it would, repay all". Repaying all costs
    ///                     ~4,000 / (0.93 × 0.99) + fees ≈ 4,550 USDS of 4,600,
    ///                     so the queue can fill it and the position keeps ~50
    ///                     USDS of equity with zero debt.
    ///
    /// @dev N10 — attacker directions. A BORROWER wants the remainder SMALL and
    ///      non-zero: a sub-minimum loan costs keepers more gas than it pays, so
    ///      it is never liquidated again and its bad-debt tail is the protocol's.
    ///      A KEEPER wants the target BIGGER than the ruling (more fee base). The
    ///      final assertion pins the first direction (remaining is 0 or >= dMin);
    ///      the fuzz below pins both.
    function test_A_PartialNeverLeavesSubMinimumDebt() public {
        uint256 dMin = 2_000e18;
        vm.prank(OWNER);
        engine.setLiqDebtMinimum(dMin);

        uint256 pid = _open(4_600e18, 4_000e18);
        oracle.setPrice(USDS, 93e16);

        uint256 debtPre = cdp.positionDebt(pid);
        assertEq(debtPre, 4_000e18, "precondition: zero interest (same block)");
        uint256 lPre = _ltv(pid);
        assertGt(lPre, STABLE_LTV, "precondition: past the line");
        // Precondition that makes this the DUST case and not the floor case:
        // the restore target is itself >= dMin, but leaves < dMin behind.
        uint256 frac = ((lPre - BORROW_LTV) * 1e18 / lPre) * 1e18 / (1e18 - BORROW_LTV);
        uint256 formulaTarget = frac * debtPre / 1e18;
        assertGe(formulaTarget, dMin, "precondition: formula target >= dMin (floor not engaged)");
        assertLt(debtPre - formulaTarget, dMin, "precondition: formula target leaves < dMin");

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        uint256 debtPost = cdp.positionDebt(pid);
        assertTrue(
            debtPost == 0 || debtPost >= dMin,
            string.concat(
                "DUST: liquidation left 0 < debt < dMin; debt left (wei) = ",
                vm.toString(debtPost),
                "; LTV after (1e18) = ",
                vm.toString(_ltv(pid))
            )
        );
        // The ruling's remedy is "repay all", so the debt is gone.
        assertEq(debtPost, 0, "remainder guard repays the whole debt");
    }

    // =================================================================
    // (B) RECALL SIZING — carry position, venue has more than enough
    // =================================================================

    /// @notice SCENARIO ARITHMETIC.
    ///
    ///   Position          10,000 USDS @ $1.00, borrow 8,600 CDT = 86% <= 87%
    ///   Carry leg         3,000 USDC in the CuratorVault, registered as the
    ///                     position's recall pointer (~2,800 CDT retrievable)
    ///   Price shock       $1.00 -> $0.95 ⇒ collateral $9,500, L = 90.53%
    ///   Restore target    a recall moves debt, not collateral, so restoring L
    ///                     to B = 87% needs debt − B × value
    ///                     = 8,600 − 0.87 × 9,500 = 335 CDT  (>= dMin $100)
    ///   Master            recalls up to the FULL debt ⇒ ~2,821 CDT, which
    ///                     drags the carry position down to ~61% LTV — eight
    ///                     times what the breach needed.
    ///
    /// @dev N10 — attacker directions. A KEEPER wants the recall BIG (bigger
    ///      fee base, and a cure that cannot fail); the BORROWER wants it SMALL
    ///      (a recall that leaves the position past the line forces a collateral
    ///      sale at a premium). Both are pinned: recalled <= restore target
    ///      (upper) and the position ends cured at or under max LTV (lower).
    function test_B_RecallOnlyRestoresToBorrowLtv() public {
        uint256 pid = _open(10_000e18, 8_600e18);
        _allocateAndRegister(pid, 3_000e18);
        assertGt(cv.retrievableCdt(ALICE), 2_000e18, "precondition: venue holds far more than the breach");

        oracle.setPrice(USDS, 95e16);
        uint256 debtPre = cdp.positionDebt(pid);
        assertEq(debtPre, 8_600e18, "precondition: zero interest (same block)");
        uint256 cvPre = cdp.positionCollateralValue(pid);
        assertEq(cvPre, 9_500e18, "precondition: $9,500 collateral");
        assertGt(_ltv(pid), STABLE_LTV, "precondition: past the line");

        // Restore-to-borrow-LTV for a recall: debt − B × value.
        uint256 restore = debtPre - BORROW_LTV * cvPre / 1e18; // 335e18
        assertEq(restore, 335e18, "restore target arithmetic");

        uint256 cvSharesPre = cv.balanceOf(ALICE);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        uint256 recalled = debtPre - cdp.positionDebt(pid);
        assertGt(recalled, 0, "vacuity: the recall ran");
        // Upper bound — the owner ruling. 1 wei of rounding slack.
        assertLe(
            recalled,
            restore + 1,
            string.concat(
                "OVER-RECALL: recalled more than LLTV -> borrow LTV needs; recalled (wei) = ",
                vm.toString(recalled)
            )
        );
        // Lower bound — the venue could pay the whole restore amount, so the
        // position must leave cured (at or under its line). The venue's 1%
        // conversion fee may leave it a hair above B; that is still cured.
        assertLe(_ltv(pid), STABLE_LTV, "recall cured the position");
        assertGt(cv.balanceOf(ALICE), cvSharesPre / 2, "the carry leg is mostly intact");
    }

    // =================================================================
    // (A) class detector — the sizing function itself, fuzzed
    // =================================================================

    /// @notice CLASS DETECTOR for (A): for ANY (L, B, debt, dMin) below 100%
    ///         LTV, the engine's liquidation target leaves either nothing or at
    ///         least dMin behind — never dust.
    /// @dev    N10 two-sided: (i) borrower direction — remainder is 0 or >= dMin;
    ///         (ii) keeper direction — when the formula target already leaves
    ///         >= dMin, the guard must NOT inflate it: the target is exactly
    ///         max(formula, dMin) or the whole loan when that leaves < dMin.
    function testFuzz_A_TargetNeverLeavesDust(uint256 ltv, uint256 borrowLtv, uint256 debt, uint256 dMin)
        public
    {
        LEPartialHarness h = new LEPartialHarness(address(this), address(0xBEEF), 1e16, 28800, bytes32("cdt"));
        borrowLtv = bound(borrowLtv, 50e16, 95e16);
        ltv = bound(ltv, borrowLtv + 1, 1e18 - 1); // the partial regime, below 100%
        debt = bound(debt, 1e18, 10_000_000e18);
        dMin = bound(dMin, 1e18, 50_000e18);
        h.setLiqDebtMinimum(dMin);

        bytes32[] memory A = new bytes32[](1);
        A[0] = "atom";
        uint256[] memory M = new uint256[](1);
        M[0] = debt * 1e18 / ltv;
        uint256[] memory P = new uint256[](1);
        P[0] = 1e18;

        (uint256 rv, uint256 amt) = h.repayQuantities(ltv, borrowLtv, 1e18, debt, A, M, P);
        assertLe(amt, debt, "target never exceeds the debt");
        uint256 rem = debt - amt;
        assertTrue(rem == 0 || rem >= dMin, "DUST: target leaves 0 < remaining < dMin");

        // Keeper direction: no inflation beyond the ruling.
        uint256 frac = ((ltv - borrowLtv) * 1e18 / ltv) * 1e18 / (1e18 - borrowLtv);
        if (frac > 1e18) frac = 1e18;
        uint256 formula = frac * debt / 1e18;
        uint256 floored = formula < dMin ? dMin : formula;
        if (floored < debt && debt - floored >= dMin) {
            assertEq(rv, floored, "guard inflated a target that already left >= dMin");
        } else {
            assertEq(rv, debt, "target leaves < dMin (or exceeds the loan) => repay all");
        }
    }
}

/// @title  (B) class detector — Step 1.5 recall sizing, fuzzed on the REAL
///         engine.
/// @notice The position view is the Stream-4 mock (its canned `currentLtv` is
///         the PRE-recall LTV, which is exactly the input the recall is sized
///         on); the engine, its Step 1.5 walk and the balance-delta accounting
///         are real. The (B) instance test above covers the real Cdp path.
/// @dev    N10 two-sided: the recall equals min(venue funds, restore target)
///         EXACTLY — a keeper profits from a bigger recall (bigger fee base), a
///         borrower from a smaller one (the shortfall becomes a premium sale).
contract LeRecallSizingFuzzTest is Stream4LEFixture {
    uint256 internal constant MAX_LTV = 90e16;
    uint256 internal constant B_LTV = 87e16;

    function testFuzz_B_RecallIsMinOfFundsAndRestoreTarget(uint256 debt, uint256 ltv, uint256 funds) public {
        vm.fee(0); // stipend 0 ⇒ dMin == liqDebtMinimum (constructor default)
        debt = bound(debt, 1_000e18, 1_000_000e18);
        ltv = bound(ltv, MAX_LTV + 1, 1e18 - 1); // past the line, below 100%
        funds = bound(funds, 1e18, 2_000_000e18);

        HonestVenue venue = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(venue), funds);
        venue.fund(POS_OWNER, funds);

        view_.setDebt(debt, 1e18, funds);
        view_.pushVenue(1, address(venue), funds);
        bytes32[] memory assets = new bytes32[](1);
        assets[0] = ATOM;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = debt * 1e18 / ltv;
        uint256[] memory ones = new uint256[](1);
        ones[0] = 1e18;
        // window 0 ⇒ instant mode; Step 2 never short-circuits on a timer.
        view_.setCollateral(assets, amounts, ones, ones, MAX_LTV, B_LTV, 0, ltv, false);

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        uint256 recalled;
        for (uint256 i = 0; i < view_.recallHistoryLength(); ++i) {
            (,, uint256 amt) = view_.recallHistory(i);
            recalled += amt;
        }

        // Restore L -> B with collateral staying put: debt × (L − B) / L, in
        // the engine's own mulDiv order, then the debt floor + remainder guard.
        uint256 dMin = engine.liqDebtMinimum();
        uint256 target = (((ltv - B_LTV) * 1e18 / ltv) * debt) / 1e18;
        if (target < dMin) target = dMin;
        if (target >= debt || debt - target < dMin) target = debt;
        uint256 expected = funds < target ? funds : target;
        assertEq(recalled, expected, "recall != min(venue funds, restore-to-borrow-LTV target)");
    }
}
