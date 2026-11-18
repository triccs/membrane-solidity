// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CS3MockTransmuter} from "../CS3Fixture.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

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
import {deployCuratorVaultFactory} from "../mocks/MockDeploymentVaultProvenance.sol";
import {CuratorBondEscrow} from "../../contracts/vaults/CuratorBondEscrow.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {DecimalNormalizer} from "../../contracts/lib/DecimalNormalizer.sol";

/// @dev Q89 merge (2026-11-18): `CuratorVaultFactory` reads the paired-decimals
///      identity (`pairedAssetDecimals`, `pairedScale`) from the registry's
///      Transmuter. The curator line's `CS3MockTransmuter` does not have the
///      two getters, so its own CS3 fixtures revert in `setUp` on the curator
///      tip. This subclass adds them for THIS fixture only and returns what
///      the real Transmuter returns. The shared double is left as it is.
contract SrkMockTransmuter is CS3MockTransmuter {
    constructor(IERC20 paired_, IERC20 cdt_, uint256 feeWad_) CS3MockTransmuter(paired_, cdt_, feeWad_) {}

    function pairedAssetDecimals() public view returns (uint8) {
        return IERC20Metadata(address(pairedAsset)).decimals();
    }

    function pairedScale() external view returns (uint256) {
        return DecimalNormalizer.scale(pairedAssetDecimals());
    }
}

/// @title  SCI-A3 RECALL-ONLY LANE, END TO END THROUGH `Cdp.liquidate`
///         (owner ruling 2026-09-17: the recall COMMITS, and "the Keeper needs
///         to get paid anytime CDP.liquidate is called by them").
///
/// @notice `test/Stream4/VenueRecall_InstantLane.t.sol` pins this lane against
///         the Stream-4 MOCK position view, whose canned `currentLtv` chooses
///         which side of the line Step 2 sees. This file removes that choice:
///         the zero delay window comes from a REAL stablecoin-labelled asset in
///         the REAL `Collateral` organ, the cure comes from a REAL venue recall
///         through the REAL CuratorVault→DeploymentVault containment chain, the
///         fee is settled by the REAL `Cdp.pullFee`, and the whole thing is
///         driven through `Cdp.liquidate` (NOT `engine.liquidate`) so STEP 4.5's
///         `cascadeRepaid = rRepaid - _recalledDebtThisLiq` netting and STEP 6's
///         post-op solvency assert are both on the hook.
///
///         The shape under test:
///
///           keeper ──Cdp.liquidate──► LE.Step1.5 ──recall──► CuratorVault
///                                                               │
///                                                        DeploymentVault
///                                                               │
///                                                         external 4626
///           post-recall LTV <= maxLtv  ⇒  classification TimerStarted
///           instantMode (window == 0)  ⇒  pre-fix: revert, recall discarded
///           totalRepaid > 0            ⇒  NOW: recallOnly lane
///                                          Step 9 fee ✔  Steps 3-5 ✘
///                                          timer ✘  Disco stamp ✘
///
/// @dev    REAL: `Cdp`, `Collateral`, `LiquidationEngine`, `LiqQueue`,
///         `LiquidationEscrow`, `CuratorRegistry`, `CuratorAllocator`,
///         `CuratorVaultFactory`, `CuratorVault`, `DeploymentVaultFactory`,
///         `DeploymentVault4626`. DOUBLES: the price feed (`RW_Oracle`, from
///         `RealWiringFixture`), `MockExternalVenue` (the genuinely external
///         ERC-4626 the DV deploys into) and `CS3MockTransmuter` (the CV's
///         `drawTracker`, so the paired→CDT usage fee is a known constant —
///         same justification as `test/CS3Fixture.sol` and
///         `test/regression/ContainmentChainRecall.t.sol`).
contract StableRecallCureKeeperPaidTest is RealWiringFixture {
    // ---- denoms -----------------------------------------------------
    /// @dev No-delay listing: `max_ltv_cap = 96e16` (> 90% hard cap), window forced to 0.
    bytes32 internal constant USDS = bytes32("USDS");
    /// @dev The CONTROL: identical max LTV, VOLATILE label, 4% delay window.
    bytes32 internal constant VOL90 = bytes32("VOL90");

    uint256 internal constant STABLE_LTV = 90e16; // == MembraneConstants.MAX_LTV_HARD_CAP
    uint256 internal constant WINDOW = 4e16; // the control's delay band
    /// @dev `Cdp` derives borrow LTV as `max_LTV - BORROW_LTV_GAP` (3e16), so
    ///      the borrow ceiling on both assets is 87%.
    uint256 internal constant BORROW_LTV = STABLE_LTV - MembraneConstants.BORROW_LTV_GAP;

    // ---- actors -----------------------------------------------------
    /// @dev THE liquidator. Holds zero of every collateral token at setUp, so
    ///      its post-call balance IS the caller fee.
    address internal constant KEEPER = address(0x4EE9);
    /// @dev Dedicated protocol-fee sink (deliberately NOT `OWNER`, which mints
    ///      in this fixture) so its delta is unambiguous.
    address internal constant PROTO = address(0x9F0E);
    address internal constant BIDDER = address(0x5555);
    address internal constant SEEDER = address(0x5EED); // seeds the DeploymentVault
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);
    address internal constant SELL_WALL = address(0x50AA);
    address internal constant REVDIST_SINK = address(0xDDDD);

    // ---- scenario numbers (see `test_..._KeeperPaid_...` for the arithmetic)
    uint256 internal constant COLLAT = 10_000e18; // USDS / VOL90 units
    uint256 internal constant BORROW = 8_600e18; // CDT  (86% of $10,000 < 87%)
    uint256 internal constant DROP_PX = 95e16; // $1.00 -> $0.95
    uint256 internal constant STAKE = 3_000e18; // borrower capital in the CV
    uint256 internal constant DV_SEED = 10_000e18; // unrelated DV seed capital
    uint256 internal constant FEE_WAD = 1e16; // 1% Transmuter usage fee
    uint256 internal constant CV_TIMELOCK = 1 days; // CuratorVault MIN_TIMELOCK
    bytes32 internal constant IMPL_ID = bytes32("erc4626");

    /// @dev The engine's static protocol rate. `RealWiringFixture` constructs
    ///      `new LiquidationEngine(OWNER, GOV, 1e16, 8 hours, CDT_DENOM)`
    ///      (RealWiringFixture.sol:244) — `liqFee_ = 1e16`. NOTE: `_step9_feeTransfer`
    ///      reads the ENGINE's `liqFee`, not `Cdp.liqFee` (which is also 1e16).
    ///      Q89 merge (2026-11-15): PR #35 (Q58, owner 2026-11-09) deleted the
    ///      protocol liquidation fee. The rate is 0 on the merged branch, so
    ///      the protocol leg of every expectation below is exactly 0 and the
    ///      protocol sink must receive nothing. The keeper-fee arithmetic is
    ///      unchanged.
    uint256 internal constant ENGINE_LIQ_FEE = 0;

    // ---- organs -----------------------------------------------------
    MembraneToken internal usdsToken;
    MembraneToken internal vol90Token;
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

    /// @dev `CuratorRegistry.initialize` takes this test contract as its
    ///      `redemptionEngine`; the listing-time redemption-exposure probe reads
    ///      `servedAsset()` off it. Mirrors ContainmentChainRecall.t.sol:139.
    function servedAsset() external view returns (address) {
        return address(usdc);
    }

    // =================================================================
    // setUp
    // =================================================================

    function setUp() public override {
        super.setUp();

        // The gas-stipend leg of the caller fee is
        // `STIPEND_REF_VALUE * block.basefee / STIPEND_REF_BASEFEE`
        // (LiquidationEngine.sol:793-796). Forge's default basefee is already 0,
        // but PIN it so the closed-form fee below is exact under any
        // `--block-base-fee-per-gas` the runner passes.
        vm.fee(0);

        usdsToken = _listAsset(USDS, "USDS", STABLE_LTV, 0, 96e16, 1e18); // no-delay class (cap > 90%)
        vol90Token = _listAsset(VOL90, "VOL90", STABLE_LTV, WINDOW, 0, 1e18); // default cap: delayed class

        _wireRealEngine();
        _buildContainmentChain();
    }

    /// @dev Register a collateral asset on the REAL `Collateral` + `Cdp`.
    ///      Copied from `test/StableCollateralIsolation.t.sol:80-97`.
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
        // `MembraneToken`'s constructor grants the admin DEFAULT_ADMIN_ROLE ONLY
        // (Tokenfactory.sol:42-47) — `mint` is `onlyRole(MINTER_ROLE)`, which
        // nobody holds until it is granted. `RealWiringFixture` does this
        // explicitly for every token it creates (RealWiringFixture.sol:289-291);
        // omitting it makes the next line revert `AccessControlUnauthorizedAccount`.
        token.grantRole(token.MINTER_ROLE(), OWNER);
        token.mint(ALICE, 10_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        token.approve(address(cdp), type(uint256).max);
    }

    /// @dev REAL `LiquidationEngine` + `LiqQueue` + `LiquidationEscrow`.
    ///      `RealWiringFixture` CONSTRUCTS the engine but never initializes it
    ///      (RealWiringFixture.sol:244) — `initialize` is one-shot, so the
    ///      LiqQueue must exist before this single call.
    ///
    ///      `feeExtractor = address(cdp)` is what makes the keeper fee a REAL
    ///      token transfer (`Cdp.pullFee`, Cdp.sol:4343); ContainmentChainRecall
    ///      leaves it `address(0)`, which makes Step 9 accounting-only.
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
        queue.addQueue(VOL90, 3, 1_000_000e18, IERC20(address(vol90Token)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor  <- real fee settlement
            address(queue), // liqQueue
            address(cdp), // positionView
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(USDS, IERC20(address(usdsToken)));
        engine.setCollateralToken(VOL90, IERC20(address(vol90Token)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, 100_000e18);
        vm.stopPrank();

        // A LIVE bid in each queue. The recall-only lane must leave both
        // untouched — that is the "Steps 3-5 were skipped" oracle.
        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 100_000e18);
        queue.submitBid(USDS, 1, 50_000e18, address(0));
        queue.submitBid(VOL90, 1, 50_000e18, address(0));
        vm.stopPrank();
    }

    /// @dev The CS-3 containment chain. Copied from
    ///      `test/regression/ContainmentChainRecall.t.sol:141-243` — a
    ///      DeploymentVault is UNREGISTRABLE (`Cdp.registerDeploymentVenue`
    ///      STEP 4b, Cdp.sol:2983-2989), so the only pointer a position can
    ///      hold is a listed, factory-canonical CuratorVault.
    function _buildContainmentChain() internal {
        tm = new SrkMockTransmuter(IERC20(address(usdc)), IERC20(address(cdt)), FEE_WAD);
        extVenue = new MockExternalVenue(IERC20(address(usdc)));
        dvImpl = new DeploymentVault4626();
        // Q89 merge (2026-11-15): this fixture was copied on `master` from the
        // pre-carry `ContainmentChainRecall` chain. The curator line replaced
        // that chain (factory with provenance stores, allocator auto-binding,
        // no canonical-coverage register, no manual `registerDeploymentVenue`).
        // The fixture below follows the curator-line chain; the test bodies
        // and their assertions are unchanged.
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        curatorAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));

        // `liquidationEngine_` MUST be the real engine: it becomes each vault's
        // immutable `onlyLiquidationEngine` principal.
        dvFactory = new DeploymentVaultFactory(
            OWNER,
            GOV,
            address(cdt),
            address(usdc),
            address(tm),
            address(engine),
            address(cdp),
            SELL_WALL
        );
        cvFactory = deployCuratorVaultFactory(address(dvFactory));

        vm.startPrank(OWNER);
        registry.initialize(REVDIST_SINK, address(cvFactory), address(this), address(curatorAllocator));
        registry.setTransmuter(address(tm));
        dvFactory.registerImplementation(IMPL_ID, address(dvImpl));
        cdt.mint(address(tm), 100_000_000e18); // Transmuter CDT inventory
        usdc.mint(SEEDER, DV_SEED);
        usdc.mint(ALICE, STAKE);
        cdp.setCuratorAllocator(address(curatorAllocator));
        curatorAllocator.setCdp(address(cdp));
        vm.stopPrank();

        vm.startPrank(SEEDER);
        usdc.approve(address(dvFactory), type(uint256).max);
        dvPaired = DeploymentVault4626(
            dvFactory.createVault(
                IMPL_ID, address(usdc), "dvUSD", "dvUSD", abi.encode(address(extVenue)), DV_SEED
            )
        );
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc), // asset() != cdt ⇒ redemptionExposed (HP-35)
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

        vm.startPrank(OWNER);
        cv.setCdpContract(address(cdp)); // `onlyLiquidationEngine` derives from Cdp
        cv.setCurator(CURATOR);
        cv.setIsAllocator(ALLOC, true);
        vm.stopPrank();
        // Curator line: the named curator must accept the role.
        vm.prank(CURATOR);
        cv.acceptCurator();

        vm.prank(CURATOR);
        cv.submitCap(address(dvPaired), 1_000_000e18); // a raise ⇒ timelocked
        // ONE time advance in the whole fixture, and it happens BEFORE any
        // position exists. Every test body therefore borrows and liquidates at
        // the SAME `block.timestamp`, so `_accruePosition` books ZERO interest
        // and the fee arithmetic below is exact rather than approximate.
        // (via_ir folds `block.timestamp` across repeated warps — see
        // `foundry-warp-cse-stale-timestamp`; one `skip` only.)
        skip(CV_TIMELOCK);
        cv.acceptCap(address(dvPaired)); // permissionless apply; also appends to withdrawQueue
        address[] memory q = new address[](1);
        q[0] = address(dvPaired);
        vm.prank(ALLOC);
        cv.setSupplyQueue(q);

        // Curator line: a vault is listed only once it is ownerless.
        vm.prank(OWNER);
        cv.renounceOwnership();
        registry.list(address(cv));

        // Curator line: an allocation into a paired vault needs the curator's
        // bond and bridge for that AUM (`InsufficientPairedBond` otherwise).
        {
            CuratorBondEscrow bondEscrow = CuratorBondEscrow(cvFactory.bondEscrowOf(address(cv)));
            uint256 bond = bondEscrow.requiredBondForAum(STAKE * 2);
            uint256 bridge = bondEscrow.requiredBridgeForAum(STAKE * 2);
            vm.prank(OWNER);
            usdc.mint(CURATOR, bond + bridge);
            vm.startPrank(CURATOR);
            usdc.approve(address(bondEscrow), bond + bridge);
            bondEscrow.contribute(bond);
            bondEscrow.contributeBridge(bridge);
            vm.stopPrank();
        }

        assertTrue(registry.isListed(address(cv)), "fixture: the CV is coverage-eligible");
        assertEq(cv.liquidationEngine(), address(engine), "fixture: LE derived from the Cdp");
    }

    // =================================================================
    // helpers
    // =================================================================

    struct Snap {
        uint256 debt;
        uint256 keeperColl;
        uint256 protoColl;
        uint256 cdpColl;
        uint256 posCollAmt;
        uint256 cvShares;
        uint256 cvPrincipal;
        uint256 allocPrincipal;
        uint256 dvShares;
        uint256 extVenueUsdc;
        uint256 escrowCdt;
    }

    function _snap(uint256 pid, MembraneToken token) internal view returns (Snap memory s) {
        s.debt = cdp.positionDebt(pid);
        s.keeperColl = token.balanceOf(KEEPER);
        s.protoColl = token.balanceOf(PROTO);
        s.cdpColl = token.balanceOf(address(cdp));
        (, uint256[] memory amts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        s.posCollAmt = amts.length == 0 ? 0 : amts[0];
        s.cvShares = cv.balanceOf(ALICE);
        s.cvPrincipal = cv.depositPrincipal(ALICE);
        s.allocPrincipal = curatorAllocator.principalOf(ALICE, address(cv));
        s.dvShares = dvPaired.balanceOf(address(cv));
        s.extVenueUsdc = usdc.balanceOf(address(extVenue));
        s.escrowCdt = cdt.balanceOf(address(esc));
    }

    /// @notice Park the borrower's capital in the CuratorVault and point the
    ///         position at it, so Step 1.5 has something to recall.
    function _allocateAndRegister(uint256 pid) internal {
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        // Curator line: the allocator binds the measured principal to the
        // position in the same transaction (no manual register call).
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();
        assertGt(cv.depositPrincipal(ALICE), 0, "fixture: borrower is in the CuratorVault");

        assertEq(cdp.deployedToLength(pid), 1, "fixture: exactly one recall pointer");
    }

    function _open(bytes32 denom, uint256 amount, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(denom, amount));
        cdp.increaseDebt(pid, denom, borrow);
        vm.stopPrank();
    }

    function _countTimerLogs(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            bytes32 t0 = logs[i].topics[0];
            if (
                t0 == LiquidationEngine.LiquidationTimerStarted.selector
                    || t0 == LiquidationEngine.LiquidationSavedByDelay.selector
                    || t0 == LiquidationEngine.LiquidationTimerCleared.selector
            ) ++n;
        }
    }

    /// @notice The caller + protocol fee the ordinary Step-9 machinery owes for
    ///         liquidating `recalled` of debt, in COLLATERAL units, written out
    ///         term-for-term against `LiquidationEngine._step9_feeTransfer`
    ///         (:1525-1584) and `_feeAmountForAsset` (:2336-2372).
    ///
    /// @dev    Every step uses `MembraneMath.mulRatio(a,b,c)`, which is
    ///         `OZMath.mulDiv` = floor(a*b/c). At these magnitudes (< 1e40)
    ///         plain `a * b / c` in uint256 is bit-identical, so the closed form
    ///         below reproduces the engine exactly:
    ///
    ///           collateralValue = price * collAmt / 1e18
    ///           repayValue      = creditPrice(1e18) * recalled / 1e18 = recalled
    ///           refLtv          = avgMaxLtv                 (instantMode ⇒ :1564-1566)
    ///           L_pre           = creditPrice * debtPre / collateralValue
    ///           callerRate      = (L_pre - refLtv) * 1e18 / L_pre   capped FEE_RAMP_CAP=2e17
    ///           stipend         = 20e18 * basefee / 5 gwei = 0      (vm.fee(0))
    ///           protocolRate    = engine.liqFee = 1e16
    ///           ratio[0]        = 1e18                      (single-asset position)
    ///           feeColl         = (rate * recalled / 1e18) * 1e18 / price
    ///
    ///         `_applyFeeCap` (:2304-2318) is a no-op here: total rate ~1.58%
    ///         against a repayValue two orders of magnitude under the collateral
    ///         value, so `totalEst <= collateralValue`.
    function _expectedFees(uint256 debtPre, uint256 collAmt, uint256 price, uint256 recalled)
        internal
        pure
        returns (uint256 callerFeeColl, uint256 protoFeeColl)
    {
        uint256 D = MembraneConstants.DECIMAL_FRACTIONAL;
        uint256 collateralValue = price * collAmt / D;
        uint256 lPre = debtPre * D / collateralValue;
        uint256 callerRate = lPre > STABLE_LTV ? (lPre - STABLE_LTV) * D / lPre : 0;
        if (callerRate > 2e17) callerRate = 2e17; // FEE_RAMP_CAP
        // Fee BASE = what an ordinary liquidation of this breach charges on: the
        // restore-to-borrow-LTV target at the pre-recall LTV
        // (`_getRepayQuantities`: debt x (L - B) / (L x (1 - B))), never more
        // than was actually recalled. Two-sided: a keeper wants the base to be
        // the whole recall (~3x); the borrower wants 0.
        uint256 borrowLtv = STABLE_LTV - MembraneConstants.BORROW_LTV_GAP;
        uint256 frac = ((lPre - borrowLtv) * D / lPre) * D / (D - borrowLtv);
        uint256 target = frac * debtPre / D;
        uint256 base = target < recalled ? target : recalled;
        require(base < recalled, "scenario must exercise the cap (target < recall)");
        callerFeeColl = (callerRate * base / D) * D / price;
        protoFeeColl = (ENGINE_LIQ_FEE * base / D) * D / price;
    }

    // =================================================================
    // 1. THE RULING — stable carry position, recall cures it, keeper paid
    // =================================================================

    /// @notice SCENARIO ARITHMETIC (all figures pre-fee, $ = oracle numeraire).
    ///
    ///   Position          10,000 USDS @ $1.00  = $10,000 collateral
    ///                     max LTV 90%, borrow LTV 87% (= 90% - BORROW_LTV_GAP)
    ///                     borrow 8,600 CDT     = 86% ✓ under the borrow cap
    ///   Carry leg         3,000 USDC parked in the CuratorVault, which supplies
    ///                     it down to the DeploymentVault and on into the
    ///                     external 4626. Registered as the position's ONLY
    ///                     recall pointer.
    ///
    ///   Price shock       USDS $1.00 -> $0.95  ⇒ collateral value $9,500
    ///                     L_pre = 8,600 / 9,500 = 90.526% > 90%  ⇒ the CDP's
    ///                     STEP 2b insolvency gate (Cdp.sol:2055) OPENS, and the
    ///                     zero-window asset means instantMode: liquidatable at
    ///                     the line, no timer, ever.
    ///
    ///   Step 1.5 recall   retrievable = min(depositPrincipal 3,000,
    ///                       _liquidCdtBounded = 3,000 * (1 - MAX_USAGE_FEE 5%)
    ///                       = 2,850)                              = 2,850 USDC
    ///                     transmuted paired->CDT at the mock's 1% usage fee
    ///                     ⇒ ~2,821.5 CDT actually delivered.
    ///                     (The test never hard-codes this: it MEASURES the
    ///                     engine's own `debtRepaid` and derives everything from
    ///                     it, so a rounding change in the 4626/Transmuter legs
    ///                     cannot make this test lie.)
    ///
    ///   Post-recall       debt ~5,778.5 / $9,500 = ~60.8% <= 90%  ⇒ CURED,
    ///                     Step 2 classifies `TimerStarted`, and the recall-only
    ///                     lane fires (LiquidationEngine.sol:1428-1453).
    ///   Post-FEE          fees ~47 USDS of 10,000 ⇒ collateral $9,455, LTV
    ///                     ~61.1%: comfortably under 90%, so `Cdp.liquidate`
    ///                     STEP 6 `_assertPositionSolventPostOp` (Cdp.sol:2211)
    ///                     passes with ~29 points of LTV to spare. That margin
    ///                     is deliberate — see the finding note at the bottom of
    ///                     this file.
    ///
    /// @dev N10 — WHICH WAY DOES AN ATTACKER WANT THE KEEPER FEE TO MOVE? A
    ///      KEEPER wants it UP: over-seizure from a borrower whose own venue
    ///      funds already cured the position. A BORROWER wants it at ZERO: then
    ///      no rational keeper ever sends the cure and the position sits past
    ///      its line, un-recallable AND un-liquidatable. Both sides are pinned
    ///      by the EXACT equality on the keeper balance below (not `> 0`), plus
    ///      the exact collateral-delta identity `seized == callerFee + protoFee`
    ///      that forbids anything leaking to a third party.
    function test_StableCarry_RecallCures_Commits_KeeperPaid_NoTimer_NoSeizure() public {
        uint256 pid = _open(USDS, COLLAT, BORROW);
        _allocateAndRegister(pid);

        // ---- preconditions: stable-only ⇒ zero window, real carry position.
        {
            (,,,, uint256 avgMaxLtv,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
            assertTrue(collateral.noDelay(USDS), "USDS is a no-delay listing (cap 96% > 90%)");
            assertEq(avgMaxLtv, STABLE_LTV, "max LTV 90%");
            assertEq(avgWindow, 0, "stable-only: NO delay window (this is what makes it instant)");
            assertFalse(
                engine.instantLiquidationMode(ALICE, pid),
                "not a borrower opt-in: instant mode is DERIVED from the zero window"
            );
            (, uint256 creditPrice,) = cdp.positionDebt(pid, ALICE);
            assertEq(creditPrice, 1e18, "fixture: credit price is the peg, so value == CDT units");
        }

        oracle.setPrice(USDS, DROP_PX);
        Snap memory b = _snap(pid, usdsToken);
        assertEq(b.debt, BORROW, "precondition: ZERO interest accrued (same block as the borrow)");
        assertEq(b.keeperColl, 0, "precondition: the keeper holds no USDS");
        assertEq(b.protoColl, 0, "precondition: the protocol sink holds no USDS");
        assertEq(b.posCollAmt, COLLAT, "precondition: full collateral on the position");
        {
            (,,,,,,, uint256 ltvPre,) = cdp.positionCollateral(pid, ALICE);
            assertGt(ltvPre, STABLE_LTV, "precondition: PAST the line, so a keeper may act");
            assertLe(
                ltvPre,
                STABLE_LTV + STABLE_LTV * WINDOW / 1e18,
                "precondition: still inside what a 4% band WOULD be (the control's regime)"
            );
        }

        // ================================================================
        // (a) the call does NOT revert.  Pre-fix this reverted
        //     `InstantModeNotLiquidatable`, discarding the completed recall.
        // ================================================================
        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // The engine's own account of what it did.
        (
            ,
            ,
            uint256 rRepaid,
            bool fullyLiquidated,
            bool valid,
            bool timerOnly,
            ,
            uint256[] memory remAmounts
        ) = engine.lastLiquidationResult();
        assertTrue(valid, "a SETTLEABLE result was stashed");
        assertFalse(timerOnly, "NOT the timer-only lane");
        assertFalse(fullyLiquidated, "position stays open");
        assertGt(rRepaid, 0, "vacuity guard: the recall actually moved CDT");

        Snap memory a = _snap(pid, usdsToken);

        // ================================================================
        // (b) debt fell by EXACTLY the recall — no double-count.
        //     `Cdp.liquidate` STEP 4.5 nets the venue recall out of the
        //     engine's `debtRepaid` (`cascadeRepaid = rRepaid -
        //     _recalledDebtThisLiq`, Cdp.sol:2170-2172). On this lane those two
        //     are the same number, so `_applyPartialLiquidation` must drain 0.
        //     If it drained again the delta would be 2x.
        //     TOLERANCE: none. Interest accrual is the only source of drift and
        //     it is zero by construction — the fixture's single `skip` happens
        //     before the position exists, so borrow and liquidate share one
        //     `block.timestamp` (asserted as `b.debt == BORROW` above).
        // ================================================================
        assertEq(b.debt - a.debt, rRepaid, "debt fell by exactly the recalled amount");
        assertGt(a.debt, 0, "a cure, not a close");

        // ================================================================
        // (c) the recall COMMITTED, and it traversed the whole chain.
        // ================================================================
        assertLt(a.cvShares, b.cvShares, "the borrower's CuratorVault shares were burned");
        assertLt(a.cvPrincipal, b.cvPrincipal, "and her cost basis reduced");
        assertLt(a.allocPrincipal, b.allocPrincipal, "allocator principal debited on recall");
        assertLt(a.dvShares, b.dvShares, "CHAIN BROKEN: the CV never pulled from its DeploymentVault");
        assertLt(a.extVenueUsdc, b.extVenueUsdc, "CHAIN BROKEN: value never left the external venue");
        assertEq(cdp.globalVenueBannedUntil(address(cv)), 0, "a served recall must not ban the vault");
        assertEq(cdp.deployedToLength(pid), 1, "still exactly one recall pointer");

        // ================================================================
        // (d) THE KEEPER IS PAID — exactly, in collateral, both directions;
        //     and NOTHING reached the LiqQueue / escrow.
        // ================================================================
        (uint256 callerFee, uint256 protoFee) = _expectedFees(b.debt, COLLAT, DROP_PX, rRepaid);
        assertGt(callerFee, 0, "vacuity guard: the Euler ramp pays at 90.5% against a 90% line");
        // Q89 merge: PR #35 deleted the protocol liqFee, so this leg is zero by
        // design. The exact-delta assertions below still pin the caller leg.
        assertEq(protoFee, 0, "the protocol liqFee is deleted: only the caller leg is paid");

        assertEq(a.keeperColl, callerFee, "KEEPER PAID: exactly the Step-9 caller fee, in collateral");
        assertEq(a.protoColl, protoFee, "protocol fee recipient paid exactly the static liqFee leg");
        assertEq(
            b.posCollAmt - a.posCollAmt,
            callerFee + protoFee,
            "collateral seized == keeper fee + protocol fee, and NOT ONE WEI MORE"
        );
        assertEq(
            b.cdpColl - a.cdpColl, callerFee + protoFee, "the CDP's lockbox moved exactly the fee"
        );
        assertEq(remAmounts.length, 1, "one surviving denom");
        assertEq(remAmounts[0], COLLAT - callerFee - protoFee, "engine-reported remainder agrees");

        // Steps 3-5 were SKIPPED (`if (!p.recallOnly)`, LiquidationEngine.sol:960-964):
        // no collateral entered the queue and no bid was consumed.
        assertEq(a.escrowCdt, b.escrowCdt, "LiqQueue bid was NOT consumed");
        assertEq(usdsToken.balanceOf(address(queue)), 0, "no collateral reached the LiqQueue");
        assertEq(usdsToken.balanceOf(address(esc)), 0, "no collateral reached the escrow");
        // (Step 5 is not separately asserted: `Cdp.sellWallRouter` is unwired in
        // this fixture, so `sellWallAbsorb` returns 0 and the sell wall is a
        // no-op on EVERY lane — an assertion there would be vacuous. The LiqQueue
        // above IS wired and IS funded, so it is the load-bearing skip oracle.)

        // ================================================================
        // (e) NO TIMER, and no timer event of any kind.
        // ================================================================
        assertFalse(engine.hasArmedTimer(ALICE, pid), "no armed timer");
        assertFalse(engine.isTimerActive(pid, ALICE), "no active timer");
        assertEq(_countTimerLogs(logs), 0, "no TimerStarted / SavedByDelay / TimerCleared emitted");

        // ================================================================
        // (f) no Disco lockout stamp — nothing entered the cascade, so there is
        //     no bad debt for depositors to absorb (and a borrower could
        //     otherwise steer the stamp). LiquidationEngine.sol:1010-1016.
        // ================================================================
        assertEq(
            engine.lastLiquidationTimestampForAsset(USDS),
            0,
            "recall-only lane must NOT stamp the Disco clock"
        );

        // ================================================================
        // (g) the position survives, solvent, back under its line.
        // ================================================================
        (bytes32[] memory assetsAfter, uint256[] memory amtsAfter,,,,,, uint256 ltvAfter,) =
            cdp.positionCollateral(pid, ALICE);
        assertEq(assetsAfter.length, 1, "position still holds its single stable denom");
        assertEq(assetsAfter[0], USDS, "and it is still USDS");
        assertEq(amtsAfter[0], COLLAT - callerFee - protoFee, "collateral reduced by the fee only");
        assertLe(ltvAfter, STABLE_LTV, "cured: post-call LTV is back under max LTV");
        assertGt(ltvAfter, 0, "vacuity guard: there is still debt to be under the line with");
    }

    // =================================================================
    // 2. CONTROL — the SAME scenario with a VOLATILE label
    // =================================================================

    /// @notice Same scenario, VOLATILE label (4% window). Owner rulings
    ///         2026-09-17: a recall that cures a volatile position "should get
    ///         paid but we shouldn't arm the timer of a healthy position". So
    ///         the outcome matches the stable run: recall commits, keeper paid
    ///         the same Step-9 fee (reference = max LTV — a recall is never
    ///         delayed by the window), nothing else seized, NO timer.
    ///         On master this call armed a delay timer on the now-healthy
    ///         position and paid the keeper nothing.
    function test_VolatileCarry_RecallCures_KeeperPaid_NoTimerOnHealthyPosition() public {
        uint256 pid = _open(VOL90, COLLAT, BORROW);
        _allocateAndRegister(pid);

        {
            (,,,, uint256 avgMaxLtv,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
            assertFalse(collateral.noDelay(VOL90), "asset is a default (delayed) listing");
            assertEq(avgMaxLtv, STABLE_LTV, "same max LTV as the stable run");
            assertEq(avgWindow, WINDOW, "and it keeps its 4% delay window");
        }

        oracle.setPrice(VOL90, DROP_PX);
        Snap memory b = _snap(pid, vol90Token);
        assertEq(b.debt, BORROW, "precondition: zero interest accrued");

        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        Snap memory a = _snap(pid, vol90Token);
        (,, uint256 rRepaid,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "settleable result, not the timer-only lane");
        assertGt(rRepaid, 0, "vacuity guard: the recall moved CDT");
        assertEq(b.debt - a.debt, rRepaid, "debt fell by exactly the recall");
        assertLt(a.cvShares, b.cvShares, "out of the borrower's own CuratorVault position");

        // No timer on a healthy position.
        assertFalse(engine.isTimerActive(pid, ALICE), "NO delay timer on a healthy position");
        assertFalse(engine.hasArmedTimer(ALICE, pid), "and none armed");
        assertEq(_countTimerLogs(logs), 0, "no timer events");

        // Keeper paid — exact, two-sided (keeper wants it UP, borrower wants 0).
        (uint256 callerFee, uint256 protoFee) = _expectedFees(b.debt, COLLAT, DROP_PX, rRepaid);
        assertGt(callerFee, 0, "vacuity guard");
        assertEq(a.keeperColl, callerFee, "KEEPER PAID exactly the Step-9 caller fee");
        assertEq(a.protoColl, protoFee, "protocol leg exact");
        assertEq(b.posCollAmt - a.posCollAmt, callerFee + protoFee, "and NOT ONE WEI MORE seized");
        assertEq(a.escrowCdt, b.escrowCdt, "LiqQueue bid NOT consumed");
        assertEq(engine.lastLiquidationTimestampForAsset(VOL90), 0, "no Disco stamp");

        (,,,,,,, uint256 ltvAfter,) = cdp.positionCollateral(pid, ALICE);
        assertLe(ltvAfter, STABLE_LTV, "cured");
    }
}

// =====================================================================
// FINDINGS NOTED WHILE TRACING THE RECALL-ONLY LANE END TO END.
// Recorded here rather than acted on — none of them is this file's subject.
//
// F-1  `Cdp.liquidate` STEP 6 can still revert the committed recall.
//      The recall-only lane sets `timerOnlyLane = false`, so
//      `_assertPositionSolventPostOp` (Cdp.sol:2211-2213 -> :4656-4658) runs on
//      the POST-FEE position. The engine cured the position measured on the
//      PRE-fee collateral (`_step2_collateralAssess` reads the snapshot before
//      Step 9 debits it, LiquidationEngine.sol:1319-1335), then Step 9 debits
//      `callerFee + protoFee` of collateral. A recall that cures the position by
//      LESS than the fee's own LTV impact therefore passes Step 2, gets billed
//      in Step 9, and is then reverted WHOLESALE by the CDP — reinstating
//      exactly the failure this lane exists to remove (recall discarded, every
//      retry identical). This test leaves ~29 LTV points of margin so it is not
//      the property under test; the boundary case is untested.
//
// F-2  [FIXED 2026-09-17: the recall-only lane now runs BEFORE SavedByDelay and
//      clears the stale timer — see test/Stream4/VenueRecall_InstantLane.t.sol
//      `test_StaleTimer_RecallCures_ClearsTimer_PaysKeeper`.]
//      The keeper is NOT paid when a stale timer is armed.
//      `_step2_collateralAssess`'s SavedByDelay branch (LiquidationEngine.sol:
//      1386-1405) is evaluated BEFORE the instant-mode branch (:1428). A
//      position with `hasTimer == true` whose recall cured it takes SavedByDelay
//      — early exit, timer-only, Step 9 never runs — so the recall commits and
//      the keeper is paid zero, contradicting the 2026-09-17 rule on a lane that
//      is reachable two ways: (i) a borrower arms a timer in delayed mode and
//      then calls the permissionless `engine.setInstantLiquidationMode(id, true)`
//      (borrower-callable — see test/Stream4/VenueRecall_InstantLane.t.sol:129-130),
//      and (ii) a position that held volatile collateral with an armed timer is
//      fully withdrawn and re-funded with stable collateral. Both turn "pay the
//      keeper" off at the borrower's discretion.
//
// F-3  The recall-only lane is indistinguishable in the stat ring buffer.
//      `_step7_claimUpdate` (LiquidationEngine.sol:2121-2132) appends a
//      `LiquidationEvent` with `outcome = Immediate` and `debtRepaid =
//      totalRepaid`, identical in shape to a real collateral seizure. Off-chain
//      analytics cannot tell "borrower's own venue funds cured it, nothing
//      seized" from "collateral was sold into the queue". `p.recallOnly` is not
//      surfaced anywhere — not in the stat, not in `lastLiquidationResult`, and
//      no dedicated event is emitted.
// =====================================================================
