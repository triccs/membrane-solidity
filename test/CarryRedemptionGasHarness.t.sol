// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {CuratorRegistry, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {DeploymentVaultBase} from "../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";
import {deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract CarryGasToken is ERC20 {
    constructor(string memory name_) ERC20(name_, name_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Test-only lower-bound benchmark. This deliberately carries no
///      production authorization policy and is never registered under the
///      production implementation id.
contract CarryGasFastPathDeploymentVault is DeploymentVault4626 {
    function benchmarkVenueWithdraw(uint256 amount) external returns (uint256 received) {
        received = _venueWithdraw(amount);
    }
}

/// @dev Test-only journal-composition stimulus. It preserves max-liquidity
///      bounds, share burn, principal retirement, and measured payout while
///      deliberately allowing a loss receipt to reach the outer carry ledger.
///      It is not a proposed production fast path and encodes no authorization
///      policy.
contract CarryGasComposedDeploymentVault is DeploymentVault4626 {
    function maxWithdraw(address owner_) public view override returns (uint256) {
        return convertToAssets(balanceOf(owner_));
    }

    function withdraw(uint256 assets, address receiver, address owner_)
        public
        override
        nonReentrant
        returns (uint256 shares)
    {
        if (receiver != msg.sender || owner_ != msg.sender) revert ReceiverMustBeSender();
        uint256 maxA = maxWithdraw(owner_);
        if (assets > maxA) revert ERC4626ExceededMaxWithdraw(owner_, assets, maxA);
        shares = previewWithdraw(assets);
        _burn(owner_, shares);
        _reducePrincipal(owner_, assets);
        _payout(receiver, assets);
        emit WithdrawnForUser(owner_, assets, shares);
        emit Withdraw(msg.sender, receiver, owner_, assets, shares);
    }
}

contract CarryGasBurningViewDeploymentVault is DeploymentVault4626 {
    function maxWithdraw(address) public view override returns (uint256) {
        uint256 x;
        while (gasleft() > 100) {
            x = uint256(keccak256(abi.encode(x)));
        }
        revert(string(abi.encode(x)));
    }
}

contract CarryGasRevenueSink is IRevDistRevenueRouter {
    uint256 public recorded;
    IERC20 public paired;

    function setPaired(IERC20 paired_) external {
        require(address(paired) == address(0), "wired");
        paired = paired_;
    }

    function recordRevenue(bytes32, uint256 amount) external {
        recorded += amount;
    }

    function recordPairedRevenue(uint256 amount) external {
        require(paired.transferFrom(msg.sender, address(this), amount), "paired pull");
        recorded += amount;
    }
}

contract CarryGasDrawSeam is ITransmuterDrawTracker {
    CarryGasToken public immutable cdt;
    CarryGasToken public immutable paired;
    uint256 public cumulativePairedDeposited = type(uint128).max;
    uint256 public cumulativePairedSwappedIn;
    uint256 public seniorRefillEscrow;
    CuratorRegistry public registry;

    constructor(CarryGasToken cdt_, CarryGasToken paired_) {
        cdt = cdt_;
        paired = paired_;
    }

    function setRegistry(CuratorRegistry registry_) external {
        require(address(registry) == address(0), "wired");
        registry = registry_;
    }

    function drawForVault(uint256 cdtIn) external returns (uint256 pairedOut) {
        cdt.transferFrom(msg.sender, address(this), cdtIn);
        pairedOut = cdtIn;
        paired.mint(msg.sender, pairedOut);
    }

    function retireForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        paired.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn;
        cdt.mint(msg.sender, cdtOut);
    }

    function convertRecallForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        paired.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn;
        cdt.mint(msg.sender, cdtOut);
    }

    function liveVaultExposure(address vault) external view returns (uint256) {
        return registry.redemptionExposure(vault);
    }

    function transmute(bool cdtIn, uint256 amount, address recipient) external returns (uint256 received, uint256 fee) {
        address to = recipient == address(0) ? msg.sender : recipient;
        if (cdtIn) {
            cdt.transferFrom(msg.sender, address(this), amount);
            paired.mint(to, amount);
        } else {
            paired.transferFrom(msg.sender, address(this), amount);
            cdt.mint(to, amount);
            cumulativePairedSwappedIn += amount;
        }
        return (amount, 0);
    }

    function drawnOf(address) external pure returns (uint256) {
        return 0;
    }

    function retiredOf(address) external pure returns (uint256) {
        return 0;
    }

    function currentUtilizationFeeWad() external pure returns (uint256) {
        return 0;
    }

    function pairedAsset() external view returns (address) {
        return address(paired);
    }

    function pairedAssetDecimals() external view returns (uint8) {
        return paired.decimals();
    }

    function pairedScale() external pure returns (uint256) {
        return 1;
    }

    function route(RedemptionEngine engine, address lender, uint256 amount, uint256 minOut, uint256 maxVaults)
        external
        returns (uint256 served, uint256 unused)
    {
        cdt.transferFrom(lender, address(this), amount);
        cdt.approve(address(engine), amount);
        uint256 canonicalServed;
        (served, canonicalServed, unused) = engine.routeRedemption(lender, amount, minOut, maxVaults);
        require(canonicalServed == served, "18-decimal scale mismatch");
        if (unused != 0) cdt.transfer(lender, unused);
    }

    function recordVaultRedemption(address vault, uint256 amount) external {
        uint256 exposure = registry.redemptionExposure(vault);
        registry.syncRedemptionExposure(vault, amount < exposure ? exposure - amount : 0);
    }
}

contract CarryGasAllocator {
    CuratorRegistry public immutable registry;
    CarryGasToken public immutable pairedAsset;
    address public cdp;

    constructor(CuratorRegistry registry_, CarryGasToken pairedAsset_) {
        registry = registry_;
        pairedAsset = pairedAsset_;
    }

    function pairedAssetDecimals() external view returns (uint8) {
        return pairedAsset.decimals();
    }

    function pairedScale() external pure returns (uint256) {
        return 1;
    }

    function setCdp(address cdp_) external {
        require(cdp == address(0), "wired");
        cdp = cdp_;
    }

    function allocate(CuratorVault vault, uint256 amount, address receiver) external returns (uint256 shares) {
        IERC20 token = IERC20(vault.asset());
        token.transferFrom(msg.sender, address(this), amount);
        token.approve(address(vault), amount);
        shares = vault.deposit(amount, receiver);
        registry.creditAum(address(vault), amount);
    }

    function onSharesBurned(address, uint256, uint256) external pure {}
}

contract CarryGasCdpSeam {
    address public immutable curatorAllocator;
    address public immutable liquidationEngine;

    constructor(address allocator_, address engine_) {
        curatorAllocator = allocator_;
        liquidationEngine = engine_;
    }

    function venueCoverageClaimedBy(address, address) external pure returns (uint256) {
        return 0;
    }

    function accrue(address, uint256[] calldata) external pure {}
}

/// @notice Gas and correlated-failure harness for the production share-only
///         CuratorVault -> ownerless DeploymentVault4626 redemption chain.
abstract contract CarryRedemptionGasHarnessBase is Test {
    using stdStorage for StdStorage;

    uint256 internal constant TIMELOCK = 1 days;
    uint256 internal constant DV_SEED = 10_000e18;
    uint256 internal constant PER_CHILD = 1000e18;
    uint256 internal constant GAS_SCENARIO_RATE_WAD = 1e15;
    uint256 internal constant KEEPER_SCENARIO_RATE_WAD = 1e17;
    bytes32 internal constant IMPL_ID = bytes32("erc4626");
    bytes32 internal constant TEST_FAST_IMPL_ID = bytes32("test-fast-4626");
    bytes32 internal constant TEST_COMPOSED_IMPL_ID = bytes32("test-composed-4626");

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant CREATOR = address(0xC0DE);
    address internal constant DEPOSITOR = address(0xD3903);
    address internal constant LENDER = address(0x1E4DE2);
    address internal constant KEEPER = address(0x4EEE);

    CarryGasToken internal cdt;
    CarryGasToken internal paired;
    CarryGasDrawSeam internal draw;
    CarryGasRevenueSink internal revenue;
    CuratorVaultFactory internal cvFactory;
    DeploymentVaultFactory internal dvFactory;
    DeploymentVault4626 internal dvImplementation;
    CuratorRegistry internal registry;
    RedemptionEngine internal engine;
    CarryGasAllocator internal allocator;
    CarryGasCdpSeam internal cdp;

    event RedemptionGas(uint256 indexed children, uint256 gasUsed, uint256 served, uint256 calls);

    function setUp() public {
        vm.warp(30 days);
        cdt = new CarryGasToken("CDT");
        paired = new CarryGasToken("USDC");
        draw = new CarryGasDrawSeam(cdt, paired);
        revenue = new CarryGasRevenueSink();
        revenue.setPaired(IERC20(address(paired)));
        // Artifact deployment keeps the harness bytecode below the 30m test
        // transaction limit without replacing any production contract.
        registry = CuratorRegistry(
            vm.deployCode("CuratorRegistry.sol:CuratorRegistry", abi.encode(OWNER, GOV, IERC20(address(cdt))))
        );
        draw.setRegistry(registry);
        engine = RedemptionEngine(
            vm.deployCode(
                "RedemptionEngine.sol:RedemptionEngine",
                abi.encode(address(registry), address(cdt), address(paired), address(draw))
            )
        );
        allocator = new CarryGasAllocator(registry, paired);
        cdp = new CarryGasCdpSeam(address(allocator), address(engine));
        allocator.setCdp(address(cdp));

        dvImplementation = DeploymentVault4626(vm.deployCode("DeploymentVault4626.sol:DeploymentVault4626"));
        dvFactory = DeploymentVaultFactory(
            vm.deployCode(
                "DeploymentVaultFactory.sol:DeploymentVaultFactory",
                abi.encode(
                    OWNER,
                    GOV,
                    address(cdt),
                    address(paired),
                    address(draw),
                    address(engine),
                    address(cdp),
                    address(0x50AA)
                )
            )
        );
        cvFactory = deployCuratorVaultFactory(address(dvFactory));

        vm.startPrank(OWNER);
        registry.initialize(address(revenue), address(cvFactory), address(engine), address(allocator));
        registry.setTransmuter(address(draw));
        dvFactory.registerImplementation(IMPL_ID, address(dvImplementation));
        vm.stopPrank();

        paired.mint(CREATOR, 1_000_000e18);
        paired.mint(DEPOSITOR, 1_000_000e18);
        cdt.mint(LENDER, 1_000_000e18);
    }

    function _children(uint256 count)
        internal
        returns (DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
    {
        return _children(count, IMPL_ID);
    }

    function _children(uint256 count, bytes32 implId)
        internal
        returns (DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
    {
        dvs = new DeploymentVault4626[](count);
        venues = new MockExternalVenue[](count);
        vm.startPrank(CREATOR);
        paired.approve(address(dvFactory), type(uint256).max);
        for (uint256 i; i < count; ++i) {
            venues[i] = new MockExternalVenue(IERC20(address(paired)));
            dvs[i] = DeploymentVault4626(
                dvFactory.createVault(
                    implId, address(paired), "carry-child", "carry-child", abi.encode(address(venues[i])), DV_SEED
                )
            );
            assertEq(DeploymentVaultBase(address(dvs[i])).owner(), address(0), "child owner not renounced");
            assertTrue(DeploymentVaultBase(address(dvs[i])).upgradesRenounced(), "child upgrade not renounced");
            assertTrue(dvFactory.isFactoryVault(address(dvs[i])), "child missing factory provenance");
        }
        vm.stopPrank();
    }

    function _build(uint256 count, bool tailOnly, bool idleOnly)
        internal
        returns (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
    {
        return _build(count, tailOnly, idleOnly, GAS_SCENARIO_RATE_WAD);
    }

    function _build(uint256 count, bool tailOnly, bool idleOnly, uint256 rateWad)
        internal
        returns (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
    {
        return _build(count, tailOnly, idleOnly, rateWad, IMPL_ID);
    }

    function _build(uint256 count, bool tailOnly, bool idleOnly, uint256 rateWad, bytes32 implId)
        internal
        returns (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
    {
        return _buildWithDeposit(
            count,
            tailOnly,
            idleOnly,
            rateWad,
            implId,
            tailOnly ? PER_CHILD : count * PER_CHILD,
            bytes32(count),
            TIMELOCK,
            14 days
        );
    }

    function _buildWithDeposit(
        uint256 count,
        bool tailOnly,
        bool idleOnly,
        uint256 rateWad,
        bytes32 implId,
        uint256 depositAmount,
        bytes32 salt,
        uint256 capWait,
        uint256 postDepositWait
    ) internal returns (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) {
        // The harness measures the redemption path, not factory deployment.
        // Keeping fixture construction out of gas accounting also lets the
        // ten-child case run under the production 30m block-gas profile.
        vm.pauseGasMetering();
        (dvs, venues) = _children(count, implId);
        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(paired),
            name: "carry-gas-cv",
            symbol: "carry-gas-cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revenue),
            timelock: TIMELOCK,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(cvFactory.createCuratorVault(params, salt)));

        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();

        for (uint256 i; i < count; ++i) {
            vm.prank(CURATOR);
            vault.submitCap(address(dvs[i]), PER_CHILD);
        }
        vm.warp(vm.getBlockTimestamp() + capWait);
        address[] memory queue = new address[](count);
        for (uint256 i; i < count; ++i) {
            vault.acceptCap(address(dvs[i]));
            queue[i] = address(dvs[i]);
        }
        address[] memory supplyQueue = queue;
        if (idleOnly) {
            supplyQueue = new address[](0);
        } else if (tailOnly) {
            supplyQueue = new address[](1);
            supplyQueue[0] = address(dvs[count - 1]);
        }
        vm.prank(CURATOR);
        vault.setSupplyQueue(supplyQueue);
        vm.prank(OWNER);
        vault.renounceOwnership();
        assertEq(vault.owner(), address(0), "CV owner not renounced");
        assertTrue(cvFactory.isFactoryVault(address(vault)), "CV admission provenance missing");
        registry.list(address(vault));

        vm.prank(CURATOR);
        vault.declareProtocolRate(rateWad);

        ICuratorBondEscrow bondEscrow = ICuratorBondEscrow(cvFactory.bondEscrowOf(address(vault)));
        uint256 requiredBond = bondEscrow.requiredBondForAum(depositAmount);
        uint256 requiredBridge = bondEscrow.requiredBridgeForAum(depositAmount);
        vm.startPrank(CREATOR);
        paired.approve(address(bondEscrow), requiredBond + requiredBridge);
        bondEscrow.contribute(requiredBond);
        bondEscrow.contributeBridge(requiredBridge);
        vm.stopPrank();

        vm.startPrank(DEPOSITOR);
        paired.approve(address(allocator), depositAmount);
        allocator.allocate(vault, depositAmount, DEPOSITOR);
        vm.stopPrank();
        if (idleOnly) {
            vm.prank(CURATOR);
            vault.setSupplyQueue(queue);
        }
        vm.prank(address(draw));
        registry.syncRedemptionExposure(address(vault), depositAmount);
        assertTrue(registry.inRedemptionSet(address(vault)), "CV absent from redemption index");
        // Legacy gas cases measure a mature interval. Chronology-sensitive
        // regressions can keep the deposit timestamp and advance explicitly.
        vm.warp(vm.getBlockTimestamp() + postDepositWait);
        vm.resumeGasMetering();
    }

    function _coolRedemption(CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues)
        internal
    {
        vm.cool(address(engine));
        vm.cool(address(registry));
        vm.cool(address(vault));
        vm.cool(address(cvFactory.curatorIncentiveFacet()));
        vm.cool(address(cvFactory.curatorIncentiveFacet().redemptionFacet()));
        vm.cool(cvFactory.carryLedgerOf(address(vault)));
        vm.cool(address(cdt));
        vm.cool(address(paired));
        vm.cool(cvFactory.bondEscrowOf(address(vault)));
        vm.cool(address(draw));
        vm.cool(address(dvImplementation));
        for (uint256 i; i < dvs.length; ++i) {
            vm.cool(address(dvs[i]));
            vm.cool(address(venues[i]));
        }
    }

    /// @dev Seed the exact cold storage nodes read by `_firstMaturityAfter`
    ///      for the largest timestamp-distinct deque reachable inside the
    ///      seven-day maturity horizon: one positive top-up per second. The
    ///      sparse write is a gas-path fixture only; the cumulative endpoints
    ///      encode the same equal-sized lot series without performing 604,800
    ///      setup transactions. Slots are pinned to the production ledger's
    ///      storage-layout gate (maturity array/head/tail/base/mature = 16..21).
    function _seedMaximumMaturitySearchPath(CuratorCarryLedger ledger, uint256 live, uint64 firstTimestamp)
        internal
        returns (uint256 firstLot)
    {
        uint256 count = 7 days;
        firstLot = live / count;
        assertGt(firstLot, 0, "fixture lacks one positive unit per second");

        vm.store(address(ledger), bytes32(uint256(16)), bytes32(count));
        vm.store(address(ledger), bytes32(uint256(17)), bytes32(0));
        vm.store(address(ledger), bytes32(uint256(18)), bytes32(count));
        vm.store(address(ledger), bytes32(uint256(19)), bytes32(0));
        vm.store(address(ledger), bytes32(uint256(20)), bytes32(0));
        vm.store(address(ledger), bytes32(uint256(21)), bytes32(0));

        uint256 data = uint256(keccak256(abi.encode(uint256(16))));
        uint256 cutoff = firstTimestamp;
        uint256 low;
        uint256 high = count;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            uint64 timestamp = firstTimestamp + uint64(mid);
            vm.store(address(ledger), bytes32(data + 3 * mid), bytes32(uint256(timestamp)));
            if (timestamp <= cutoff) low = mid + 1;
            else high = mid;
        }

        uint256 last = count - 1;
        uint64 lastTimestamp = firstTimestamp + uint64(last);
        uint256 remainder = live - firstLot * count;
        uint256 timestampSum = count * uint256(firstTimestamp) + count * last / 2;
        uint256 cumulativeTimestampAmount = firstLot * timestampSum + remainder * uint256(lastTimestamp);

        vm.store(address(ledger), bytes32(data), bytes32(uint256(firstTimestamp)));
        vm.store(address(ledger), bytes32(data + 1), bytes32(firstLot));
        vm.store(address(ledger), bytes32(data + 2), bytes32(firstLot * uint256(firstTimestamp)));
        vm.store(address(ledger), bytes32(data + 3 * last), bytes32(uint256(lastTimestamp)));
        vm.store(address(ledger), bytes32(data + 3 * last + 1), bytes32(live));
        vm.store(address(ledger), bytes32(data + 3 * last + 2), bytes32(cumulativeTimestampAmount));
    }

    function _engineRedeem(
        CuratorVault vault,
        DeploymentVault4626[] memory dvs,
        MockExternalVenue[] memory venues,
        uint256 amount,
        bool cold
    ) internal returns (uint256 served, uint256 unused, uint256 gasUsed) {
        vm.prank(LENDER);
        cdt.approve(address(draw), amount);
        if (cold) _coolRedemption(vault, dvs, venues);
        vm.startPrank(LENDER);
        uint256 beforeGas = gasleft();
        (served, unused) = draw.route(engine, LENDER, amount, 0, 32);
        gasUsed = beforeGas - gasleft();
        vm.stopPrank();
    }

    function _assertHealthyScale(uint256 count, bool enforceAspirationalTargets) internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(count, false, false, GAS_SCENARIO_RATE_WAD);
        (uint256 served, uint256 unused, uint256 gasUsed) = _engineRedeem(vault, dvs, venues, count * PER_CHILD, true);
        emit RedemptionGas(count, gasUsed, served, 1);
        emit log_named_uint("real ownerless children", count);
        emit log_named_uint("engine redemption gas", gasUsed);
        emit log_named_uint("paired served first call", served);
        emit log_named_uint("CDT refunded first call", unused);
        assertEq(served + unused, count * PER_CHILD, "CDT conservation");
        uint256 firstServed = served;
        assertLt(
            gasUsed,
            engine.RATE_CHECKPOINT_GAS() + engine.SERVICE_GAS() + engine.POST_SERVICE_GAS() + 100_000,
            "outer route exceeded checkpoint, service and post-service envelope"
        );
        uint256 totalServed = served;
        uint256 calls = 1;
        while (unused != 0 && calls < count) {
            uint256 nextGas;
            (served, unused, nextGas) = _engineRedeem(vault, dvs, venues, unused, false);
            assertGt(served, 0, "healthy continuation made no progress");
            totalServed += served;
            ++calls;
            emit log_named_uint("continuation redemption gas", nextGas);
            emit log_named_uint("continuation paired served", served);
        }
        emit log_named_uint("engine redemption calls", calls);
        assertEq(totalServed, count * PER_CHILD, "deferred healthy liquidity did not complete");
        assertEq(unused, 0, "healthy liquidity remained deferred after bounded continuations");
        assertEq(paired.balanceOf(LENDER), totalServed, "lender settlement delta");
        for (uint256 i; i < count; ++i) {
            assertEq(vault.venueRedemptionRetryAt(address(dvs[i])), 0, "healthy child mislabeled");
        }
        if (!enforceAspirationalTargets) return;
        if (count == 10) {
            assertGe(firstServed, 5 * PER_CHILD, "first call served fewer than five healthy children");
            assertLe(calls, 2, "ten healthy children required more than two calls");
        } else {
            assertEq(firstServed, count * PER_CHILD, "healthy scale deferred unexpectedly");
        }
        if (count == 1) assertLt(gasUsed, 525_000, "one-child cold redemption gas ceiling");
        if (count == 5) assertLt(gasUsed, 1_100_000, "five-child cold redemption gas ceiling");
    }

    function _assertIdleLiquidityControl(bool enforceAspirationalTarget) internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(10, false, true, GAS_SCENARIO_RATE_WAD);
        assertEq(paired.balanceOf(address(vault)), 10 * PER_CHILD, "idle fixture deployed liquidity");
        for (uint256 i; i < 10; ++i) {
            assertEq(dvs[i].balanceOf(address(vault)), 0, "idle fixture owns child shares");
        }

        (uint256 served, uint256 unused, uint256 gasUsed) = _engineRedeem(vault, dvs, venues, 10 * PER_CHILD, true);
        emit RedemptionGas(10, gasUsed, served, 1);
        emit log_named_uint("ten-child idle-liquidity gas", gasUsed);
        assertEq(served, 10 * PER_CHILD, "idle liquidity did not fully serve");
        assertEq(unused, 0, "idle liquidity unexpectedly refunded CDT");
        assertEq(paired.balanceOf(LENDER), 10 * PER_CHILD, "idle lender settlement delta");
        assertEq(paired.balanceOf(address(vault)), 0, "idle liquidity remained after service");
        for (uint256 i; i < 10; ++i) {
            assertEq(dvs[i].balanceOf(address(vault)), 0, "idle path touched child shares");
            assertEq(vault.venueRedemptionRetryAt(address(dvs[i])), 0, "idle path timed out child");
        }
        if (enforceAspirationalTarget) assertLt(gasUsed, 300_000, "idle-liquidity route gas ceiling");
    }

    function _assertCorrelatedFailuresAreVenueLocal(bool enforceAspirationalTarget) internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(10, false, false, GAS_SCENARIO_RATE_WAD);
        bytes memory quote = abi.encodeCall(IERC4626.maxWithdraw, (address(vault)));
        for (uint256 i; i < 3; ++i) {
            vm.mockCallRevert(address(dvs[i]), quote, bytes("quote revert"));
        }
        for (uint256 i = 3; i < 6; ++i) {
            vm.mockCall(address(dvs[i]), quote, hex"01");
        }
        for (uint256 i = 6; i < 9; ++i) {
            vm.mockCall(address(dvs[i]), quote, abi.encode(PER_CHILD));
            vm.mockCall(
                address(dvs[i]),
                abi.encodeCall(IERC4626.withdraw, (PER_CHILD, address(vault), address(vault))),
                abi.encode(uint256(0))
            );
        }

        cdt.mint(address(engine), PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), PER_CHILD);
        _coolRedemption(vault, dvs, venues);
        uint256 stipend = engine.SERVICE_GAS();
        uint256 served;
        uint256 calls;
        uint256 totalGas;
        while (served == 0 && calls < 4) {
            vm.prank(address(engine));
            uint256 beforeGas = gasleft();
            (bool ok, bytes memory ret) = address(vault).call{gas: stipend}(
                abi.encodeCall(CuratorVault.serveRedemption, (PER_CHILD, PER_CHILD, LENDER))
            );
            totalGas += beforeGas - gasleft();
            if (!ok) emit log_bytes(ret);
            assertTrue(ok, "bounded correlated walk reverted");
            served = abi.decode(ret, (uint256));
            ++calls;
        }
        emit RedemptionGas(10, totalGas, served, calls);
        emit log_named_uint("correlated-wave stipend", stipend);
        emit log_named_uint("correlated-wave gas", totalGas);
        emit log_named_uint("correlated-wave calls", calls);
        assertEq(served, PER_CHILD, "healthy tail never served");
        for (uint256 i; i < 9; ++i) {
            assertGt(vault.venueRedemptionRetryAt(address(dvs[i])), block.timestamp, "failed child not isolated");
        }
        assertEq(vault.venueRedemptionRetryAt(address(dvs[9])), 0, "healthy tail mislabeled");
        if (enforceAspirationalTarget) assertLt(totalGas, 600_000, "correlated nine-failure gas ceiling");
    }

    function _assertGasTailCursorReachesHealthyTail(uint256 stipend) internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(10, true, false, GAS_SCENARIO_RATE_WAD);
        cdt.mint(address(engine), PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), PER_CHILD);
        _coolRedemption(vault, dvs, venues);

        uint256 served;
        uint256 calls;
        uint256 totalGas;
        while (served == 0 && calls < 10) {
            vm.prank(address(engine));
            uint256 beforeGas = gasleft();
            (bool ok, bytes memory ret) = address(vault).call{gas: stipend}(
                abi.encodeCall(CuratorVault.serveRedemption, (PER_CHILD, PER_CHILD, LENDER))
            );
            totalGas += beforeGas - gasleft();
            assertTrue(ok, "bounded cursor walk reverted");
            served = abi.decode(ret, (uint256));
            ++calls;
        }
        emit RedemptionGas(10, totalGas, served, calls);
        emit log_named_uint("cursor service stipend", stipend);
        emit log_named_uint("cursor calls", calls);
        emit log_named_uint("cursor cumulative gas", totalGas);
        assertGt(calls, 1, "fixture did not exercise continuation");
        for (uint256 i; i < 10; ++i) {
            assertEq(vault.venueRedemptionRetryAt(address(dvs[i])), 0, "honest child mislabeled");
        }
        assertEq(served, PER_CHILD, "healthy tail starved");
    }

    function _assertJournalFailureRollsBackWithoutVenueTimeout() internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs,) = _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        address ledger = cvFactory.carryLedgerOf(address(vault));
        uint256 batchCountBefore = ICuratorCarryLedger(ledger).withdrawalBatchCount();
        bytes32 batchZeroBefore = ICuratorCarryLedger(ledger).withdrawalBatchHash(0);
        (,, uint256 basisBefore) = CuratorCarryLedger(ledger).venueState(address(dvs[0]));
        uint256 pendingLossBefore = vault.pendingCuratorLoss();
        vm.mockCallRevert(
            ledger, abi.encodeWithSelector(ICuratorCarryLedger.recordVenueWithdrawalBatch.selector), bytes("journal")
        );
        uint256 sharesBefore = dvs[0].balanceOf(address(vault));
        uint256 vaultPairedBefore = paired.balanceOf(address(vault));
        cdt.mint(address(engine), PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), PER_CHILD);
        vm.prank(address(engine));
        (bool ok,) = address(vault).call{gas: engine.SERVICE_GAS()}(
            abi.encodeCall(CuratorVault.serveRedemption, (PER_CHILD, PER_CHILD, LENDER))
        );
        assertFalse(ok, "journal failure did not revert the CV atomically");
        assertEq(dvs[0].balanceOf(address(vault)), sharesBefore, "journal failure retained venue burn");
        assertEq(paired.balanceOf(address(vault)), vaultPairedBefore, "journal failure retained paired proceeds");
        assertEq(vault.venueRedemptionRetryAt(address(dvs[0])), 0, "journal failure mislabeled venue timeout");
        (,, uint256 basisAfter) = CuratorCarryLedger(ledger).venueState(address(dvs[0]));
        assertEq(basisAfter, basisBefore, "journal failure retired authenticated basis");
        assertEq(vault.pendingCuratorLoss(), pendingLossBefore, "journal failure queued loss");
        assertEq(
            ICuratorCarryLedger(ledger).withdrawalBatchCount(), batchCountBefore, "journal failure committed batch"
        );
        assertEq(
            ICuratorCarryLedger(ledger).withdrawalBatchHash(0), batchZeroBefore, "journal failure changed batch hash"
        );
    }

    function _assertGasDeferralAdvancesPositiveHeadWithoutFailure() internal {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(2, false, false, GAS_SCENARIO_RATE_WAD);
        address ledger = cvFactory.carryLedgerOf(address(vault));
        uint256 batchCountBefore = ICuratorCarryLedger(ledger).withdrawalBatchCount();
        cdt.mint(address(engine), 2 * PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), 2 * PER_CHILD);
        _coolRedemption(vault, dvs, venues);

        vm.prank(address(engine));
        (bool firstOk,) = address(vault).call{gas: 650_000}(
            abi.encodeCall(CuratorVault.serveRedemption, (PER_CHILD, PER_CHILD, LENDER))
        );
        assertTrue(firstOk, "gas deferral reverted instead of returning bounded service");
        assertEq(vault.venueRedemptionRetryAt(address(dvs[0])), 0, "gas deferral mislabeled positive head");
        assertEq(ICuratorCarryLedger(ledger).withdrawalBatchCount(), batchCountBefore, "gas deferral entered journal");

        vm.mockCallRevert(address(dvs[1]), abi.encodeCall(IERC4626.maxWithdraw, (address(vault))), bytes("second-head"));
        vm.prank(address(engine));
        (bool secondOk,) = address(vault).call{gas: 450_000}(
            abi.encodeCall(CuratorVault.serveRedemption, (PER_CHILD, PER_CHILD, LENDER))
        );
        assertTrue(secondOk, "cursor continuation reverted");
        assertGt(
            vault.venueRedemptionRetryAt(address(dvs[1])), block.timestamp, "cursor did not advance to second head"
        );
        assertEq(vault.venueRedemptionRetryAt(address(dvs[0])), 0, "continuation mislabeled deferred head");
    }

    function _assertSuccessfulFirstLossThenFailedViewStillCommits() internal {
        CarryGasComposedDeploymentVault composedImplementation = new CarryGasComposedDeploymentVault();
        CarryGasBurningViewDeploymentVault burningViewImplementation = new CarryGasBurningViewDeploymentVault();
        vm.prank(OWNER);
        dvFactory.registerImplementation(TEST_COMPOSED_IMPL_ID, address(composedImplementation));
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(2, false, false, GAS_SCENARIO_RATE_WAD, TEST_COMPOSED_IMPL_ID);
        address ledger = cvFactory.carryLedgerOf(address(vault));
        uint256 batchCountBefore = ICuratorCarryLedger(ledger).withdrawalBatchCount();
        (,, uint256 firstBasisBefore) = CuratorCarryLedger(ledger).venueState(address(dvs[0]));
        (,, uint256 secondBasisBefore) = CuratorCarryLedger(ledger).venueState(address(dvs[1]));

        // The first child burns the full claim but the external venue returns
        // only half of the recalled slice, realizing a genuine principal loss.
        // The second child's bounded view then consumes its allowance and
        // fails before the already-staged first fact is committed.
        venues[0].setDeliverBps(5000);
        bytes32 implementationSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        vm.store(address(dvs[1]), implementationSlot, bytes32(uint256(uint160(address(burningViewImplementation)))));
        cdt.mint(address(engine), 2 * PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), 2 * PER_CHILD);
        _coolRedemption(vault, dvs, venues);
        vm.cool(address(composedImplementation));
        vm.cool(address(burningViewImplementation));

        uint256 stipend = engine.SERVICE_GAS();
        vm.prank(address(engine));
        uint256 beforeGas = gasleft();
        (bool ok, bytes memory ret) = address(vault).call{gas: stipend}(
            abi.encodeCall(CuratorVault.serveRedemption, (2 * PER_CHILD, 2 * PER_CHILD, LENDER))
        );
        uint256 gasUsed = beforeGas - gasleft();
        assertTrue(ok, "staged first-loss plus failed view exhausted outer journal reserve");
        uint256 served = abi.decode(ret, (uint256));
        assertGt(served, 0, "first child did not exercise successful service");
        assertLt(served, firstBasisBefore, "first child did not realize a loss");

        (,, uint256 firstBasisAfter) = CuratorCarryLedger(ledger).venueState(address(dvs[0]));
        (,, uint256 secondBasisAfter) = CuratorCarryLedger(ledger).venueState(address(dvs[1]));
        assertEq(firstBasisAfter, 0, "first staged fact was not committed");
        assertEq(secondBasisAfter, secondBasisBefore, "failed view changed second basis");
        assertEq(ICuratorCarryLedger(ledger).withdrawalBatchCount(), batchCountBefore + 1, "first fact missing");
        assertEq(vault.pendingCuratorLoss(), firstBasisBefore - served, "first-loss queue mismatch");
        assertEq(vault.venueRedemptionRetryAt(address(dvs[0])), 0, "successful child was falsely timed out");
        assertGt(vault.venueRedemptionRetryAt(address(dvs[1])), block.timestamp, "failed view lacked venue timeout");
        emit log_named_uint("successful-loss then failed-view gas", gasUsed);
    }

    function _assertCuratorSettlementKeeperIsUnpaid() internal {
        (CuratorVault vault,, MockExternalVenue[] memory venues) = _build(1, false, false, KEEPER_SCENARIO_RATE_WAD);
        vm.warp(block.timestamp + 365 days);
        paired.mint(address(venues[0]), 200e18);
        venues[0].accrueYield(200e18);

        uint256 keeperPaired = paired.balanceOf(KEEPER);
        uint256 keeperCdt = cdt.balanceOf(KEEPER);
        vm.prank(KEEPER);
        uint256 paid = vault.settleProtocolPayment();
        assertGt(paid, 0, "permissionless settlement made no payment");
        assertEq(paired.balanceOf(KEEPER), keeperPaired, "curator keeper unexpectedly paid paired asset");
        assertEq(cdt.balanceOf(KEEPER), keeperCdt, "curator keeper unexpectedly paid CDT");
    }
}

contract CarryRedemptionHealthyGasHarnessTest is CarryRedemptionGasHarnessBase {
    using stdStorage for StdStorage;

    /// @dev Class detector for bounded checkpoint liveness: first maturity is
    ///      the cold compound transition that simultaneously expires the
    ///      bootstrap band and inserts newly eligible AUM into the rate tree.
    function test_Gas_ScanFreeFirstMaturityCheckpointPersistentColdState() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        _coolRedemption(vault, dvs, venues);
        vm.cool(registry.rateIndex());

        uint256 beforeGas = gasleft();
        registry.checkpointVaultRate(address(vault), 1);
        uint256 checkpointGas = beforeGas - gasleft();

        emit log_named_uint("persistent cold first-maturity checkpoint gas", checkpointGas);
        assertLt(checkpointGas, engine.RATE_CHECKPOINT_GAS(), "checkpoint stipend lacks measured headroom");
        assertEq(registry.redemptionBucketIndexOf(address(vault)), 0, "expired bootstrap publishes ordinary band");
    }

    /// @dev Instance regression: the lender-facing engine route must not wrap
    ///      that valid first-maturity transition as `RateCheckpointFailed`.
    ///      The still-open 200k child-recall architecture may return unused CDT;
    ///      this assertion pins checkpoint liveness and exact conservation only.
    function test_Regression_FirstMaturityCheckpointDoesNotRevertEngineRoute() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);

        (uint256 served, uint256 unused,) = _engineRedeem(vault, dvs, venues, PER_CHILD, true);

        assertEq(served + unused, PER_CHILD, "first-maturity route lost lender CDT");
        assertGt(served, 0, "first-maturity route lost available idle service");
        assertEq(registry.ordinaryRate(address(vault)), 0, "expired bootstrap ordinary rate remained live");
    }

    /// @dev Fixed-cap class detector at the natural cardinality bound. A
    ///      seven-day horizon can contain at most 604,800 timestamp-distinct
    ///      lots, so the production binary search performs at most twenty cold
    ///      probes. This composes that read path with lazy phi expiry and the
    ///      first matured lot rather than extrapolating from the one-lot case.
    function test_Gas_MaximumMaturityCardinalityWithPhiExpiryFitsCheckpointFrame() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);

        // Rewind the fixture's measurement-only maturity warp. Stage an active
        // highest-band phi rank while avoidance-eligible exposure is still
        // zero, so the measured checkpoint must release phi and perform the
        // first positive avoidance-tree insertion in the same transition.
        uint64 incidentAt = uint64(block.timestamp - 14 days);
        vm.warp(incidentAt);
        uint256 highestRate = registry.MAX_BUCKET_INDEX() * registry.BUCKET_WIDTH_WAD();
        stdstore.target(address(registry)).sig(registry.phiRankRate.selector).with_key(address(vault))
            .checked_write(highestRate);
        stdstore.target(address(registry)).sig(registry.phiLockUntil.selector).with_key(address(vault))
            .checked_write(uint256(incidentAt) + 12 hours);
        registry.pokeRank(address(vault));
        assertEq(registry.redemptionBucketIndexOf(address(vault)), registry.MAX_BUCKET_INDEX());
        (, uint256 indexedBefore,,,) = CuratorRateIndex(registry.rateIndex()).vaultState(address(vault));
        assertEq(indexedBefore, 0, "premature exposure was indexed into avoidance");

        uint64 checkpointAt = incidentAt + uint64(7 days);
        vm.warp(checkpointAt);
        CuratorCarryLedger ledger = CuratorCarryLedger(cvFactory.carryLedgerOf(address(vault)));
        uint256 firstLot = _seedMaximumMaturitySearchPath(ledger, PER_CHILD, incidentAt);
        (uint256 live, uint256 mature, uint256 maturing,) = ledger.maturityStateAt(checkpointAt);
        assertEq(live, PER_CHILD, "synthetic maximum changed live exposure");
        assertEq(mature, firstLot, "exact-boundary first lot did not mature");
        assertEq(maturing, PER_CHILD - firstLot, "maximum deque lost maturing exposure");

        _coolRedemption(vault, dvs, venues);
        uint256 beforeGas = gasleft();
        registry.checkpointVaultRate(address(vault), 1);
        uint256 checkpointGas = beforeGas - gasleft();

        emit log_named_uint("maximum-cardinality plus phi-expiry checkpoint gas", checkpointGas);
        assertEq(registry.phiRankRate(address(vault)), 0, "expired phi rank remained live");
        (, uint256 indexedAfter,,,) = CuratorRateIndex(registry.rateIndex()).vaultState(address(vault));
        assertGt(indexedAfter, 0, "first matured lot was not indexed into avoidance");
        assertLt(checkpointGas, engine.RATE_CHECKPOINT_GAS(), "maximum reachable search exceeds checkpoint stipend");
    }

    function test_Gas_TestOnlyRawVenueFastPathLowerBound() public {
        CarryGasFastPathDeploymentVault fastImplementation = new CarryGasFastPathDeploymentVault();
        vm.prank(OWNER);
        dvFactory.registerImplementation(TEST_FAST_IMPL_ID, address(fastImplementation));
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD, TEST_FAST_IMPL_ID);

        uint256 snapshot = vm.snapshotState();
        vm.cool(address(dvs[0]));
        vm.cool(address(fastImplementation));
        vm.cool(address(venues[0]));
        vm.cool(address(paired));
        vm.prank(address(vault));
        uint256 beforeGas = gasleft();
        dvs[0].withdraw(PER_CHILD, address(vault), address(vault));
        uint256 genericGas = beforeGas - gasleft();

        assertTrue(vm.revertToState(snapshot));
        vm.cool(address(dvs[0]));
        vm.cool(address(fastImplementation));
        vm.cool(address(venues[0]));
        vm.cool(address(paired));
        vm.prank(address(vault));
        beforeGas = gasleft();
        uint256 received = CarryGasFastPathDeploymentVault(address(dvs[0])).benchmarkVenueWithdraw(PER_CHILD);
        uint256 rawFastGas = beforeGas - gasleft();

        emit log_named_uint("generic DeploymentVault withdraw gas", genericGas);
        emit log_named_uint("test-only raw venue-withdraw gas", rawFastGas);
        emit log_named_uint("test-only raw venue received", received);
        assertEq(received, PER_CHILD, "raw venue lower bound used unexpected liquidity");
        assertLt(rawFastGas, 190_000, "raw venue interaction exceeds child target");
        assertGt(genericGas, rawFastGas, "benchmark did not isolate wrapper overhead");
    }

    function test_Gas_HealthyOneRealOwnerlessChild() public {
        _assertHealthyScale(1, true);
    }

    function test_Gas_HealthyFiveRealOwnerlessChildren() public {
        _assertHealthyScale(5, true);
    }

    function test_Gas_GainBearingFiveFactRedemptionFitsExistingCeiling() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(5, false, false, GAS_SCENARIO_RATE_WAD);
        for (uint256 i; i < venues.length; ++i) {
            paired.mint(address(venues[i]), 100e18);
            venues[i].accrueYield(100e18);
        }

        cdt.mint(address(engine), 5 * PER_CHILD);
        vm.prank(address(engine));
        cdt.approve(address(vault), 5 * PER_CHILD);
        _coolRedemption(vault, dvs, venues);
        vm.prank(address(engine));
        uint256 beforeGas = gasleft();
        uint256 served = vault.serveRedemption(5 * PER_CHILD, 5 * PER_CHILD, LENDER);
        uint256 gasUsed = beforeGas - gasleft();
        CuratorCarryLedger ledger = CuratorCarryLedger(cvFactory.carryLedgerOf(address(vault)));
        emit log_named_uint("gain-bearing five-fact redemption gas", gasUsed);
        emit log_named_uint("raw observation lots", ledger.rawObservationLotCount());
        assertEq(served, 5 * PER_CHILD, "healthy gain-bearing children did not serve the requested amount");
        assertEq(ledger.rawObservationLotCount(), 5, "positive receipt omitted or duplicated");
        assertLt(gasUsed, 2_460_000, "gain-bearing five-fact journal exceeded existing ceiling");
    }

    function test_Gas_HealthyTenRealOwnerlessChildren() public {
        _assertHealthyScale(10, true);
    }

    function test_Gas_TenChildrenIdleLiquidityServesWithoutVenueDrain() public {
        _assertIdleLiquidityControl(true);
    }

    function test_Correctness_HealthyOneRealOwnerlessChild() public {
        _assertHealthyScale(1, false);
    }

    function test_Correctness_HealthyFiveRealOwnerlessChildrenCompleteByContinuation() public {
        _assertHealthyScale(5, false);
    }

    function test_Correctness_HealthyTenRealOwnerlessChildrenCompleteByContinuation() public {
        _assertHealthyScale(10, false);
    }

    function test_Correctness_IdleLiquidityConservesWithoutVenueDrain() public {
        _assertIdleLiquidityControl(false);
    }

    function test_Regression_SupportedNestedMaxWithdrawFitsMeasuredOuterViewBudget() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        _coolRedemption(vault, dvs, venues);
        uint256 beforeGas = gasleft();
        (bool ok, bytes memory ret) =
            address(dvs[0]).staticcall{gas: 80_000}(abi.encodeCall(IERC4626.maxWithdraw, (address(vault))));
        uint256 used = beforeGas - gasleft();
        emit log_named_uint("supported nested maxWithdraw gas", used);
        assertTrue(ok, "supported nested maxWithdraw exceeded measured outer view budget");
        assertEq(abi.decode(ret, (uint256)), PER_CHILD, "supported nested liquidity degraded to an idle-only quote");
        assertGt(used, 40_000, "regression no longer proves the former 40k cap was insufficient");
    }
}

contract CarryRedemptionFailureHarnessTest is CarryRedemptionGasHarnessBase {
    function test_CorrelatedRealChildren_RevertMalformedAndZeroProgressAreVenueLocal() public {
        _assertCorrelatedFailuresAreVenueLocal(true);
    }

    function test_Correctness_CorrelatedFailuresRemainVenueLocalAtServiceStipend() public {
        _assertCorrelatedFailuresAreVenueLocal(false);
    }

    function test_GasTailCursor_RealEmptyHeadsEventuallyReachHealthyTail() public {
        _assertGasTailCursorReachesHealthyTail(450_000);
    }

    function test_Correctness_RealEmptyHeadsReachHealthyTailAtServiceStipend() public {
        _assertGasTailCursorReachesHealthyTail(engine.SERVICE_GAS());
    }

    function test_JournalFailure_RollsBackVenueWithoutTimeout() public {
        _assertJournalFailureRollsBackWithoutVenueTimeout();
    }

    function test_GasDeferral_PositiveHeadAdvancesWithoutTimeoutOrJournal() public {
        _assertGasDeferralAdvancesPositiveHeadWithoutFailure();
    }

    function test_ComposedSuccessfulFirstLossThenFailedViewStillCommits() public {
        _assertSuccessfulFirstLossThenFailedViewStillCommits();
    }
}

contract CarryRedemptionKeeperHarnessTest is CarryRedemptionGasHarnessBase {
    function test_Keeper_CuratorSettlementIsPermissionlessButCurrentlyUnpaid() public {
        _assertCuratorSettlementKeeperIsUnpaid();
    }
}

contract CarryRedemptionMaturationAllocationTest is CarryRedemptionGasHarnessBase {
    /// @dev Exercise the engine's checkpoint/reindex retry, rather than only
    ///      publishing maturity through a direct Registry call.
    function test_Regression_MaturationBandMoveStillServicesBothVaults() public {
        (CuratorVault first,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 40e18, bytes32("draw-mature-first"), 8 days, 0);
        uint256 firstDepositAt = vm.getBlockTimestamp();
        vm.warp(firstDepositAt + 5 days);
        (CuratorVault second,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 60e18, bytes32("draw-mature-second"), TIMELOCK, 0);
        vm.warp(firstDepositAt + 7 days);
        uint256 bootstrapBand = registry.redemptionBucketIndexOf(address(first));
        assertEq(registry.redemptionBucketIndexOf(address(second)), bootstrapBand, "initial bands differ");
        assertEq(registry.redemptionBucketAum(bootstrapBand), 100e18, "initial live AUM mismatch");

        vm.expectCall(
            address(registry), abi.encodeWithSignature("checkpointVaultRate(address,uint256)", address(first), 1), 1
        );
        vm.expectCall(
            address(registry), abi.encodeWithSignature("checkpointVaultRate(address,uint256)", address(second), 1), 1
        );
        _assertTwoVaultDraw(first, second, 40e18, 60e18, 0, bootstrapBand);
        assertEq(registry.ordinaryRate(address(first)), 0, "older bootstrap did not expire during draw");
        assertGt(registry.ordinaryRate(address(second)), 0, "younger bootstrap expired early");
    }

    /// @dev Equal rates must allocate using live 40/60 exposure, including
    ///      actual payouts and exposure retirement for a partial draw.
    function test_Regression_SameBandLiveExposureServicesTwentyThirty() public {
        (CuratorVault first,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 40e18, bytes32("pro-rata-first"), 8 days, 0);
        uint256 firstDepositAt = vm.getBlockTimestamp();
        vm.warp(firstDepositAt + 4 days);
        (CuratorVault second,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 60e18, bytes32("pro-rata-second"), TIMELOCK, 0);
        vm.warp(firstDepositAt + 6 days);
        (uint256 firstLive,,, uint256 firstEligible) =
            CuratorCarryLedger(cvFactory.carryLedgerOf(address(first))).maturityStateAt(uint64(vm.getBlockTimestamp()));
        (uint256 secondLive,,, uint256 secondEligible) =
            CuratorCarryLedger(cvFactory.carryLedgerOf(address(second))).maturityStateAt(uint64(vm.getBlockTimestamp()));
        assertEq(firstLive, 40e18, "first live exposure mismatch");
        assertEq(secondLive, 60e18, "second live exposure mismatch");
        assertEq(firstEligible, uint256(40e18) * 6 / 7, "first eligibility did not age six days");
        assertEq(secondEligible, uint256(60e18) / 7, "second eligibility did not age one day");
        uint256 band = registry.redemptionBucketIndexOf(address(first));
        assertEq(registry.redemptionBucketIndexOf(address(second)), band, "initial live vault rates differ");
        registry.checkpointVaultRate(address(first), 1);
        registry.checkpointVaultRate(address(second), 1);
        assertEq(registry.redemptionBucketIndexOf(address(first)), band, "first bootstrap band moved early");
        assertEq(registry.redemptionBucketIndexOf(address(second)), band, "live vault rates differ");
        assertEq(registry.redemptionBucketAum(band), 100e18, "initial live AUM mismatch");

        _assertTwoVaultDraw(first, second, 20e18, 30e18, band, band);
        assertEq(registry.redemptionBucketAum(band), 50e18, "remaining live AUM mismatch");
    }

    function _assertTwoVaultDraw(
        CuratorVault first,
        CuratorVault second,
        uint256 firstServed,
        uint256 secondServed,
        uint256 firstBand,
        uint256 secondBand
    ) internal {
        uint256 amount = firstServed + secondServed;
        uint256 lenderCdtBefore = cdt.balanceOf(LENDER);
        uint256 lenderPairedBefore = paired.balanceOf(LENDER);
        uint256 firstPairedBefore = paired.balanceOf(address(first));
        uint256 secondPairedBefore = paired.balanceOf(address(second));
        uint256 firstExposureBefore = registry.redemptionExposure(address(first));
        uint256 secondExposureBefore = registry.redemptionExposure(address(second));
        vm.prank(LENDER);
        cdt.approve(address(draw), amount);
        // Pin the service bucket as well as amounts so rate reindexing is
        // observed during service, even when the draw empties both vaults.
        vm.expectEmit(true, false, false, true, address(engine));
        emit RedemptionEngine.VaultServed(address(first), firstBand, firstServed, firstServed, firstServed);
        vm.expectEmit(true, false, false, true, address(engine));
        emit RedemptionEngine.VaultServed(address(second), secondBand, secondServed, secondServed, secondServed);
        vm.prank(LENDER);
        (uint256 served, uint256 unused) = draw.route(engine, LENDER, amount, 0, 2);

        assertEq(served + unused, amount, "draw changed CDT conservation");
        assertEq(served, amount, "draw deferred serviceable liquidity");
        assertEq(unused, 0, "draw left unused CDT");
        assertEq(lenderCdtBefore - cdt.balanceOf(LENDER), amount, "lender CDT delta mismatch");
        assertEq(paired.balanceOf(LENDER) - lenderPairedBefore, amount, "lender payout mismatch");
        assertEq(firstPairedBefore - paired.balanceOf(address(first)), firstServed, "first vault payout mismatch");
        assertEq(secondPairedBefore - paired.balanceOf(address(second)), secondServed, "second vault payout mismatch");
        assertEq(
            registry.redemptionExposure(address(first)), firstExposureBefore - firstServed, "first exposure mismatch"
        );
        assertEq(
            registry.redemptionExposure(address(second)),
            secondExposureBefore - secondServed,
            "second exposure mismatch"
        );
        assertEq(cdt.balanceOf(address(engine)), 0, "engine retained CDT");
        assertEq(paired.balanceOf(address(engine)), 0, "engine retained paired assets");
    }

    /// @dev A vault reached again after its own band move reuses exactly one
    ///      successful checkpoint and still receives ordinary service.
    function test_Regression_SameVaultBandRetryUsesOneCheckpoint() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        assertEq(registry.redemptionBucketIndexOf(address(vault)), 10, "fixture did not start in bootstrap band");

        vm.expectCall(
            address(registry), abi.encodeWithSignature("checkpointVaultRate(address,uint256)", address(vault), 1), 1
        );
        (uint256 served, uint256 unused,) = _engineRedeem(vault, dvs, venues, PER_CHILD, true);

        assertEq(served + unused, PER_CHILD, "retry changed CDT conservation");
        assertGt(served, 0, "retry did not reach vault service");
        assertEq(registry.ordinaryRate(address(vault)), 0, "retry omitted expiry publication");
    }

    /// @dev The replacement left by swap-pop must receive its own checkpoint
    ///      after the first vault moves bands and is serviced.
    function test_Regression_ReplacementCandidateReceivesOwnCheckpoint() public {
        (CuratorVault first,,) = _buildWithDeposit(1, false, true, 0, IMPL_ID, 40e18, bytes32("retry-first"), 8 days, 0);
        (CuratorVault second,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 60e18, bytes32("retry-second"), 8 days, 0);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        assertEq(registry.redemptionBucketIndexOf(address(first)), 10, "first fixture band changed early");
        assertEq(registry.redemptionBucketIndexOf(address(second)), 10, "second fixture band changed early");

        vm.expectCall(
            address(registry), abi.encodeWithSignature("checkpointVaultRate(address,uint256)", address(first), 1), 1
        );
        vm.expectCall(
            address(registry), abi.encodeWithSignature("checkpointVaultRate(address,uint256)", address(second), 1), 1
        );
        vm.prank(LENDER);
        cdt.approve(address(draw), 100e18);
        vm.prank(LENDER);
        (uint256 served, uint256 unused) = draw.route(engine, LENDER, 100e18, 0, 2);

        assertEq(served + unused, 100e18, "replacement route changed CDT conservation");
        assertEq(served, 100e18, "replacement candidate did not complete service");
        assertEq(unused, 0, "replacement route left serviceable CDT idle");
        assertEq(registry.ordinaryRate(address(first)), 0, "first expiry was not published");
        assertEq(registry.ordinaryRate(address(second)), 0, "replacement expiry was not published");
    }

    /// @dev A maturity checkpoint may move a primary vault's rate band but
    ///      must keep its authenticated live exposure in the redemption index.
    function test_Regression_MaturationCheckpointPreservesLiveBucketAum() public {
        (CuratorVault first,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 40e18, bytes32("mature-first"), 8 days, 0);
        uint256 firstDepositAt = vm.getBlockTimestamp();

        vm.warp(firstDepositAt + 5 days);
        (CuratorVault second,,) =
            _buildWithDeposit(1, false, true, 0, IMPL_ID, 60e18, bytes32("mature-second"), TIMELOCK, 0);
        vm.warp(firstDepositAt + 7 days);

        CuratorCarryLedger firstLedger = CuratorCarryLedger(cvFactory.carryLedgerOf(address(first)));
        CuratorCarryLedger secondLedger = CuratorCarryLedger(cvFactory.carryLedgerOf(address(second)));
        (uint256 firstLive,,, uint256 firstEligible) = firstLedger.maturityStateAt(uint64(vm.getBlockTimestamp()));
        (uint256 secondLive,,, uint256 secondEligible) = secondLedger.maturityStateAt(uint64(vm.getBlockTimestamp()));
        assertEq(firstLive, 40e18, "first live exposure changed at maturity");
        assertEq(secondLive, 60e18, "second live exposure changed before maturity");
        assertEq(firstEligible, 40e18, "first exposure did not mature");
        assertEq(secondEligible, uint256(60e18) / 7, "second exposure did not age for one day");

        uint256 priorBand = registry.redemptionBucketIndexOf(address(first));
        assertEq(registry.redemptionBucketIndexOf(address(second)), priorBand, "vaults did not start in one band");
        assertEq(registry.redemptionBucketAum(priorBand), 100e18, "initial live bucket AUM mismatch");

        registry.checkpointVaultRate(address(first), 1);
        registry.checkpointVaultRate(address(second), 1);
        uint256 firstBand = registry.redemptionBucketIndexOf(address(first));
        uint256 secondBand = registry.redemptionBucketIndexOf(address(second));
        assertEq(registry.redemptionExposure(address(first)), 40e18, "first authenticated exposure changed");
        assertEq(registry.redemptionExposure(address(second)), 60e18, "second authenticated exposure changed");
        assertTrue(firstBand != secondBand, "fixture did not expire only the older bootstrap rate");
        assertEq(registry.redemptionBucketAum(firstBand), 40e18, "mature vault lost live bucket AUM");
        assertEq(registry.redemptionBucketAum(secondBand), 60e18, "young vault lost live bucket AUM");
    }
}
