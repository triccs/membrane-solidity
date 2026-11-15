// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../../contracts/TranchePotAdapter.sol";
import {ICollateral} from "../../contracts/interfaces/IPhaseD.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction
} from "../../contracts/interfaces/IPhaseD.sol";

contract E2E_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) { return 0; }
    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract E2E_Disco is ILtvDiscoQueueAuction {
    function queueAuction(bytes32, uint256 residual) external pure returns (uint256) { return residual; }
}

contract E2E_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    function setPrice(bytes32 a, uint256 p) external { prices[a] = p; }
    function getPrice(bytes32 a) external view returns (uint256, uint256) { return (prices[a], block.timestamp); }
    function isPriceSafe(bytes32) external pure returns (bool) { return true; }
}

contract E2E_DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;
    function setLtv(bytes32 a, uint256 v) external { ltvs[a] = v; }
    function queryAverageLTV(bytes32 a) external view returns (uint256) { return ltvs[a]; }
}

/// @notice Transmuter-side collateral stub (no onboarding lock). EXTERNAL to the
///         liquidation path under test: the CDP uses the REAL `Collateral`.
contract E2E_TrCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}
    function currentMaxLTV(bytes32) external pure returns (uint256) { return 0; }
    function isAssetInOnboarding(bytes32) external pure returns (bool) { return false; }
    function isValidCollateral(bytes32) external pure returns (bool) { return true; }
}

/// @title  Q68 end-to-end liquidation fixture: REAL Cdp -> LiquidationEngine ->
///         LiqQueue -> LiquidationEscrow / LqProfileRegistry -> Transmuter.
///         Oracle, disco and the sell wall are external stubs (sell wall OFF).
abstract contract Q68E2EFixture is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    LiquidationEngine internal engine;
    LiqQueue internal queue;
    LiquidationEscrow internal esc;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    E2E_Oracle internal oracle;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken internal atomToken;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant LIQ = address(0x3333);
    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");
    uint256 internal constant MIN_BID = 5e18; // DeployFullSystem LQ_MIN_BID
    uint256 internal constant BID = 50_000e18;
    uint256 internal actorSeq;

    /// @dev slot index of a premium in bp on the built grid.
    function _slot(uint256 bp) internal view virtual returns (uint256);
    function _maxSlot() internal view virtual returns (uint256);

    function _deployAll() internal {
        vm.warp(1 days);
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 1e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        collateral = new Collateral(OWNER, GOV, genesis);
        E2E_DiscoStub discoStub = new E2E_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        SystemDiscounts sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new E2E_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(CDT_DENOM, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 10_000_000e18,
            pending_revenue: 0,
            debt_cap: 100_000_000e18,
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
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction");

        engine = new LiquidationEngine(OWNER, GOV, 1, CDT_DENOM); // Q89 merge: PR #35 deleted the protocol-fee argument (it was 0 here)

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(new E2E_TrCollateral()),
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
            positionsContract: address(engine),
            osmosisProxyContract: address(0),
            waitingPeriod: 60,
            bidAsset: IERC20(address(cdt)),
            minimumBid: MIN_BID,
            maximumWaitingBids: 5000
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(queue));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        cdp.initialize(
            address(0xA0C), address(engine), address(new E2E_Disco()), address(oracle), address(new E2E_Reserve()),
            address(0), address(0)
        );
        cdp.registerSupplyCap(ATOM, 100_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        engine.initialize(address(cdp), address(0), address(cdp), address(queue), address(cdp), address(0));
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(ATOM, IERC20(address(atomToken)));
        queue.initialize(address(engine));
        registry.initialize(address(adapter));
        registry.setLiquidator(address(queue));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(queue));
        queue.setLqBackstop(address(registry), address(tr));
        queue.addQueue(ATOM, _maxSlot(), 1e24, IERC20(address(atomToken)));
        atomToken.mint(ALICE, 100_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
    }

    function _actor() internal returns (address a) {
        a = address(uint160(0xA0000000 + (++actorSeq)));
        vm.prank(OWNER);
        cdt.mint(a, 1e27);
    }

    function _escrowBid(uint256 slot, uint256 amount) internal returns (address u, uint256 id) {
        u = _actor();
        vm.prank(u);
        cdt.approve(address(esc), type(uint256).max);
        vm.prank(u);
        id = queue.submitBid(ATOM, slot, amount, address(0));
    }

    /// One Transmuter depositor (stake 2x amount) with `legs` VIRT legs at slot, slot+1, ...
    function _virtLeg(uint256 slot, uint256 amount, uint256 legs) internal returns (address u) {
        u = _actor();
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ATOM;
        j[0] = true;
        v[0] = 2 * amount;
        vm.prank(u);
        cdt.approve(address(tr), 2 * amount);
        vm.prank(u);
        tr.enterVault(u, 2 * amount, 0, a, j, v, bytes32(0));
        for (uint256 i = 0; i < legs; ++i) {
            vm.prank(u);
            tr.toggleLqBid(ATOM, true, ATOM, slot + i, amount);
        }
    }

    function _phyLeg(uint256 slot, uint256 amount, uint256 legs) internal returns (address u) {
        u = _actor();
        vm.prank(u);
        cdt.approve(address(esc), type(uint256).max);
        vm.prank(u);
        queue.depositForBidding(amount);
        for (uint256 i = 0; i < legs; ++i) {
            vm.prank(u);
            queue.electLeg(ATOM, slot + i, amount);
        }
    }

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// Open ALICE's position and push it under water (ATOM price drop).
    function _openUnderwater(uint256 atomAmt, uint256 borrow, uint256 newPrice) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, atomAmt));
        cdp.increaseDebt(pid, ATOM, borrow);
        vm.stopPrank();
        oracle.setPrice(ATOM, newPrice);
        vm.warp(block.timestamp + 61);
    }

    /// @dev Mark every organ cold, so a call measured inside one test pays the
    ///      cold-access costs a real transaction pays.
    function _cool() internal {
        vm.cool(address(cdp));
        vm.cool(address(engine));
        vm.cool(address(queue));
        vm.cool(address(esc));
        vm.cool(address(registry));
        vm.cool(address(tr));
        vm.cool(address(adapter));
        vm.cool(address(debt));
        vm.cool(address(cdt));
        vm.cool(address(atomToken));
        vm.cool(address(collateral));
        vm.cool(address(oracle));
    }

    /// One `Cdp.liquidate` call. Returns the gas of the top-level call.
    function _liq(uint256 pid) internal returns (uint256 gasUsed, uint256 repaid) {
        uint256 d0 = cdp.positionDebt(pid);
        _cool();
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        gasUsed = vm.lastCallGas().gasTotalUsed;
        uint256 d1 = cdp.positionDebt(pid);
        repaid = d0 > d1 ? d0 - d1 : 0;
    }

    function _log(string memory scen, uint256 a, uint256 b) internal pure {
        console2.log(string.concat("Q68E2E|", scen, "|", vm.toString(a), "|", vm.toString(b)));
    }

    // ------------------------------------------------------------ scenario setups
    function _setupS1() internal {
        _escrowBid(_slot(100), BID);
        _escrowBid(_slot(200), BID);
        _escrowBid(_slot(300), BID);
        _escrowBid(_slot(500), BID);
        _escrowBid(_slot(800), BID);
        _virtLeg(_slot(200), BID, 1);
        _virtLeg(_slot(500), BID, 1);
        _phyLeg(_slot(300), BID, 1);
    }

    /// R55: every slot holds one escrowed bid, one VIRT leg and one PHY leg at
    /// the minimum bid. Real depth sits behind them at the top slot.
    function _setupR55() internal {
        uint256 n = _maxSlot() + 1;
        for (uint256 p = 0; p < n; ++p) {
            _escrowBid(p, MIN_BID);
            _virtLeg(p, MIN_BID, 1);
            _phyLeg(p, MIN_BID, 1);
        }
        _escrowBid(_maxSlot(), 900_000e18);
    }

    /// Run `Cdp.liquidate` until the engine no longer holds a continuation
    /// timer. Returns the call count, the largest gas of one call, the total
    /// repaid and the caller's total collateral fee.
    function _liqToEnd(uint256 pid, uint256 maxCalls)
        internal
        returns (uint256 calls, uint256 maxGas, uint256 repaid, uint256 fee)
    {
        uint256 liqBefore = atomToken.balanceOf(LIQ);
        while (calls < maxCalls) {
            (uint256 g, uint256 r) = _liq(pid);
            ++calls;
            repaid += r;
            if (g > maxGas) maxGas = g;
            if (!engine.hasArmedTimer(ALICE, pid)) break;
            require(r != 0, "capped call made no progress");
        }
        fee = atomToken.balanceOf(LIQ) - liqBefore;
    }
}
