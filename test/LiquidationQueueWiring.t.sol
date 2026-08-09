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
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView
} from "../contracts/interfaces/IPhaseD.sol";

// ---- minimal cross-organ mocks ----

contract QW_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) {
        return 0;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract QW_Disco is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;

    function queueAuction(bytes32, uint256 residual) external returns (uint256) {
        reservedTotal += residual;
        return residual;
    }
}

contract QW_Oracle is IOracleMin {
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

contract QW_DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

/// @notice Real-CDP liquidation through the REAL LiqQueue (premium-slot bidding)
///         and the bad-debt cascade — the paths that were previously only
///         mock-tested. The sell wall is left off so the queue is isolated.
contract LiquidationQueueWiringTest is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    LiquidationEngine internal engine;
    LiqQueue internal queue;
    LiquidationEscrow internal esc;
    QW_Oracle internal oracle;
    QW_Disco internal disco;
    MembraneToken internal cdt;
    MembraneToken internal atomToken;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BIDDER = address(0x2222);
    address internal constant LIQ = address(0x3333);
    address internal constant PROTOCOL = address(0x7777);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 1e16; // immediate liquidation
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;

        collateral = new Collateral(OWNER, GOV, genesis);
        QW_DiscoStub discoStub = new QW_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new QW_Oracle();
        oracle.setPrice(ATOM, 1e18);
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

        // Real premium-slot queue. positionsContract = the ENGINE (the engine is
        // the caller of `liquidate`), NOT the CDP.
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(engine),
            osmosisProxyContract: address(0),
            waitingPeriod: 60,
            bidAsset: IERC20(address(cdt)),
            minimumBid: 1e18,
            maximumWaitingBids: 5000
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(queue));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue)); // queue burns consumed bids
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc)); // N4: the escrow performs the burn
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        QW_Reserve reserve = new QW_Reserve();
        disco = new QW_Disco();

        vm.startPrank(OWNER);
        cdp.initialize(
            address(0xA0C), address(engine), address(disco), address(oracle), address(reserve), address(0), address(0)
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        // sell wall OFF — isolate the queue.

        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor  (pullFee moves collateral CDP -> queue)
            address(queue), // liqQueue
            address(cdp), // positionView
            PROTOCOL, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(ATOM, IERC20(address(atomToken)));

        // positionsContract = the ENGINE (the actual caller of `liquidate`).
        queue.initialize(address(engine));
        queue.addQueue(ATOM, 10, 1e24, IERC20(address(atomToken)));
        vm.stopPrank();

        // Balances + approvals.
        vm.startPrank(OWNER);
        atomToken.mint(ALICE, 1_000_000e18);
        cdt.mint(BIDDER, 1_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        // Cache OUTSIDE the prank — a view read consumes it.
        address queueEscrow = address(queue.escrow());
        vm.prank(BIDDER);
        cdt.approve(queueEscrow, type(uint256).max);
    }

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    function _openIndebted(uint256 atomAmt, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, atomAmt));
        cdp.increaseDebt(pid, ATOM, borrow);
        vm.stopPrank();
    }

    // =====================================================================

    function test_Liquidate_Queue_BidderAbsorbsCollateral() public {
        // Deep bid book covers the whole repay target.
        vm.prank(BIDDER);
        uint256 bidId = queue.submitBid(ATOM, 0, 200e18, BIDDER); // premium 0, 200 CDT

        uint256 pid = _openIndebted(100e18, 50e18);
        oracle.setPrice(ATOM, 6e17); // $0.60 -> LTV 83% > 70% -> insolvent

        uint256 debtBefore = cdp.positionDebt(pid);
        uint256 cdtSupplyBefore = cdt.totalSupply();

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Queue consumed bidder CDT (burned) and repaid the position's debt.
        assertLt(cdp.positionDebt(pid), debtBefore, "debt repaid via the queue");
        assertLt(atomToken.balanceOf(address(cdp)), 100e18, "collateral seized from the CDP");
        assertLt(cdt.totalSupply(), cdtSupplyBefore, "consumed bid CDT burned (debt settled)");

        // Bidder claims the seized collateral by bid id (a partial draw allocates
        // per-bid via the sum/product snapshots, not the aggregate map).
        uint256 bidderAtomBefore = atomToken.balanceOf(BIDDER);
        uint256[] memory ids = new uint256[](1);
        ids[0] = bidId;
        vm.prank(BIDDER);
        queue.claimLiquidations(ATOM, ids);
        assertGt(atomToken.balanceOf(BIDDER) - bidderAtomBefore, 0, "bidder claimed liquidated collateral");
    }

    function test_Liquidate_QueueAuth_RevertsIfPositionsContractWrong() public {
        // Regression for the deploy-wiring bug: the queue authorizes its
        // `positionsContract`, and the ENGINE is the caller of `liquidate`. If
        // the queue were wired with positionsContract = CDP (as an earlier deploy
        // script did), the engine's call reverts NotPositionsContract.
        LiqQueue.Config memory bad = LiqQueue.Config({
            positionsContract: address(cdp), // WRONG: should be the engine
            osmosisProxyContract: address(0),
            waitingPeriod: 60,
            bidAsset: IERC20(address(cdt)),
            minimumBid: 1e18,
            maximumWaitingBids: 5000
        });
        LiquidationEscrow escBad = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue badQueue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), bad, address(escBad));
        escBad.setQueue(address(badQueue));
        vm.startPrank(OWNER);
        badQueue.initialize(address(cdp)); // WRONG: positionsContract = CDP, not engine
        badQueue.addQueue(ATOM, 10, 1e24, IERC20(address(atomToken)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(badQueue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(escBad));
        vm.stopPrank();

        // The engine is NOT badQueue.positionsContract -> liquidate reverts.
        vm.prank(BIDDER);
        cdt.approve(address(escBad), type(uint256).max);
        vm.prank(BIDDER);
        badQueue.submitBid(ATOM, 0, 200e18, BIDDER);

        // Call through the engine's interface directly to show the auth gate.
        vm.expectRevert(LiqQueue.NotPositionsContract.selector);
        vm.prank(address(engine));
        // mimics the engine's _step4 call shape; pre-funding omitted since auth
        // fails first.
        badQueue.liquidate(ATOM, 1e18, 1e18, ALICE);
        // sanity: the correctly-wired queue authorizes the engine.
        // (covered end-to-end by test_Liquidate_Queue_BidderAbsorbsCollateral)
    }

    function test_Liquidate_BadDebt_RoutesToCascade() public {
        // Thin bid book + no sell wall: the queue can't cover the debt, so the
        // residual is recorded as bad debt and routed through the cascade.
        vm.prank(BIDDER);
        queue.submitBid(ATOM, 0, 5e18, BIDDER); // only 5 CDT of bids

        uint256 pid = _openIndebted(100e18, 50e18);
        // Crash the price so the position is DEEPLY underwater: 100 ATOM * $0.04
        // = $4 of collateral against $50 of debt. A full liquidation seizes all
        // collateral (worth far less than the debt), the thin queue absorbs its
        // 5 CDT, and the remaining ~$45 is genuinely uncollateralized bad debt.
        // (Pre-C3-fix this used a mild $0.60 drop and relied on the queue's
        // over-seizure to drain a still-solvent position — the bug C3 fixed.)
        oracle.setPrice(ATOM, 4e16);

        uint256 reservedBefore = disco.reservedTotal();
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Residual debt (beyond the 5 CDT the queue absorbed) became bad debt and
        // flowed to the LtvDisco cascade leg.
        assertGt(disco.reservedTotal() - reservedBefore, 0, "residual bad debt routed to cascade");
    }
}
