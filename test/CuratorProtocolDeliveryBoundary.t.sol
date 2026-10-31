// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {MockToken, MockVenue, MockRegistry, MockDrawTracker} from "./CuratorVault.t.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorIncentiveFacet}
    from "./mocks/MockDeploymentVaultProvenance.sol";

/// @dev ERC20 boundary instrument only. Settlement itself uses the real vault and facets.
contract ProtocolDeliveryToken is MockToken {
    address public callbackVault;
    address public triggerRecipient;
    address public rejectedRecipient;
    uint256 public callbackCalls;
    bool public callbackSucceeded;
    bytes public callbackResult;

    error ConversionTransferRejected();

    constructor() MockToken("Payment boundary token", "PBT") {}

    function armCallback(address vault, address recipient) external {
        callbackVault = vault;
        triggerRecipient = recipient;
    }

    function rejectRecipient(address recipient) external { rejectedRecipient = recipient; }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (from != address(0) && to == rejectedRecipient) revert ConversionTransferRejected();
        if (from != address(0) && to == triggerRecipient && callbackVault != address(0)) {
            address target = callbackVault;
            callbackVault = address(0);
            ++callbackCalls;
            // Settlement is permissionless: this callback needs neither tokens nor approvals.
            (callbackSucceeded, callbackResult) = target.call(abi.encodeCall(CuratorVault.settleProtocolPayment, ()));
        }
    }
}

/// @notice Focused delegation/custody regressions. Registry, conversion, and venue are
///         existing unit fixtures; RealCuratorRevenueWiring covers protocol integration.
///         Import fixture classes only: do not inherit the broad CuratorVaultTest suite.
contract CuratorProtocolDeliveryBoundaryTest is Test {
    address private constant OWNER = address(0xA11CE);
    address private constant CURATOR = address(0xC0FFEE);
    address private constant REVENUE = address(0xDDDD);

    struct Fixture {
        CuratorVault vault;
        CuratorIncentiveFacet facet;
        ProtocolDeliveryToken asset;
        ProtocolDeliveryToken cdt;
        MockRegistry registry;
        MockDrawTracker tracker;
        MockVenue venue;
    }

    function _fixture(bool cdtAsset) private returns (Fixture memory f) {
        vm.warp(30 days);
        f.cdt = new ProtocolDeliveryToken();
        f.asset = cdtAsset ? f.cdt : new ProtocolDeliveryToken();
        f.registry = new MockRegistry();
        f.registry.setCdt(address(f.cdt));
        f.registry.setRevenueDistributor(REVENUE);
        CuratorAllocator allocator = new CuratorAllocator(f.registry, address(f.cdt), address(f.asset));
        vm.mockCall(address(f.registry), abi.encodeWithSignature("owner()"), abi.encode(OWNER));
        f.registry.setCuratorAllocator(address(allocator));
        f.tracker = new MockDrawTracker(f.cdt, f.asset);
        f.registry.setTransmuter(address(f.tracker));
        f.facet = CuratorIncentiveFacet(deployCuratorIncentiveFacet());
        f.vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER, asset: address(f.asset), name: "Delivery boundary", symbol: "DB",
                cdt: address(f.cdt), registry: address(f.registry), drawTracker: address(f.tracker),
                revenueDistributor: REVENUE, timelock: 1 days, bufferTargetWad: 0
            }), address(new AllowAllDeploymentVaultProvenance()), address(f.facet)
        );
        f.venue = new MockVenue(IERC20(address(f.asset)));
        vm.startPrank(OWNER);
        f.vault.setCurator(CURATOR);
        f.vault.setIsAllocator(address(this), true);
        vm.stopPrank();
        vm.startPrank(CURATOR);
        f.vault.acceptCurator();
        f.vault.submitCap(address(f.venue), 1_000_000e18);
        vm.stopPrank();
        vm.warp(block.timestamp + 1 days);
        f.vault.acceptCap(address(f.venue));
        address[] memory queue = new address[](1);
        queue[0] = address(f.venue);
        f.vault.setSupplyQueue(queue);
        f.registry.setDeclaredRate(address(f.vault), 1e17);
        f.registry.setAprAllowance(address(f.vault), 10e18, 123);
        f.asset.mint(address(this), 1000e18);
        f.asset.approve(address(allocator), 1000e18);
        allocator.allocate(address(f.vault), 1000e18);
        _yield(f, 100e18);
    }

    function _yield(Fixture memory f, uint256 amount) private {
        f.asset.mint(address(this), amount);
        f.asset.approve(address(f.venue), amount);
        f.venue.accrueYield(amount);
    }

    function test_DirectPaymentDeliveryRejectsImplementationCall() public {
        Fixture memory f = _fixture(false);
        vm.expectRevert(CuratorIncentiveFacet.OnlyDelegateCall.selector);
        f.facet.deliverProtocolPayment(
            10e18, address(f.asset), address(f.cdt), address(f.registry), address(f.tracker), REVENUE
        );
    }

    function test_CdtPaymentRejectsReentryAndReleasesGuard() public { _callbackSettlement(true); }

    function test_PairedPaymentRejectsReentryAndReleasesGuard() public { _callbackSettlement(false); }

    function _callbackSettlement(bool cdtAsset) private {
        Fixture memory f = _fixture(cdtAsset);
        f.asset.armCallback(address(f.vault), cdtAsset ? REVENUE : address(f.tracker));
        assertEq(f.vault.settleProtocolPayment(), 10e18);
        assertEq(f.asset.callbackCalls(), 1);
        assertFalse(f.asset.callbackSucceeded());
        assertEq(f.asset.callbackResult(), abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        assertEq(f.registry.recordCalls(), 1);
        assertEq(f.registry.totalRecorded(address(f.vault)), 10e18);
        assertEq(f.cdt.balanceOf(REVENUE), 10e18);
        assertEq(f.asset.balanceOf(address(f.venue)), 1090e18);
        assertEq(f.vault.totalAssets(), 1090e18);
        assertEq(f.vault.lastSettledAssets(), 1090e18);
        assertEq(f.vault.owedProtocol(), 0);
        assertEq(f.asset.allowance(address(f.vault), address(f.tracker)), 0);
        // A new gain requires another guarded settlement, rather than a zero-payment no-op.
        _yield(f, 100e18);
        f.registry.setAprAllowance(address(f.vault), 10e18, 123);
        assertEq(f.vault.settleProtocolPayment(), 10e18);
        assertEq(f.registry.recordCalls(), 2);
        assertEq(f.registry.totalRecorded(address(f.vault)), 20e18);
        assertEq(f.cdt.balanceOf(REVENUE), 20e18);
        assertEq(f.vault.totalAssets(), 1180e18);
        assertEq(f.vault.lastSettledAssets(), 1180e18);
        assertEq(f.asset.callbackCalls(), 1);
        assertEq(f.asset.allowance(address(f.vault), address(f.tracker)), 0);
    }

    function test_PairedDeliveryReturnsNetCdtAndDebitsFullNativeAmount() public {
        Fixture memory f = _fixture(false);
        f.tracker.setFeeWad(1e17);
        assertEq(f.vault.settleProtocolPayment(), 9e18);
        assertEq(f.cdt.balanceOf(REVENUE), 9e18);
        assertEq(f.registry.totalRecorded(address(f.vault)), 9e18);
        assertEq(f.registry.recordCalls(), 1);
        assertEq(f.asset.balanceOf(address(f.tracker)), 10e18);
        assertEq(f.asset.balanceOf(REVENUE), 0);
        assertEq(f.asset.allowance(address(f.vault), address(f.tracker)), 0);
        assertEq(f.vault.totalAssets(), 1090e18);
        assertEq(f.vault.lastSettledAssets(), 1090e18);
        assertEq(f.vault.idleLedger(), 0);
        assertEq(f.vault.owedProtocol(), 0);
    }

    function test_CdtRegistryFailureRollsBackPaymentAndRecognition() public { _registryFailure(true); }

    function test_PairedRegistryFailureRollsBackConversionAndRecognition() public { _registryFailure(false); }

    function _registryFailure(bool cdtAsset) private {
        Fixture memory f = _fixture(cdtAsset);
        f.registry.setRevertRecord(true);
        vm.expectRevert(bytes("record revert"));
        f.vault.settleProtocolPayment();
        _assertRolledBack(f);
        f.registry.setRevertRecord(false);
        assertEq(f.vault.settleProtocolPayment(), 10e18);
        assertEq(f.registry.recordCalls(), 1);
        assertEq(f.cdt.balanceOf(REVENUE), 10e18);
    }

    function test_ConversionTransferFailureRollsBackApprovalAndRecognition() public {
        Fixture memory f = _fixture(false);
        f.asset.rejectRecipient(address(f.tracker));
        vm.expectRevert(ProtocolDeliveryToken.ConversionTransferRejected.selector);
        f.vault.settleProtocolPayment();
        _assertRolledBack(f);
        f.asset.rejectRecipient(address(0));
        assertEq(f.vault.settleProtocolPayment(), 10e18);
        assertEq(f.asset.allowance(address(f.vault), address(f.tracker)), 0);
        assertEq(f.registry.recordCalls(), 1);
    }

    function _assertRolledBack(Fixture memory f) private view {
        assertEq(f.asset.balanceOf(address(f.venue)), 1100e18);
        assertEq(f.asset.balanceOf(address(f.vault)), 0);
        assertEq(f.asset.balanceOf(address(f.tracker)), 0);
        assertEq(f.cdt.balanceOf(address(f.vault)), 0);
        assertEq(f.cdt.balanceOf(REVENUE), 0);
        assertEq(f.asset.allowance(address(f.vault), address(f.tracker)), 0);
        assertEq(f.registry.accruedAprAllowance(address(f.vault)), 10e18);
        assertEq(f.registry.aprAllowanceRemainder(address(f.vault)), 123);
        assertEq(f.registry.consumeCalls(), 0);
        assertEq(f.registry.totalConsumed(), 0);
        assertEq(f.registry.recordCalls(), 0);
        assertEq(f.registry.totalRecorded(address(f.vault)), 0);
        assertEq(f.vault.totalAssets(), 1100e18);
        assertEq(f.vault.lastSettledAssets(), 1000e18);
        assertEq(f.vault.owedProtocol(), 0);
        assertEq(f.vault.idleLedger(), 0);
    }
}
