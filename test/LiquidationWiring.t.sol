// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {UniswapV3SellWallRouter, ISwapRouter} from "../contracts/UniswapV3SellWallRouter.sol";
import {PositionCustody, IPositionCustody} from "../contracts/lib/PositionCustody.sol";
import {MockFiatToken} from "./mocks/MockFiatToken.sol";
import {MockGhostFreezeToken} from "./mocks/MockGhostFreezeToken.sol";
import {SeizureTransfer} from "../contracts/lib/SeizureTransfer.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ICdpBadDebtSink
} from "../contracts/interfaces/IPhaseD.sol";

// ---- mocks ----

contract LW_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) {
        return 0;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract LW_Disco is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;

    function queueAuction(bytes32, uint256 residual) external returns (uint256) {
        reservedTotal += residual;
        return residual;
    }
}

contract LW_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        return true;
    }
}

contract LW_DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

/// @notice Rate-based Uniswap V3 SwapRouter double used to exercise the REAL
///         `UniswapV3SellWallRouter` adapter end-to-end: pulls tokenIn from the
///         adapter (verifying its approval) and mints CDT to the recipient (the
///         CDP) at a settable rate, honoring `amountOutMinimum`.
contract LW_SwapRouter is ISwapRouter {
    MembraneToken public cdt;
    uint256 public rateFrac = 1e18; // CDT out per token in (DECIMAL_FRACTIONAL)

    constructor(MembraneToken cdt_) {
        cdt = cdt_;
    }

    function setRate(uint256 r) external {
        rateFrac = r;
    }

    function exactInput(ExactInputParams calldata p) external payable returns (uint256 out) {
        address tokenIn = address(bytes20(p.path[:20]));
        IERC20(tokenIn).transferFrom(msg.sender, address(this), p.amountIn);
        out = p.amountIn * rateFrac / 1e18;
        require(out >= p.amountOutMinimum, "STF");
        cdt.mint(p.recipient, out);
    }
}

contract LiquidationWiringTest is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    LiquidationEngine internal engine;
    LW_Oracle internal oracle;
    LW_Disco internal disco;
    MembraneToken internal cdt;
    MembraneToken internal atomToken;
    UniswapV3SellWallRouter internal adapter;
    LW_SwapRouter internal swapRouter;
    MockFiatToken internal usdc;
    PositionCustody internal custodyImpl;

    bytes32 internal constant USDC = bytes32("USDC");
    address internal constant TREASURY = address(0x7778);

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant LIQ = address(0x3333);
    address internal constant PROTOCOL = address(0x7777);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    MockGhostFreezeToken internal ghost;
    bytes32 internal constant GHOST = bytes32("GHOST");

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](3);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 1e16; // small  immediate liquidation
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[1].denom = USDC;
        genesis[1].temp_ltv = 9e17;
        genesis[1].max_threshold_to_delay = 1e16;
        genesis[1].oracle_source = address(0xFEED);
        genesis[1].enabled = true;
        // Custodied denom whose freeze-list ABI is UNKNOWN to the protocol —
        // the probe is blind; only the seizure transfer can reveal a freeze.
        genesis[2].denom = GHOST;
        genesis[2].temp_ltv = 7e17;
        genesis[2].max_threshold_to_delay = 1e16;
        genesis[2].oracle_source = address(0xFEED);
        genesis[2].enabled = true;

        collateral = new Collateral(OWNER, GOV, genesis);
        LW_DiscoStub discoStub = new LW_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        discoStub.setLtv(USDC, 9e17);
        discoStub.setLtv(GHOST, 7e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        usdc = new MockFiatToken("USD Coin", "USDC");
        ghost = new MockGhostFreezeToken("Ghost Freeze", "GHST");
        custodyImpl = new PositionCustody();
        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new LW_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(USDC, 1e18);
        oracle.setPrice(GHOST, 1e18);
        oracle.setPrice(CDT_DENOM, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 1_000_000e18,
            pending_revenue: 0,
            debt_cap: 10_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracle);
        cp.liqFee = 0;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction");

        engine = new LiquidationEngine(OWNER, GOV, 0, 1, CDT_DENOM);
        swapRouter = new LW_SwapRouter(cdt);
        // Real adapter: CDP -> adapter -> (V3) swapRouter -> CDT to CDP.
        adapter = new UniswapV3SellWallRouter(
            OWNER, GOV, address(cdp), address(oracle), address(swapRouter), CDT_DENOM, address(cdt)
        );

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(swapRouter)); // swap router mints proceeds
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        LW_Reserve mReserve = new LW_Reserve();
        disco = new LW_Disco();

        vm.startPrank(OWNER);
        cdp.initialize(
            address(0xA0C),      // auction (unused here)
            address(engine),     // liquidationEngine
            address(disco),      // ltvDisco
            address(oracle),     // oracle
            address(mReserve),   // revenueDistributor
            address(0),          // transmuterJunior
            address(0)           // transmuterSenior
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.registerSupplyCap(GHOST, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(USDC, address(usdc));
        cdp.setAssetToken(GHOST, address(ghost));
        cdp.setSellWallRouter(address(adapter));
        adapter.setSwapConfig(address(atomToken), ATOM, abi.encodePacked(address(atomToken), uint24(3000), address(cdt)));
        // USDC blacklist-isolation wiring.
        cdp.setUsdcCustodyImpl(address(custodyImpl));
        // No per-denom registration: CUSTODY IS DEFAULT-ON (owner ruling
        // 2026-09-18). ATOM, USDC and GHOST all have their ERC20 wired above,
        // so all three are custodied with no owner call.
        cdp.setProtocolTreasury(TREASURY);

        // Wire the engine to use the CDP as BOTH position view and fee extractor.
        engine.initialize(
            address(cdp),   // badDebtSink
            address(0),     // debtAuction
            address(cdp),   // feeExtractor
            address(0),     // liqQueue (skip queue  sell wall covers)
            address(cdp),   // positionView
            PROTOCOL,       // protocolFeeRecipient
            address(0)      // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(ATOM, IERC20(address(atomToken)));
        engine.setCollateralToken(USDC, IERC20(address(usdc)));
        engine.setCollateralToken(GHOST, IERC20(address(ghost)));
        vm.stopPrank();

        vm.startPrank(OWNER);
        atomToken.mint(ALICE, 1_000_000e18);
        vm.stopPrank();
        usdc.mint(ALICE, 1_000_000e18);
        ghost.mint(ALICE, 1_000_000e18);
        vm.prank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
    }

    function _openIndebted(uint256 atomAmt, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, atomAmt));
        cdp.increaseDebt(pid, ATOM, borrow);
        vm.stopPrank();
    }

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    // =====================================================================

    function test_Liquidate_SellWall_SeizesCollateralAndRepaysDebt() public {
        uint256 pid = _openIndebted(100e18, 50e18); // 100 ATOM @ $1 backs 50 CDT (LTV 50%)
        oracle.setPrice(ATOM, 6e17); // drop to $0.60  value 60, LTV 83% > 70%  insolvent
        swapRouter.setRate(6e17); // V3 pool pays $0.60 of CDT per ATOM

        uint256 debtBefore = cdp.positionDebt(pid);
        // FIXTURE UPDATE (default-on custody): 100 ATOM @ $1 is above
        // CUSTODY_VALUE_FLOOR, so this position was promoted into its own
        // clone on deposit and its ATOM never sat on `address(cdp)` at all.
        // Measuring the CDP here reads 0 both before and after, which would
        // make the `assertLt` vacuously false. The holder to measure is the
        // clone — the assertion itself ("collateral left the position's
        // custody") is unchanged.
        address custody = cdp.usdcCustodyOf(pid);
        assertTrue(custody != address(0), "fixture: the position is isolated");
        uint256 atomInCustodyBefore = atomToken.balanceOf(custody);
        assertGt(atomInCustodyBefore, 0, "fixture: the clone holds the collateral");
        uint256 cdtSupplyBefore = cdt.totalSupply();

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Debt was repaid (engine ran the real cascade: positionCollateral +
        // sell wall via the CDP).
        assertLt(cdp.positionDebt(pid), debtBefore, "debt reduced by liquidation");
        // ATOM left the position's custody (sold to the router + caller fee).
        assertLt(atomToken.balanceOf(custody), atomInCustodyBefore, "collateral seized from custody");
        // The V3 swap router pulled the ATOM from the adapter and minted CDT that
        // the CDP burned; net CDT supply change reflects the burn of proceeds.
        assertGt(atomToken.balanceOf(address(swapRouter)), 0, "collateral routed through the V3 swap");
        assertEq(atomToken.balanceOf(address(adapter)), 0, "adapter holds no residual collateral");
        // creditMinted (system debt ledger) dropped.
        assertLt(cdt.totalSupply(), cdtSupplyBefore + 1, "swap proceeds burned, not net-minted");
    }

    function test_Liquidate_FrozenUsdc_RealEngine_PreservesUsdc() public {
        // Mixed position: 50 ATOM + 100 USDC (custodied) backing 80 CDT.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 50e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 80e18);
        vm.stopPrank();
        swapRouter.setRate(1e18);

        // Circle freezes the USDC clone. Valued at 0, ATOM (50) < debt (80) ->
        // at-risk -> liquidatable through the REAL engine.
        usdc.blacklist(clone);

        uint256 debtBefore = cdp.positionDebt(pid);
        // FIXTURE UPDATE (default-on custody): ATOM is a wired denom too, so
        // `_reconcileCustody`'s PROMOTE branch migrated EVERY custodied denom
        // the position holds into the clone on deposit (50 ATOM @ $1 is above
        // CUSTODY_VALUE_FLOOR). The ATOM therefore never sat on `address(cdp)`
        // at all: measuring the CDP here reads 0 both before and after, which
        // makes the `assertLt` vacuously false. The holder to measure is the
        // clone — the assertion itself ("the engine seized the NON-frozen
        // collateral") is unchanged.
        uint256 atomInCloneBefore = atomToken.balanceOf(clone);
        assertGt(atomInCloneBefore, 0, "fixture: the clone holds the non-frozen ATOM");

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // *** Reconciliation invariants: the real engine liquidated the NON-frozen
        // collateral and PRESERVED the frozen USDC (never full-closed/orphaned). ***
        assertEq(usdc.balanceOf(clone), 100e18, "frozen USDC physically preserved in its clone");
        assertEq(cdp.usdcCustodyOf(pid), clone, "clone still attached to the position");
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "position open, holding only the frozen USDC");
        assertLt(atomToken.balanceOf(clone), atomInCloneBefore, "non-frozen ATOM seized by the engine");
        assertLt(cdp.positionDebt(pid), debtBefore, "debt reduced by the liquidation");
        // The preserved frozen USDC is now resolvable by the blacklist auction.
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "still frozen, pending the auction");
    }

    /// @dev Opens ATOM + custodied-GHOST position and pushes it LTV-insolvent
    ///      WITHOUT the probe seeing the freeze (ghost has no freeze-list ABI).
    function _openGhostPosition() internal returns (uint256 pid, address clone) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, 50e18));
        ghost.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(GHOST, 100e18));
        clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, GHOST, 80e18);
        vm.stopPrank();
        swapRouter.setRate(1e18);
        // ATOM $1 -> $0.10: collateral 5 + 100 = 105, debt 80 > 105 * ~0.7.
        oracle.setPrice(ATOM, 1e17);
    }

    function test_Liquidate_UnknownAbiFreeze_MarksObservedAndContinues() public {
        (uint256 pid, address clone) = _openGhostPosition();
        // Issuer freezes the clone — INVISIBLE to the AssetFreezeList probe.
        ghost.setFrozenHolder(clone, true);
        assertFalse(cdp.isPositionCollateralFrozen(pid), "probe is blind pre-liquidation");

        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // The freeze was DISCOVERED at the seizure transfer: cascade continued
        // on ATOM, skipped GHOST, marked it observed-frozen, preserved it.
        assertEq(ghost.balanceOf(clone), 100e18, "frozen GHOST physically preserved in its clone");
        assertTrue(cdp.observedFrozen(pid, GHOST), "engine-observed freeze recorded");
        assertTrue(cdp.isPositionCollateralFrozen(pid), "position now auctionable via observed flag");
        assertLt(cdp.positionDebt(pid), debtBefore, "cascade still repaid debt from seizable ATOM");
        // Position stays open holding the frozen GHOST entry.
        (,,,, uint256 clen,) = cdp.position(pid);
        assertGe(clen, 1, "position open with the frozen entry preserved");
        (address qClone, uint256 face,,) = cdp.quoteFrozenAuction(pid);
        assertEq(qClone, clone);
        assertEq(face, 100e18, "lot quoted at oracle value ($1 x 100)");
    }

    function test_Liquidate_RecipientBlocked_BubblesRevert_NoFalseMark() public {
        (uint256 pid, address clone) = _openGhostPosition();
        // The token blocks the CDP as RECIPIENT (clone -> cdp seizure leg
        // fails), but the clone itself is NOT frozen: the self-transfer probe
        // succeeds, so this must bubble as a normal revert — never classify.
        ghost.setBlockedRecipient(address(cdp), true);

        vm.prank(LIQ);
        vm.expectPartialRevert(SeizureTransfer.SeizureTransferFailed.selector);
        cdp.liquidate(pid, ALICE);

        assertFalse(cdp.observedFrozen(pid, GHOST), "recipient failure must never mark frozen");
        assertEq(ghost.balanceOf(clone), 100e18, "nothing seized");
    }

    function test_Withdraw_ClearsObservedFrozen_AfterUnfreeze() public {
        (uint256 pid, address clone) = _openGhostPosition();
        ghost.setFrozenHolder(clone, true);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertTrue(cdp.observedFrozen(pid, GHOST), "marked by the failed seizure");

        // Issuer un-freezes; owner repays and withdraws — the SUCCESSFUL
        // outbound transfer is the proof-of-unfrozen that clears the flag.
        ghost.setFrozenHolder(clone, false);
        uint256 debtLeft = cdp.positionDebt(pid);
        vm.startPrank(ALICE);
        cdt.approve(address(cdp), type(uint256).max);
        cdp.repay(pid, ALICE, debtLeft, GHOST);
        cdp.withdraw(pid, _funds(GHOST, 1e18));
        vm.stopPrank();

        assertFalse(cdp.observedFrozen(pid, GHOST), "successful withdraw cleared the observation");
        assertFalse(cdp.isPositionCollateralFrozen(pid), "no longer auctionable");
    }

    function test_Quote_OracleValued_AndCappedAtLiveCloneBalance() public {
        // Custodied USDC position, frozen via the PROBE-visible path.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 50e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        vm.stopPrank();
        usdc.blacklist(clone);

        // Oracle-valued: $2 x 100 USDC = 200 CDT face (was raw units before).
        oracle.setPrice(USDC, 2e18);
        (, uint256 face,,) = cdp.quoteFrozenAuction(pid);
        assertEq(face, 200e18, "lot priced at oracle value, not raw units");

        // Issuer destroys the frozen balance outright (destroyBlackFunds):
        // the quote must collapse to the DELIVERABLE amount — zero.
        deal(address(usdc), clone, 0);
        (, face,,) = cdp.quoteFrozenAuction(pid);
        assertEq(face, 0, "destroyed clone balance quotes nothing to auction");
    }

    function test_PositionCollateral_PricesFrozenAssetsConsistently() public {
        uint256 pid = _openIndebted(100e18, 50e18);
        (bytes32[] memory assets, uint256[] memory amounts,, uint256[] memory prices,,,, uint256 currentLtv, bool frozen)
        = cdp.positionCollateral(pid, ALICE);
        assertEq(assets.length, 1);
        assertEq(amounts[0], 100e18);
        assertEq(prices[0], 1e18);
        assertEq(currentLtv, 5e17, "50/100 = 50% LTV");
        assertFalse(frozen, "price-safe oracle  not frozen");
    }
}
