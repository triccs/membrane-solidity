// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract BondGateToken is ERC20 {
    uint8 private immutable _tokenDecimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract BondGateCdpSource {
    address public immutable liquidationEngine = address(this);
}

contract BondGateAllocatorSource {
    address public immutable cdp;

    constructor(address cdp_) {
        cdp = cdp_;
    }

    function credit(CuratorRegistry registry, address vault, uint256 amount) external {
        registry.creditAum(vault, amount);
    }

    function debit(CuratorRegistry registry, address vault, uint256 amount) external {
        registry.debitAum(vault, amount);
    }
}

contract BondGateExtraFactory {
    mapping(address => bool) public isFactoryVault;

    function recognize(address vault) external {
        isFactoryVault[vault] = true;
    }
}

contract BondGateMissingRegistry {
    address public vault;

    constructor(address vault_) {
        vault = vault_;
    }

    function isListed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function redemptionExposed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function owedPhi(address) external pure returns (uint256) {
        return 0;
    }

    function syncRedemptionExposure(address, uint256) external {}
}

contract BondGateEoaEscrowRegistry {
    address public immutable vault;
    address public immutable fakeEscrow;

    constructor(address vault_, address fakeEscrow_) {
        vault = vault_;
        fakeEscrow = fakeEscrow_;
    }

    function isListed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function redemptionExposed(address candidate) external view returns (bool) {
        return candidate == vault;
    }

    function owedPhi(address) external pure returns (uint256) {
        return 0;
    }

    function curatorBondEscrow(address) external view returns (address) {
        return fakeEscrow;
    }

    function trackedAum(address) external pure returns (uint256) {
        return 0;
    }

    function syncRedemptionExposure(address, uint256) external {}
}

/// @title CuratorBondGateTest
/// @notice Real Registry + primary factory + paired escrow coverage for the
///         one-full-phi admission and Transmuter draw gates.
contract CuratorBondGateTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR = address(0xCA);
    address internal constant DONOR = address(0xD0);
    uint256 internal constant TARGET_AUM = 2000e18;

    struct Env {
        BondGateToken cdt;
        BondGateToken paired;
        CuratorRegistry registry;
        Transmuter transmuter;
        CuratorVaultFactory factory;
        CuratorVault vault;
        CuratorBondEscrow escrow;
        BondGateAllocatorSource allocator;
    }

    Env internal env;

    function setUp() public {
        vm.warp(1 days);
        env = _deployPaired(6, bytes32("six-decimal"));
    }

    function test_ZeroBondRejectsPairedAumCredit() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorRegistry.InsufficientPairedBond.selector, address(env.vault), uint256(0), uint256(1e6)
            )
        );
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);

        assertEq(env.registry.trackedAum(address(env.vault)), 0);
    }

    function test_OneNativeUnitShortRejectsPairedAumCredit() public {
        _contribute(env, 1e6 - 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorRegistry.InsufficientPairedBond.selector, address(env.vault), uint256(1e6 - 1), uint256(1e6)
            )
        );
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);
    }

    function test_ExactBondAdmitsPairedAumCredit() public {
        _contribute(env, 1e6);
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);

        assertEq(env.registry.trackedAum(address(env.vault)), TARGET_AUM);
    }

    function test_SurplusBondAdmitsPairedAumCredit() public {
        _contribute(env, 1e6 + 1);
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);

        assertEq(env.registry.trackedAum(address(env.vault)), TARGET_AUM);
        assertEq(env.registry.pairedBondOf(address(env.vault)), 1e6 + 1);
    }

    function test_PairedPhiReserveReplacesLegacyBaseCapForPrimaryVault() public {
        uint256 aum = 200_000e18;
        _contribute(env, 100e6);
        env.allocator.credit(env.registry, address(env.vault), aum);

        assertEq(env.registry.trackedAum(address(env.vault)), aum);
    }

    function test_CanonicalAndNativeCeilHoldForZeroSixAndEighteenDecimals() public {
        _assertDustRoundsUp(env);

        Env memory zero = _deployPaired(0, bytes32("zero-decimal"));
        _assertDustRoundsUp(zero);

        Env memory eighteen = _deployPaired(18, bytes32("eighteen-decimal"));
        _assertDustRoundsUp(eighteen);
    }

    function test_BridgeFloorIsDecimalGenericAndRoundsBothEdgesUp() public {
        _assertBridgeFloorEdges(env, 1e6);

        Env memory zero = _deployPaired(0, bytes32("bridge-zero-decimal"));
        _assertBridgeFloorEdges(zero, 1);

        Env memory eighteen = _deployPaired(18, bytes32("bridge-eighteen-decimal"));
        _assertBridgeFloorEdges(eighteen, 1e18);
    }

    function test_PostDrawCoverageGateWorksForZeroAndEighteenDecimalPairedAssets() public {
        Env memory zero = _deployPaired(0, bytes32("draw-zero-decimal"));
        _assertActualPostDrawCoverage(zero, 1);

        Env memory eighteen = _deployPaired(18, bytes32("draw-eighteen-decimal"));
        _assertActualPostDrawCoverage(eighteen, 1e18);
    }

    function test_SubNativeDrawCreatesNoExposureAndZeroInputStillReverts() public {
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);
        uint256 dust = env.transmuter.pairedScale() - 1;
        _fundDraw(env, dust);

        uint256 vaultCdtBefore = env.cdt.balanceOf(address(env.vault));
        uint256 transmuterCdtBefore = env.cdt.balanceOf(address(env.transmuter));
        vm.prank(address(env.vault));
        assertEq(env.transmuter.drawForVault(dust), 0);

        assertEq(env.transmuter.drawnOf(address(env.vault)), 0);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 0);
        assertEq(env.registry.redemptionExposure(address(env.vault)), 0);
        assertEq(env.escrow.requiredBridge(), 0);
        assertEq(env.cdt.balanceOf(address(env.vault)), vaultCdtBefore);
        assertEq(env.cdt.balanceOf(address(env.transmuter)), transmuterCdtBefore);

        vm.prank(address(env.vault));
        vm.expectRevert(Transmuter.InvalidSwapFunds.selector);
        env.transmuter.drawForVault(0);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 0);
    }

    function test_BridgeFloorUsesFullPrecisionWhenRawProductWouldOverflow() public {
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);
        uint256 aum = type(uint256).max / 14;
        uint256 expected = Math.mulDiv(aum, 14, 36_500, Math.Rounding.Ceil);

        assertEq(env.escrow.requiredCanonicalBridgeForAum(aum), expected);
    }

    function test_MaxDeclarationDoesNotSaturateObservedRateBridgeFloor() public {
        uint256 aum = 1e30;
        uint256 bondRequired = env.escrow.requiredBondForAum(aum);
        _contribute(env, bondRequired);

        vm.prank(CURATOR);
        env.vault.declareProtocolRate(type(uint256).max);
        uint256 observedRequired = Math.mulDiv(aum, 14, 36_500, Math.Rounding.Ceil);
        assertEq(env.escrow.requiredCanonicalBridgeForAum(aum), observedRequired);
        assertEq(env.escrow.pairedScale(), 1e12, "regression requires six-decimal paired asset");
        uint256 requiredNative = env.escrow.requiredBridgeForAum(aum);
        assertEq(requiredNative, Math.ceilDiv(observedRequired, 1e12));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector, address(env.vault), uint256(0), requiredNative
            )
        );
        env.escrow.enforceCoverage(aum, aum);

        vm.warp(block.timestamp + 7 days);
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);
        uint256 normalRequired = env.escrow.requiredBridgeForAum(aum);
        assertEq(normalRequired, requiredNative, "declaration does not alter effective coverage rate");
        _contributeBridge(env, normalRequired);
        env.escrow.enforceCoverage(aum, aum);
    }

    function test_FirstDrawOneNativeBridgeAtomShortRevertsAtomically() public {
        uint256 liveExposure = 365e18;
        _fundDraw(env, liveExposure);
        uint256 bridgeRequired = env.escrow.requiredBridgeForAum(liveExposure);
        _contributeBridge(env, bridgeRequired - 1);

        vm.prank(address(env.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector,
                address(env.vault),
                bridgeRequired - 1,
                bridgeRequired
            )
        );
        env.transmuter.drawForVault(liveExposure);

        assertEq(env.registry.trackedAum(address(env.vault)), 0);
        assertEq(env.registry.trackedInflow(address(env.vault)), 0);
        assertEq(env.registry.redemptionExposure(address(env.vault)), 0);
        assertEq(env.escrow.bridgeAvailable(), bridgeRequired - 1);
    }

    function test_RateIncreaseDuringBridgeCooldownTightensLiveExecutionWithoutBlockingDeclaration() public {
        _contribute(env, 1e6);
        _contributeBridge(env, 20e6);
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(0.5e18);
        env.allocator.credit(env.registry, address(env.vault), 365e18);
        _fundDraw(env, 365e18);
        vm.prank(address(env.vault));
        env.transmuter.drawForVault(365e18);

        vm.prank(CURATOR);
        (,, uint64 unlockTime,) = env.escrow.requestBridgeWithdrawal(13e6);
        vm.warp(block.timestamp + 7 days);
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);
        assertEq(env.registry.declaredRate(address(env.vault)), 1e18, "undercovered declaration was blocked");

        vm.warp(unlockTime);
        uint256 fullRequired = env.escrow.requiredBridgeForAum(365e18);
        assertEq(env.escrow.requiredBridge(), fullRequired);
        assertEq(env.escrow.executableBridgeAmount(CURATOR), 13e6);

        vm.startPrank(address(env.vault));
        env.paired.approve(address(env.transmuter), 182.5e6);
        env.transmuter.retireForVault(182.5e6);
        vm.stopPrank();
        assertEq(env.escrow.requiredBridge(), env.escrow.requiredBridgeForAum(182.5e18));
        assertEq(env.escrow.executableBridgeAmount(CURATOR), 13e6);
    }

    function test_ExposureIncreaseBelowBridgeFloorBlocksLaterDrawButRetirementRemainsLive() public {
        uint256 tracked = 1e18;
        _contribute(env, env.escrow.requiredBondForAum(tracked));
        uint256 firstRequired = env.escrow.requiredBridgeForAum(tracked);
        _contributeBridge(env, firstRequired);
        env.allocator.credit(env.registry, address(env.vault), tracked);
        _fundDraw(env, 10e18);

        vm.prank(address(env.vault));
        env.transmuter.drawForVault(1e18);

        vm.prank(CURATOR);
        env.vault.declareProtocolRate(0.1e18);
        uint256 postDrawExposure = env.transmuter.liveVaultExposure(address(env.vault)) + 1e18;
        uint256 required = env.escrow.requiredBridgeForAum(postDrawExposure);
        assertGt(required, 0);

        vm.prank(address(env.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector, address(env.vault), firstRequired, required
            )
        );
        env.transmuter.drawForVault(1e18);

        vm.prank(address(env.vault));
        env.paired.approve(address(env.transmuter), 1e6);
        vm.prank(address(env.vault));
        assertEq(env.transmuter.retireForVault(1e6), 1e18);
    }

    function test_RateZeroStillUsesFirstDrawBootstrapBridge() public {
        _contribute(env, 1e6);
        uint256 required = env.escrow.requiredBridgeForAum(1e18);
        _contributeBridge(env, required);
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);
        assertGt(env.escrow.requiredCanonicalBridgeForAum(1e18), 0);
        assertEq(env.escrow.requiredBridge(), 0, "no live exposure before the first draw");
        assertEq(env.escrow.bridgeAvailable(), required);

        _fundDraw(env, 1e18);
        vm.prank(address(env.vault));
        assertEq(env.transmuter.drawForVault(1e18), 1e6);
        assertEq(env.escrow.requiredBridge(), required);
    }

    function test_DrawThatFitsPreDrawCoverageButNotPostDrawExposureRevertsAtomically() public {
        uint256 trackedAum = 1e18;
        uint256 requested = 365e18 + 1;
        uint256 actualExposure = 365e18;

        _contribute(env, env.escrow.requiredBondForAum(trackedAum));
        env.allocator.credit(env.registry, address(env.vault), trackedAum);
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);

        uint256 preDrawRequirement = env.escrow.requiredBridgeForAum(trackedAum);
        uint256 postDrawRequirement = env.escrow.requiredBridgeForAum(actualExposure);
        assertLt(preDrawRequirement, postDrawRequirement, "regression needs the one-draw coverage gap");
        _contributeBridge(env, preDrawRequirement);
        _fundDraw(env, requested);

        uint256 vaultCdtBefore = env.cdt.balanceOf(address(env.vault));
        uint256 vaultPairedBefore = env.paired.balanceOf(address(env.vault));
        uint256 transmuterCdtBefore = env.cdt.balanceOf(address(env.transmuter));
        uint256 transmuterPairedBefore = env.paired.balanceOf(address(env.transmuter));

        vm.prank(address(env.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector,
                address(env.vault),
                preDrawRequirement,
                postDrawRequirement
            )
        );
        env.transmuter.drawForVault(requested);

        assertEq(env.transmuter.drawnOf(address(env.vault)), 0);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 0);
        assertEq(env.registry.redemptionExposure(address(env.vault)), 0);
        assertEq(env.cdt.balanceOf(address(env.vault)), vaultCdtBefore);
        assertEq(env.paired.balanceOf(address(env.vault)), vaultPairedBefore);
        assertEq(env.cdt.balanceOf(address(env.transmuter)), transmuterCdtBefore);
        assertEq(env.paired.balanceOf(address(env.transmuter)), transmuterPairedBefore);
        assertEq(env.escrow.bridgeAvailable(), preDrawRequirement);
    }

    function test_ExactPostDrawBridgeFundingAllowsNativeDecimalDraw() public {
        uint256 trackedAum = 1e18;
        uint256 requested = 365e18 + 1;
        uint256 actualExposure = 365e18;

        _contribute(env, env.escrow.requiredBondForAum(trackedAum));
        env.allocator.credit(env.registry, address(env.vault), trackedAum);
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);

        uint256 postDrawRequirement = env.escrow.requiredBridgeForAum(actualExposure);
        assertEq(postDrawRequirement, Math.ceilDiv(Math.mulDiv(actualExposure, 14, 36_500, Math.Rounding.Ceil), 1e12));
        _contributeBridge(env, postDrawRequirement);
        _fundDraw(env, requested);

        uint256 vaultCdtBefore = env.cdt.balanceOf(address(env.vault));
        uint256 vaultPairedBefore = env.paired.balanceOf(address(env.vault));
        uint256 transmuterCdtBefore = env.cdt.balanceOf(address(env.transmuter));
        uint256 transmuterPairedBefore = env.paired.balanceOf(address(env.transmuter));

        vm.prank(address(env.vault));
        uint256 pairedOut = env.transmuter.drawForVault(requested);

        assertEq(pairedOut, 365e6);
        assertEq(env.transmuter.drawnOf(address(env.vault)), actualExposure);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), actualExposure);
        assertEq(env.registry.redemptionExposure(address(env.vault)), actualExposure);
        assertEq(vaultCdtBefore - env.cdt.balanceOf(address(env.vault)), actualExposure);
        assertEq(env.paired.balanceOf(address(env.vault)) - vaultPairedBefore, pairedOut);
        assertEq(env.cdt.balanceOf(address(env.transmuter)) - transmuterCdtBefore, actualExposure);
        assertEq(transmuterPairedBefore - env.paired.balanceOf(address(env.transmuter)), pairedOut);
        assertEq(env.escrow.bridgeAvailable(), postDrawRequirement);
    }

    function test_CooledBridgeWithdrawalUsesLiveExpiredBootstrapFloor() public {
        uint256 trackedAum = 1e18;
        uint256 drawAmount = 365e18;
        _contribute(env, env.escrow.requiredBondForAum(trackedAum));
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);
        env.allocator.credit(env.registry, address(env.vault), trackedAum);
        _contributeBridge(env, 20e6);

        vm.prank(CURATOR);
        (,, uint64 unlockTime,) = env.escrow.requestBridgeWithdrawal(20e6);

        _fundDraw(env, drawAmount);
        vm.prank(address(env.vault));
        env.transmuter.drawForVault(drawAmount);
        assertEq(env.registry.redemptionExposure(address(env.vault)), drawAmount);
        assertEq(env.escrow.requiredBridge(), env.escrow.requiredBridgeForAum(drawAmount));

        vm.warp(unlockTime);
        uint256 required = env.escrow.requiredBridge();
        uint256 excess = 20e6 - required;
        assertEq(env.escrow.excessBridge(), excess);
        assertEq(env.escrow.executableBridgeAmount(CURATOR), excess);
        vm.prank(CURATOR);
        env.escrow.executeBridgeWithdrawal(excess);

        assertEq(env.escrow.bridgeAvailable(), required);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), drawAmount);
    }

    function test_RepeatedNativeDecimalDrawsUseCumulativePostDrawExposure() public {
        uint256 requestedEach = 1e18 + 1;
        uint256 exposureEach = 1e18;
        vm.prank(CURATOR);
        env.vault.declareProtocolRate(1e18);

        uint256 firstRequirement = env.escrow.requiredBridgeForAum(exposureEach);
        uint256 secondRequirement = env.escrow.requiredBridgeForAum(2 * exposureEach);
        _contributeBridge(env, firstRequirement);
        _fundDraw(env, 2 * requestedEach);

        vm.prank(address(env.vault));
        assertEq(env.transmuter.drawForVault(requestedEach), 1e6);

        vm.prank(address(env.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector,
                address(env.vault),
                firstRequirement,
                secondRequirement
            )
        );
        env.transmuter.drawForVault(requestedEach);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), exposureEach);

        _contributeBridge(env, secondRequirement - firstRequirement);
        vm.prank(address(env.vault));
        assertEq(env.transmuter.drawForVault(requestedEach), 1e6);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 2 * exposureEach);
        assertEq(env.registry.redemptionExposure(address(env.vault)), 2 * exposureEach);
    }

    function test_LossBelowCurrentFloorBlocksNewDrawButRetirementRemainsLive() public {
        _contribute(env, 1e6);
        _contributeBridge(env, env.escrow.requiredBridgeForAum(TARGET_AUM));
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);

        _fundDraw(env, 10e18);
        vm.prank(address(env.vault));
        uint256 firstOut = env.transmuter.drawForVault(1e18);
        assertEq(firstOut, 1e6);

        vm.prank(address(env.vault));
        env.registry.debitPairedBondForLoss(address(env.vault), keccak256("loss"), 1, 1);
        assertEq(env.registry.pairedBondOf(address(env.vault)), 1e6 - 1);

        uint256 vaultCdtBefore = env.cdt.balanceOf(address(env.vault));
        uint256 transmuterPairedBefore = env.paired.balanceOf(address(env.transmuter));
        vm.prank(address(env.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorRegistry.InsufficientPairedBond.selector, address(env.vault), uint256(1e6 - 1), uint256(1e6)
            )
        );
        env.transmuter.drawForVault(1e18);
        assertEq(env.transmuter.drawnOf(address(env.vault)), 1e18);
        assertEq(env.cdt.balanceOf(address(env.vault)), vaultCdtBefore);
        assertEq(env.paired.balanceOf(address(env.transmuter)), transmuterPairedBefore);

        vm.prank(address(env.vault));
        env.paired.approve(address(env.transmuter), 1e6);
        vm.prank(address(env.vault));
        uint256 retired = env.transmuter.retireForVault(1e6);
        assertEq(retired, 1e18);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 0);
    }

    function test_OwedPhiBlocksNewDrawBeforeMovementButRetirementRemainsLive() public {
        _contribute(env, 1e6);
        _contributeBridge(env, env.escrow.requiredBridgeForAum(TARGET_AUM));
        env.allocator.credit(env.registry, address(env.vault), TARGET_AUM);
        _fundDraw(env, 10e18);

        vm.prank(address(env.vault));
        env.transmuter.drawForVault(1e18);

        uint256 owed = 17e18;
        vm.mockCall(
            address(env.registry),
            abi.encodeWithSelector(env.registry.owedPhi.selector, address(env.vault)),
            abi.encode(owed)
        );
        uint256 vaultCdtBefore = env.cdt.balanceOf(address(env.vault));
        uint256 transmuterPairedBefore = env.paired.balanceOf(address(env.transmuter));
        vm.prank(address(env.vault));
        vm.expectRevert(abi.encodeWithSelector(Transmuter.OutstandingPhi.selector, address(env.vault), owed));
        env.transmuter.drawForVault(1e18);
        assertEq(env.transmuter.drawnOf(address(env.vault)), 1e18);
        assertEq(env.cdt.balanceOf(address(env.vault)), vaultCdtBefore);
        assertEq(env.paired.balanceOf(address(env.transmuter)), transmuterPairedBefore);

        vm.prank(address(env.vault));
        env.paired.approve(address(env.transmuter), 1e6);
        vm.prank(address(env.vault));
        assertEq(env.transmuter.retireForVault(1e6), 1e18);
    }

    function test_CdtOnlyPrimaryAndExtraFamilyKeepLegacyAumCap() public {
        Env memory cdtOnly = _deployCdtOnly(bytes32("cdt-only"));
        cdtOnly.allocator.credit(cdtOnly.registry, address(cdtOnly.vault), TARGET_AUM);
        assertEq(cdtOnly.registry.trackedAum(address(cdtOnly.vault)), TARGET_AUM);
        uint256 cdtBase = cdtOnly.registry.BASE_CAP();
        uint256 cdtOver = cdtBase - TARGET_AUM + 1;
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, cdtBase + 1, cdtBase));
        cdtOnly.allocator.credit(cdtOnly.registry, address(cdtOnly.vault), cdtOver);

        BondGateExtraFactory extraFactory = new BondGateExtraFactory();
        address extraVault = address(0xE17A);
        extraFactory.recognize(extraVault);
        vm.prank(OWNER);
        env.registry.addFactory(address(extraFactory));
        env.registry.list(extraVault);
        env.allocator.credit(env.registry, extraVault, TARGET_AUM);
        assertEq(env.registry.trackedAum(extraVault), TARGET_AUM);
        uint256 extraBase = env.registry.BASE_CAP();
        uint256 extraOver = extraBase - TARGET_AUM + 1;
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, extraBase + 1, extraBase));
        env.allocator.credit(env.registry, extraVault, extraOver);
    }

    function test_ConfiguredRegistryMissingBondViewsBlocksDraw() public {
        address listedVault = address(0xBAD);
        BondGateMissingRegistry missing = new BondGateMissingRegistry(listedVault);
        Transmuter fresh = new Transmuter(
            OWNER,
            GOVERNANCE,
            _config(address(new BondGateCdpSource())),
            IERC20(address(env.cdt)),
            IERC20(address(env.paired))
        );
        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(missing));

        env.cdt.mint(listedVault, 1e18);
        env.paired.mint(address(fresh), 1e6);
        vm.prank(listedVault);
        env.cdt.approve(address(fresh), 1e18);

        vm.prank(listedVault);
        vm.expectRevert();
        fresh.drawForVault(1e18);
        assertEq(fresh.drawnOf(listedVault), 0);
        assertEq(env.cdt.balanceOf(listedVault), 1e18);
        assertEq(env.paired.balanceOf(address(fresh)), 1e6);
    }

    function test_NonContractEscrowCannotBypassDrawCoverage() public {
        address listedVault = address(0xBAD1);
        address fakeEscrow = address(0xE0A);
        BondGateEoaEscrowRegistry malicious = new BondGateEoaEscrowRegistry(listedVault, fakeEscrow);
        Transmuter fresh = new Transmuter(
            OWNER,
            GOVERNANCE,
            _config(address(new BondGateCdpSource())),
            IERC20(address(env.cdt)),
            IERC20(address(env.paired))
        );
        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(malicious));

        env.cdt.mint(listedVault, 1e18);
        env.paired.mint(address(fresh), 1e6);
        vm.prank(listedVault);
        env.cdt.approve(address(fresh), 1e18);
        vm.prank(listedVault);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCuratorBondEscrow.selector, listedVault, fakeEscrow));
        fresh.drawForVault(1e18);
        assertEq(fresh.drawnOf(listedVault), 0);
    }

    function test_RedemptionCapableVaultWithZeroEscrowFailsClosedBeforeDraw() public {
        BondGateExtraFactory extraFactory = new BondGateExtraFactory();
        address extraVault = address(0xE5C0);
        extraFactory.recognize(extraVault);
        vm.prank(OWNER);
        env.registry.addFactory(address(extraFactory));
        env.registry.list(extraVault);
        assertTrue(env.registry.redemptionExposed(extraVault));
        assertEq(env.registry.curatorBondEscrow(extraVault), address(0));

        env.cdt.mint(extraVault, 1e18);
        env.paired.mint(address(env.transmuter), 1e6);
        vm.prank(extraVault);
        env.cdt.approve(address(env.transmuter), 1e18);
        vm.prank(extraVault);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.MissingCuratorBondEscrow.selector, extraVault));
        env.transmuter.drawForVault(1e18);
        assertEq(env.transmuter.drawnOf(extraVault), 0);
    }

    function _assertDustRoundsUp(Env memory target) internal {
        _contribute(target, 1);
        target.allocator.credit(target.registry, address(target.vault), 1);
        assertEq(target.registry.trackedAum(address(target.vault)), 1);
    }

    function _contribute(Env memory target, uint256 amount) internal {
        target.paired.mint(DONOR, amount);
        vm.startPrank(DONOR);
        target.paired.approve(address(target.escrow), amount);
        target.escrow.contribute(amount);
        vm.stopPrank();
    }

    function _contributeBridge(Env memory target, uint256 amount) internal {
        target.paired.mint(DONOR, amount);
        vm.startPrank(DONOR);
        target.paired.approve(address(target.escrow), amount);
        target.escrow.contributeBridge(amount);
        vm.stopPrank();
    }

    function _assertBridgeFloorEdges(Env memory target, uint256 nativeOne) internal {
        vm.prank(CURATOR);
        target.vault.declareProtocolRate(1e18);
        uint256 scale = 1e18 / nativeOne;
        uint256 canonical = Math.mulDiv(365e18, 14, 36_500, Math.Rounding.Ceil);
        uint256 canonicalPlus = Math.mulDiv(365e18 + 1, 14, 36_500, Math.Rounding.Ceil);
        assertEq(target.escrow.requiredCanonicalBridgeForAum(365e18), canonical);
        assertEq(target.escrow.requiredBridgeForAum(365e18), Math.ceilDiv(canonical, scale));
        assertEq(target.escrow.requiredCanonicalBridgeForAum(365e18 + 1), canonicalPlus);
        assertEq(target.escrow.requiredBridgeForAum(365e18 + 1), Math.ceilDiv(canonicalPlus, scale));
        assertEq(target.escrow.requiredCanonicalBridgeForAum(1), 1);
        assertEq(target.escrow.requiredBridgeForAum(1), 1);
    }

    function _assertActualPostDrawCoverage(Env memory target, uint256 nativeOne) internal {
        uint256 trackedAum = 1e18;
        uint256 canonicalDraw = 365e18;
        _contribute(target, target.escrow.requiredBondForAum(trackedAum));
        target.allocator.credit(target.registry, address(target.vault), trackedAum);
        vm.prank(CURATOR);
        target.vault.declareProtocolRate(1e18);

        uint256 bridgeRequired = target.escrow.requiredBridgeForAum(canonicalDraw);
        uint256 expectedCanonical = Math.mulDiv(canonicalDraw, 14, 36_500, Math.Rounding.Ceil);
        assertEq(bridgeRequired, Math.ceilDiv(expectedCanonical, 1e18 / nativeOne));
        if (bridgeRequired > 1) _contributeBridge(target, bridgeRequired - 1);
        _fundDraw(target, canonicalDraw);

        uint256 vaultCdtBefore = target.cdt.balanceOf(address(target.vault));
        uint256 transmuterPairedBefore = target.paired.balanceOf(address(target.transmuter));
        vm.prank(address(target.vault));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientLenderBridge.selector,
                address(target.vault),
                bridgeRequired - 1,
                bridgeRequired
            )
        );
        target.transmuter.drawForVault(canonicalDraw);
        assertEq(target.transmuter.liveVaultExposure(address(target.vault)), 0);
        assertEq(target.registry.redemptionExposure(address(target.vault)), 0);
        assertEq(target.cdt.balanceOf(address(target.vault)), vaultCdtBefore);
        assertEq(target.paired.balanceOf(address(target.transmuter)), transmuterPairedBefore);

        _contributeBridge(target, 1);
        vm.prank(address(target.vault));
        assertEq(target.transmuter.drawForVault(canonicalDraw), 365 * nativeOne);
        assertEq(target.transmuter.liveVaultExposure(address(target.vault)), canonicalDraw);
        assertEq(target.registry.redemptionExposure(address(target.vault)), canonicalDraw);
        assertEq(target.escrow.requiredBridge(), bridgeRequired);
    }

    function _fundDraw(Env memory target, uint256 canonicalAmount) internal {
        uint256 pairedAmount = canonicalAmount / target.transmuter.pairedScale();
        target.cdt.mint(address(target.vault), canonicalAmount * 2);
        target.paired.mint(address(target.transmuter), pairedAmount);
        vm.prank(address(target.vault));
        target.cdt.approve(address(target.transmuter), type(uint256).max);
    }

    function _deployPaired(uint8 pairedDecimals, bytes32 salt) internal returns (Env memory target) {
        target.cdt = new BondGateToken("CDT", "CDT", 18);
        target.paired = new BondGateToken("Paired", "PAIR", pairedDecimals);
        target.factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        BondGateCdpSource cdp = new BondGateCdpSource();
        target.allocator = new BondGateAllocatorSource(address(cdp));
        target.registry = new CuratorRegistry(OWNER, GOVERNANCE, IERC20(address(target.cdt)));
        target.transmuter = new Transmuter(
            OWNER, GOVERNANCE, _config(address(cdp)), IERC20(address(target.cdt)), IERC20(address(target.paired))
        );

        vm.startPrank(OWNER);
        target.registry.initialize(address(0xD157), address(target.factory), address(0), address(target.allocator));
        target.registry.setTransmuter(address(target.transmuter));
        target.transmuter.setCuratorRegistry(address(target.registry));
        vm.stopPrank();

        target.vault = CuratorVault(target.factory.createCuratorVault(_params(target, address(target.paired)), salt));
        _finishAndList(target, cdp);
        target.escrow = CuratorBondEscrow(target.factory.bondEscrowOf(address(target.vault)));
    }

    function _deployCdtOnly(bytes32 salt) internal returns (Env memory target) {
        target.cdt = new BondGateToken("CDT", "CDT", 18);
        target.paired = new BondGateToken("Paired", "PAIR", 6);
        target.factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        BondGateCdpSource cdp = new BondGateCdpSource();
        target.allocator = new BondGateAllocatorSource(address(cdp));
        target.registry = new CuratorRegistry(OWNER, GOVERNANCE, IERC20(address(target.cdt)));
        target.transmuter = new Transmuter(
            OWNER, GOVERNANCE, _config(address(cdp)), IERC20(address(target.cdt)), IERC20(address(target.paired))
        );

        vm.startPrank(OWNER);
        target.registry.initialize(address(0xD157), address(target.factory), address(0), address(target.allocator));
        target.registry.setTransmuter(address(target.transmuter));
        target.transmuter.setCuratorRegistry(address(target.registry));
        vm.stopPrank();

        target.vault = CuratorVault(target.factory.createCuratorVault(_params(target, address(target.cdt)), salt));
        _finishAndList(target, cdp);
    }

    function _finishAndList(Env memory target, BondGateCdpSource cdp) internal {
        vm.startPrank(OWNER);
        target.vault.setCdpContract(address(cdp));
        target.vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        target.vault.acceptCurator();
        vm.prank(OWNER);
        target.vault.renounceOwnership();
        target.registry.list(address(target.vault));
    }

    function _params(Env memory target, address asset) internal pure returns (CuratorVault.CoreParams memory p) {
        p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: asset,
            name: "Bond Gate Vault",
            symbol: "bgv",
            cdt: address(target.cdt),
            registry: address(target.registry),
            drawTracker: address(target.transmuter),
            revenueDistributor: address(0xD157),
            timelock: 1 days,
            bufferTargetWad: 0
        });
    }

    function _config(address cdp) internal pure returns (Transmuter.TConfig memory cfg) {
        cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: cdp,
            collateral_contract: address(0),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xD157),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("PAIR"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
