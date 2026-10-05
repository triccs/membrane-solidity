// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CS3MockTransmuter} from "../CS3Fixture.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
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

/// @title  RECALL ASK = LIQUIDATION AMOUNT, NOT THE DEBT (OQ-18).
///
/// @notice Owner direction 2026-10-05, verbatim: "The engine needs to only ask
///         for what needs to be liquidated, not full debt." and "I should ask
///         for the liquidation amount which is current LTV down to borrowable
///         LTV." Owner rulings the same day: the ask INCLUDES the call's fees
///         (the position lands at B after the fee legs); NO debt-minimum floor
///         on the ask; the SAME rule at every LTV, insolvency included; the
///         lanes keep their rules; "The Keeper should be paid the total ask
///         pre-anything."
///
///         BEFORE: `_step1_debtAccrue` defaulted `repayTarget` to the full debt
///         and Step 1.5 sent `min(retrievable, repayTarget − totalRepaid)` per
///         venue, so a position just over its line had its whole deployed
///         stake recalled (up to the debt) and was de-levered far below B.
///         AFTER: Step 1.5 sends `min(retrievable, recallAsk − totalRepaid)`,
///         `recallAsk` = `_recallAsk` (fee-inclusive restore-to-B for a
///         repayment that leaves the collateral in place).
///
/// @dev    REAL: `Cdp`, `Collateral`, `LiquidationEngine`, `LiqQueue`,
///         `LiquidationEscrow`, `CuratorRegistry`, `CuratorAllocator`,
///         `CuratorVaultFactory`, `CuratorVault`, `DeploymentVaultFactory`,
///         `DeploymentVault4626`. DOUBLES (external only): the price feed,
///         `MockExternalVenue` and `CS3MockTransmuter` (the CV's draw
///         tracker). Fixture copied from
///         `test/regression/LePartialRecallSaleSizing.t.sol` (R19), plus a
///         DELAYED listing with the same line for the timer cases.
///
///         Return leg: the mock Transmuter is fee-free (see `FEE_WAD`).
///         Fee arithmetic: gas stipend pinned to 0 (`vm.fee(0)`), engine
///         `liqFee` 1% (RealWiringFixture), caller ramp (L − M)/L capped at
///         20%, all at the raw PRE-recall LTV against max LTV (the
///         recall-only lane's reference in both delay regimes).
///
///         N10 — WHICH WAY DOES AN ATTACKER WANT THE ASK TO MOVE?
///         A KEEPER wants it UP: the keeper is paid a rate on the ask, and a
///         bigger ask also de-levers the borrower further than the breach
///         needs (the pre-change behaviour). A BORROWER wants it DOWN: an ask
///         short of B leaves the position at or over its line after the fee
///         legs, so the next call bills a second fee and a second stipend.
///         Every landing check below is TWO-SIDED around B.
contract RecallAskToBorrowLtvTest is RealWiringFixture {
    // ---- denoms -----------------------------------------------------
    /// @dev No-delay listing: cap 96% > the 90% hard cap ⇒ window forced to 0
    ///      ⇒ instant mode.
    bytes32 internal constant S80 = bytes32("S80");
    /// @dev Delayed listing, same line, 4% window ⇒ threshold 80% × 1.04.
    bytes32 internal constant V80 = bytes32("V80");

    uint256 internal constant MAX_LTV = 80e16;
    uint256 internal constant BORROW_LTV = MAX_LTV - MembraneConstants.BORROW_LTV_GAP; // 77%
    uint256 internal constant WINDOW = 4e16;
    uint256 internal constant THRESHOLD = 832e15; // 80% × 1.04
    uint256 internal constant ENGINE_LIQ_FEE = 1e16; // RealWiringFixture:244
    uint256 internal constant RAMP_CAP = 2e17; // LiquidationEngine.FEE_RAMP_CAP

    // ---- actors -----------------------------------------------------
    address internal constant KEEPER = address(0x4EE9);
    address internal constant PROTO = address(0x9F0E);
    address internal constant BIDDER = address(0x5555);
    address internal constant SEEDER = address(0x5EED);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);
    address internal constant SELL_WALL = address(0x50AA);
    address internal constant REVDIST_SINK = address(0xDDDD);

    // ---- scenario numbers --------------------------------------------
    uint256 internal constant COLLAT = 10_000e18; // $1.00 at open
    uint256 internal constant BORROW = 7_650e18; // 76.5% < 77% borrow cap
    uint256 internal constant DV_SEED = 10_000e18;
    /// @dev Fee-free return leg (owner 2026-10-04: "There should be no
    ///      Transmuter fee on the way back"; the Carry branch's fee-exempt
    ///      conversion). With it the venue delivers exactly what it is asked,
    ///      so every landing below is exact. `test_VenueConversionFee_*` sets
    ///      master's public 1% fee and pins the difference.
    uint256 internal constant FEE_WAD = 0;
    uint256 internal constant CV_TIMELOCK = 1 days;
    bytes32 internal constant IMPL_ID = bytes32("erc4626");
    /// @dev The biggest stake any test parks in the CuratorVault. On the old
    ///      code a position just over its line had (almost) all of it recalled.
    uint256 internal constant MAX_STAKE = 4_000e18;

    // ---- organs -----------------------------------------------------
    MembraneToken internal s80Token;
    MembraneToken internal v80Token;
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
    // setUp — copied from LePartialRecallSaleSizing.t.sol (see @dev)
    // =================================================================

    function setUp() public override {
        super.setUp();
        vm.fee(0); // gas stipend 0: the closed-form fee below is exact
        s80Token = _listAsset(S80, "S80", MAX_LTV, 0, 96e16, 1e18);
        v80Token = _listAsset(V80, "V80", MAX_LTV, WINDOW, 0, 1e18); // default cap: delayed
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
        queue.addQueue(S80, 3, 1_000_000e18, IERC20(address(s80Token)));
        queue.addQueue(V80, 3, 1_000_000e18, IERC20(address(v80Token)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor  <- real collateral transfers
            address(queue), // liqQueue
            address(cdp), // positionView
            PROTO, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(S80, IERC20(address(s80Token)));
        engine.setCollateralToken(V80, IERC20(address(v80Token)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, 200_000e18);
        vm.stopPrank();

        // Premium slot 0: the queue pays par, so sale collateral == sale debt.
        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 200_000e18);
        queue.submitBid(S80, 0, 50_000e18, address(0));
        queue.submitBid(V80, 0, 50_000e18, address(0));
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
        usdc.mint(ALICE, MAX_STAKE);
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
        // ONE time advance, BEFORE any position exists: borrow and the first
        // liquidation share one `block.timestamp`, so ZERO interest accrues.
        skip(CV_TIMELOCK);
        cv.acceptCap(address(dvPaired));
        address[] memory q = new address[](1);
        q[0] = address(dvPaired);
        vm.prank(ALLOC);
        cv.setSupplyQueue(q);

        assertTrue(dvFactory.canonicalVenue(address(cv)), "fixture: the CV is coverage-eligible");
        assertEq(cv.liquidationEngine(), address(engine), "fixture: LE derived from the Cdp");
    }

    // =================================================================
    // helpers
    // =================================================================

    struct Run {
        uint256 d0; // debt before the call
        uint256 v0; // collateral value before the call
        uint256 l0; // raw pre-call LTV
        uint256 r; // venue recall, from `VenueRecalled`
        uint256 keeperColl; // caller fee, collateral units
        uint256 protoColl; // protocol fee, collateral units
        uint256 debtAfter;
        uint256 collAfter; // position collateral units after the call
        uint256 ltvAfter; // Cdp-reported, fees included
        uint256 escrowSpent; // LiqQueue bid CDT consumed (the sale)
        uint256 cvSharesAfter; // borrower's remaining CuratorVault shares
    }

    function _recalled(Vm.Log[] memory logs) internal pure returns (uint256 r) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == LiquidationEngine.VenueRecalled.selector) {
                r += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    function _open(bytes32 denom) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(denom, COLLAT));
        cdp.increaseDebt(pid, denom, BORROW);
        vm.stopPrank();
    }

    function _parkAndRegister(uint256 pid, uint256 stake) internal {
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), stake);
        curatorAllocator.allocate(address(cv), stake);
        cdp.registerDeploymentVenue(pid, address(cv), stake);
        vm.stopPrank();
        assertEq(cdp.deployedToLength(pid), 1, "fixture: exactly one recall pointer");
    }

    /// @notice Price that puts the 7,650 debt at raw LTV `ltv` on 10,000 units.
    function _pxFor(uint256 ltv) internal pure returns (uint256) {
        return BORROW * 1e18 / (COLLAT * ltv / 1e18);
    }

    /// @notice The owner-ruled ask, closed form, for a position at
    ///         (debt `d`, collateral value `v`): repay r so that
    ///         (d − r) / (v − ρ·r) = B, ρ = ramp(L) + liqFee, L = d / v.
    ///         Written from the ruling, not copied from the engine; the
    ///         landing assertions below check the EFFECT independently.
    function _askFor(uint256 d, uint256 v) internal pure returns (uint256) {
        uint256 l = d * 1e18 / v;
        uint256 ramp = l > MAX_LTV ? (l - MAX_LTV) * 1e18 / l : 0;
        if (ramp > RAMP_CAP) ramp = RAMP_CAP;
        uint256 rho = ramp + ENGINE_LIQ_FEE;
        return (d - BORROW_LTV * v / 1e18) * 1e18 / (1e18 - BORROW_LTV * rho / 1e18);
    }

    function _liquidate(uint256 pid, MembraneToken token, uint256 px) internal returns (Run memory x) {
        x.d0 = cdp.positionDebt(pid);
        x.v0 = COLLAT * px / 1e18;
        x.l0 = x.d0 * 1e18 / x.v0;
        uint256 escBefore = cdt.balanceOf(address(esc));
        uint256 keeperBefore = token.balanceOf(KEEPER);
        uint256 protoBefore = token.balanceOf(PROTO);

        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        x.r = _recalled(vm.getRecordedLogs());

        x.keeperColl = token.balanceOf(KEEPER) - keeperBefore;
        x.protoColl = token.balanceOf(PROTO) - protoBefore;
        x.debtAfter = cdp.positionDebt(pid);
        (, uint256[] memory amts,,,,,, uint256 ltvAfter,) = cdp.positionCollateral(pid, ALICE);
        x.collAfter = amts.length == 0 ? 0 : amts[0];
        x.ltvAfter = ltvAfter;
        x.escrowSpent = escBefore - cdt.balanceOf(address(esc));
        x.cvSharesAfter = cv.balanceOf(ALICE);
    }

    // =================================================================
    // 1. INSTANCE — a breach just over the line recalls only down to B
    // =================================================================

    /// @notice L0 = 81% on an 80% line, 4,000 parked. The ask is ~384 CDT
    ///         (fee-inclusive restore to 77%). Before OQ-18 the engine asked
    ///         for min(retrievable, debt), recalled ~3,800 CDT, and left the
    ///         position at ~40% LTV with a fee billed on the restore-to-B SALE
    ///         target (~1,950).
    function test_JustOverLine_RecallsOnlyDownToB_AfterFees() public {
        uint256 px = _pxFor(81e16);
        uint256 pid = _open(S80);
        _parkAndRegister(pid, MAX_STAKE);
        oracle.setPrice(S80, px);
        uint256 sharesBefore = cv.balanceOf(ALICE);

        Run memory x = _liquidate(pid, s80Token, px);
        uint256 ask = _askFor(x.d0, x.v0);

        // The ASK, not the debt: ~384 of a 7,650 debt, with 4,000 available.
        assertApproxEqAbs(ask, 384e18, 1e18, "scenario: the ask is ~384 CDT");
        assertApproxEqRel(x.r, ask, 1e12, "recalled exactly the ask");
        assertLt(x.r, x.d0 / 10, "nowhere near the debt");

        // EFFECT, two-sided: the position lands at B AFTER the fee legs.
        assertApproxEqAbs(x.ltvAfter, BORROW_LTV, 1e13, "post-call LTV (fees included) == B");
        assertEq(x.d0 - x.debtAfter, x.r, "debt fell by exactly the recall");
        assertEq(x.escrowSpent, 0, "no collateral sale: the recall cured it");
        assertEq(COLLAT - x.collAfter, x.keeperColl + x.protoColl, "collateral left only as fees");

        // The borrower keeps the rest of the deployed stake.
        assertGt(x.cvSharesAfter, sharesBefore * 8 / 10, "most of the CV position untouched");

        // Keeper paid on the ask (owner: "the total ask pre-anything").
        uint256 ramp = (x.l0 - MAX_LTV) * 1e18 / x.l0;
        assertApproxEqAbs(x.keeperColl, x.r * ramp / 1e18 * 1e18 / px, 1e9, "caller fee = ramp x ask");
        assertApproxEqAbs(x.protoColl, x.r * ENGINE_LIQ_FEE / 1e18 * 1e18 / px, 1e9, "protocol fee = liqFee x ask");
        assertGt(x.keeperColl, 0, "vacuity: the keeper was paid");
    }

    // =================================================================
    // 2. Partial venue — the shortfall is sold by Step 2 (R19 sizing)
    // =================================================================

    /// @notice L0 = 90%, 452 parked: the ask (~1,220) exceeds what the venue
    ///         can deliver (~425), so the venue gives everything it has and
    ///         the existing Step-2 rule sells the shortfall on the post-recall
    ///         state, landing the SALE at B (fee legs excluded, R19 oracle).
    function test_PartialVenue_ShortfallSoldByStep2() public {
        uint256 px = _pxFor(90e16);
        uint256 pid = _open(S80);
        _parkAndRegister(pid, 452e18);
        oracle.setPrice(S80, px);
        uint256 avail = cv.retrievableCdt(ALICE);

        Run memory x = _liquidate(pid, s80Token, px);
        uint256 ask = _askFor(x.d0, x.v0);

        assertGt(x.r, 0, "vacuity: the venue delivered something");
        assertLt(avail, ask / 2, "scenario: the venue can cover well under the ask");
        assertApproxEqAbs(x.r, avail, 1e9, "the venue was asked for, and gave, all it reported");
        assertGt(x.escrowSpent, 0, "the shortfall was SOLD by Step 2");

        uint256 d1 = x.d0 - x.r;
        uint256 sale = d1 - x.debtAfter;
        assertApproxEqAbs(sale, x.escrowSpent, 2, "sale == queue CDT burned");
        uint256 feeValue = (x.keeperColl + x.protoColl) * px / 1e18;
        uint256 ltvSaleOnly = x.debtAfter * 1e18 / (x.collAfter * px / 1e18 + feeValue);
        assertApproxEqAbs(ltvSaleOnly, BORROW_LTV, 1e14, "sale restores the position to B");
    }

    // =================================================================
    // 3. Insolvency — the same rule (owner 2026-10-05)
    // =================================================================

    /// @notice L0 = 105% (insolvent). Before OQ-18 the ask was the FULL debt.
    ///         Now it is ~2,434: the position survives at B after fees, no
    ///         collateral is sold, no bad debt is booked, and the keeper is
    ///         paid the capped 20% ramp on the ask.
    function test_Insolvent_SameRule_RecallToB_PositionSurvives() public {
        uint256 px = _pxFor(105e16);
        uint256 pid = _open(S80);
        _parkAndRegister(pid, MAX_STAKE);
        oracle.setPrice(S80, px);

        Run memory x = _liquidate(pid, s80Token, px);
        uint256 ask = _askFor(x.d0, x.v0);

        assertGt(x.l0, 1e18, "scenario: insolvent BEFORE the recall");
        assertApproxEqAbs(ask, 2_434e18, 2e18, "scenario: the ask is ~2,434 CDT");
        assertApproxEqRel(x.r, ask, 1e12, "recalled exactly the ask, not the 7,650 debt");
        assertApproxEqAbs(x.ltvAfter, BORROW_LTV, 1e13, "lands at B after the fee legs");
        assertGt(x.debtAfter, 0, "position survives with debt");
        assertEq(x.escrowSpent, 0, "nothing sold");
        assertApproxEqAbs(x.keeperColl, x.r * RAMP_CAP / 1e18 * 1e18 / px, 1e9, "caller fee = capped ramp x ask");
    }

    // =================================================================
    // 4. Delayed class — mid-window TimerActive rollback, then a cure
    // =================================================================

    /// @notice Delayed listing (window 4%, threshold 83.2%). L0 = 82%.
    ///         (a) No venue: the first call arms the timer (unchanged rule).
    ///         (b) Mid-window, a venue that cannot cure (L′ stays in the band):
    ///             reverts `TimerActive`; the recall rolls back (unchanged rule).
    ///         (c) Mid-window, a venue that can cover the ask: the recall-only
    ///             lane commits, clears the timer, pays the keeper on the ask
    ///             at max-LTV reference, and lands at B (fees included).
    function test_DelayedClass_TimerActiveRollsBack_ThenCureLandsAtB() public {
        uint256 px = _pxFor(82e16);
        uint256 pid = _open(V80);
        oracle.setPrice(V80, px);

        // (a)
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        assertTrue(engine.isTimerActive(pid, ALICE), "(a) timer armed, in band");

        // (b) 60 parked: recall ~59 ⇒ L′ ≈ 81.4%, still in (80%, 83.2%].
        _parkAndRegister(pid, 60e18);
        uint256 debtBefore = cdp.positionDebt(pid);
        uint256 sharesBefore = cv.balanceOf(ALICE);
        vm.prank(KEEPER);
        vm.expectRevert(LiquidationEngine.TimerActive.selector);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), debtBefore, "(b) recall rolled back: debt unchanged");
        assertEq(cv.balanceOf(ALICE), sharesBefore, "(b) recall rolled back: stake intact");
        assertTrue(engine.isTimerActive(pid, ALICE), "(b) timer still armed");

        // (c) top up so the venue can cover the ask.
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), MAX_STAKE - 60e18);
        curatorAllocator.allocate(address(cv), MAX_STAKE - 60e18);
        vm.stopPrank();

        Run memory x = _liquidate(pid, v80Token, px);
        uint256 ask = _askFor(x.d0, x.v0);
        assertApproxEqRel(x.r, ask, 1e12, "(c) recalled exactly the ask");
        assertFalse(engine.isTimerActive(pid, ALICE), "(c) timer cleared");
        assertFalse(engine.hasArmedTimer(ALICE, pid), "(c) none armed");
        assertEq(x.escrowSpent, 0, "(c) nothing sold");
        assertApproxEqAbs(x.ltvAfter, BORROW_LTV, 1e13, "(c) lands at B after fees");
        uint256 ramp = (x.l0 - MAX_LTV) * 1e18 / x.l0; // reference = max LTV, not the threshold
        assertApproxEqAbs(x.keeperColl, x.r * ramp / 1e18 * 1e18 / px, 1e9, "(c) caller fee = ramp x ask");
    }

    // =================================================================
    // 5. Monotone check — the recall-to-B call never raises LTV
    // =================================================================

    /// @notice At L0 = 90% on an 80% line with no venue, the fee legs per
    ///         dollar sold (11.1% ramp + 1% liqFee) exceed 1/L0 − 1 = 11.1%,
    ///         so a sale-only call reverts `LiquidationRaisedLtv` (board R20).
    ///         With a venue that covers the ask, the SAME call commits and
    ///         lands at B: a recall repays debt without removing collateral,
    ///         and the ask already includes the fee.
    function test_Monotone_RecallToB_CommitsWhereSaleAloneReverts() public {
        uint256 px = _pxFor(90e16);
        uint256 pid = _open(S80);
        oracle.setPrice(S80, px);

        // CONTROL: no venue ⇒ monotone check reverts.
        uint256 snap = vm.snapshotState();
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);
        vm.revertToState(snap);

        _parkAndRegister(pid, MAX_STAKE);
        Run memory x = _liquidate(pid, s80Token, px);
        assertApproxEqRel(x.r, _askFor(x.d0, x.v0), 1e12, "recalled the ask");
        assertLt(x.ltvAfter, x.l0, "LTV fell");
        assertApproxEqAbs(x.ltvAfter, BORROW_LTV, 1e13, "to B, fees included");
    }

    // =================================================================
    // 5b. Master's 1% conversion fee on the return leg
    // =================================================================

    /// @notice Master's USDC CuratorVault converts through the PUBLIC
    ///         Transmuter path, which charges its usage fee (1% here) on the
    ///         way back. The engine applies the CDT it actually RECEIVED
    ///         (balance delta, unchanged), so the venue delivers 99% of the
    ///         ask. The keeper is still paid on the FULL ask ("the total ask
    ///         pre-anything"), so the position lands just ABOVE B, by the
    ///         undelivered 1%, and still well under the line.
    function test_VenueConversionFee_LandsJustAboveB_KeeperPaidOnFullAsk() public {
        tm.setFee(1e16);
        uint256 px = _pxFor(81e16);
        uint256 pid = _open(S80);
        _parkAndRegister(pid, MAX_STAKE);
        oracle.setPrice(S80, px);

        Run memory x = _liquidate(pid, s80Token, px);
        uint256 ask = _askFor(x.d0, x.v0);

        assertApproxEqAbs(x.r, ask * 99 / 100, 1e9, "delivered = ask less the 1% conversion fee");
        uint256 ramp = (x.l0 - MAX_LTV) * 1e18 / x.l0;
        assertApproxEqAbs(x.keeperColl, ask * ramp / 1e18 * 1e18 / px, 1e9, "keeper paid on the FULL ask");

        // Landing = (debt − delivered) / (collateral − fees on the ask).
        uint256 feeValue = (x.keeperColl + x.protoColl) * px / 1e18;
        uint256 expectLtv = (x.d0 - x.r) * 1e18 / (x.v0 - feeValue);
        assertApproxEqAbs(x.ltvAfter, expectLtv, 1e13, "landing explained by the shortfall alone");
        assertGt(x.ltvAfter, BORROW_LTV, "above B by the undelivered 1%");
        assertLt(x.ltvAfter, BORROW_LTV + 1e15, "but by under 0.1 point here");
        assertEq(x.escrowSpent, 0, "still the cure lane: nothing sold");
    }

    // =================================================================
    // 6. CLASS DETECTOR — for any breach the venue can cover, the call
    //    lands at B after fees and never raises LTV
    // =================================================================

    /// @notice PROPERTY. For any L0 in (line, 120%) and any stake that covers
    ///         the ask, the call (a) recalls no more than the ask, (b) sells
    ///         nothing, (c) lands at B after the fee legs, two-sided, and
    ///         (d) never reverts `LiquidationRaisedLtv`. The CLASS is "the
    ///         recall sized from anything other than the restore-to-B
    ///         liquidation amount": the full debt (pre-OQ-18), a sale-sized
    ///         target, a fee-blind ask, or a stale snapshot each break (c).
    function testFuzz_RecallAsk_LandsAtB_AfterFees(uint256 ltvSeed, uint256 stakeSeed) public {
        uint256 l0 = bound(ltvSeed, 805e15, 120e16);
        uint256 stake = bound(stakeSeed, 3_000e18, MAX_STAKE);
        uint256 px = _pxFor(l0);
        uint256 pid = _open(S80);
        _parkAndRegister(pid, stake);
        oracle.setPrice(S80, px);

        Run memory x = _liquidate(pid, s80Token, px); // (d): reverting fails the property
        uint256 ask = _askFor(x.d0, x.v0);
        vm.assume(ask < 2_800e18); // inside what a 3,000 stake can deliver after the 5% probe haircut

        assertLe(x.r, ask + 1e9, "(a) never more than the ask");
        assertApproxEqRel(x.r, ask, 1e12, "(a) and the venue covered it");
        assertEq(x.escrowSpent, 0, "(b) nothing sold");
        assertApproxEqAbs(x.ltvAfter, BORROW_LTV, 1e13, "(c) lands at B after fees");
        assertLt(x.ltvAfter, x.l0, "(d) LTV fell");
    }
}
