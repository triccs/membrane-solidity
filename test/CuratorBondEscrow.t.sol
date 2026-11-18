// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";
import {CarryWithdrawalWindow} from "../contracts/lib/CarryWithdrawalWindow.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract BondToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

contract BondFeeToken is BondToken {
    bool public feeEnabled = true;

    constructor() BondToken("Fee Paired", "FPAIR", 6) {}

    function setFeeEnabled(bool enabled) external {
        feeEnabled = enabled;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (feeEnabled && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
    }
}

contract BondCallbackVault {
    address public curator;

    constructor(address curator_) {
        curator = curator_;
    }

    function onCuratorBondRecapitalized(uint256) external {}
}

contract BondTrackedRegistry {
    mapping(address => uint256) public trackedAum;
    mapping(address => uint256) public redemptionExposure;
    mapping(address => uint256) public effectiveRate;
    mapping(address => uint256) public owedPhi;

    function setEffectiveRate(address vault, uint256 rateWad) external {
        effectiveRate[vault] = rateWad;
    }

    function setRedemptionExposure(address vault, uint256 exposure) external {
        redemptionExposure[vault] = exposure;
    }

    function setOwedPhi(address vault, uint256 amount) external {
        owedPhi[vault] = amount;
    }

    function debit(ICuratorBondEscrow escrow, bytes32 incidentId, uint256 amount) external returns (uint256) {
        return escrow.debitForLoss(incidentId, amount);
    }

    function debitPhi(ICuratorBondEscrow escrow, bytes32 incidentId, uint256 amount, address recipient)
        external
        returns (uint256)
    {
        return escrow.debitPhi(incidentId, amount, recipient);
    }
}

contract BondCdpSource {
    address public immutable liquidationEngine = address(this);
}

contract BondAllocatorSource {
    address public immutable cdp;
    address public immutable pairedAsset;

    constructor(address cdp_, address pairedAsset_) {
        cdp = cdp_;
        pairedAsset = pairedAsset_;
    }

    function pairedAssetDecimals() external pure returns (uint8) {
        return 6;
    }

    function pairedScale() external pure returns (uint256) {
        return 1e12;
    }

    function credit(CuratorRegistry registry, address vault, uint256 amount) external {
        registry.creditAum(vault, amount);
    }
}

contract BondTransmuterSource {
    address public immutable pairedAsset;

    constructor(address pairedAsset_) {
        pairedAsset = pairedAsset_;
    }

    function pairedAssetDecimals() external pure returns (uint8) {
        return 6;
    }

    function pairedScale() external pure returns (uint256) {
        return 1e12;
    }
}

contract CuratorBondEscrowTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR_A = address(0xCA);
    address internal constant CURATOR_B = address(0xCB);
    address internal constant DONOR = address(0xD0);
    address internal constant PHI_RECIPIENT = address(0xFEE);

    BondToken internal cdt;
    BondToken internal paired;
    CuratorVaultFactory internal factory;
    CuratorRegistry internal registry;
    BondAllocatorSource internal allocator;
    BondTransmuterSource internal transmuter;
    CuratorVault internal vault;
    CuratorBondEscrow internal escrow;

    function setUp() public {
        cdt = new BondToken("CDT", "CDT", 18);
        paired = new BondToken("Paired", "PAIR", 6);
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        BondCdpSource cdp = new BondCdpSource();
        allocator = new BondAllocatorSource(address(cdp), address(paired));
        transmuter = new BondTransmuterSource(address(paired));
        registry = new CuratorRegistry(OWNER, GOVERNANCE, IERC20(address(cdt)));
        vm.startPrank(OWNER);
        registry.initialize(address(0xD157), address(factory), address(0), address(allocator));
        registry.setTransmuter(address(transmuter));
        vm.stopPrank();

        vault = CuratorVault(payable(factory.createCuratorVault(_params(address(paired)), bytes32("bond"))));
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR_A);
        vm.stopPrank();
        vm.prank(CURATOR_A);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));

        escrow = CuratorBondEscrow(factory.bondEscrowOf(address(vault)));
        paired.mint(DONOR, 10_000e6);
        vm.prank(DONOR);
        paired.approve(address(escrow), type(uint256).max);
    }

    function _params(address asset_) internal view returns (CuratorVault.CoreParams memory p) {
        p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: asset_,
            name: "Paired Curator Vault",
            symbol: "pcv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: address(0xD157),
            timelock: 1 days,
            bufferTargetWad: 0
        });
    }

    function _contribute(uint256 amount) internal {
        vm.prank(DONOR);
        escrow.contribute(amount);
    }

    function _contributeBridge(uint256 amount) internal {
        vm.prank(DONOR);
        escrow.contributeBridge(amount);
    }

    /// @dev R59 (Q93): the CDT registry bond caps the AUM of a paired vault as
    ///      well. Post the bond the curve needs at ramp 0 (20 % of the AUM above
    ///      the bond-free base) so `creditAum(aum)` is admitted. The paired
    ///      escrow under test is not touched.
    function _postCdtRegistryBondFor(uint256 aum) internal {
        uint256 bond = (aum - registry.BASE_CAP()) * registry.BOND_CURVE_START_WAD() / 1e18;
        cdt.mint(DONOR, bond);
        vm.startPrank(DONOR);
        cdt.approve(address(registry), bond);
        registry.postBond(address(vault), bond);
        vm.stopPrank();
    }

    function _succeed() internal {
        vm.prank(CURATOR_A);
        vault.setCurator(CURATOR_B);
        vm.prank(CURATOR_B);
        vault.acceptCurator();
    }

    function _openOverlappingBondWithdrawals() internal returns (uint64 unlockTime) {
        _contribute(600e6);
        _succeed();
        _contribute(400e6);

        // 0.05% of 1,200,000 canonical units leaves 400 paired units of
        // vault-wide excess. Each historical owner may request 300, but the
        // requests deliberately do not reserve that shared excess.
        _postCdtRegistryBondFor(1_200_000e18);
        allocator.credit(registry, address(vault), 1_200_000e18);
        assertEq(escrow.requiredBond(), 600e6);
        assertEq(escrow.excessBond(), 400e6);

        vm.prank(CURATOR_A);
        (,,, uint64 expiryA) = escrow.requestWithdrawal(300e6);
        vm.prank(CURATOR_B);
        (,, uint64 unlockB, uint64 expiryB) = escrow.requestWithdrawal(300e6);
        (, unlockTime,) = escrow.withdrawalRequest(CURATOR_A);
        assertEq(unlockB, unlockTime);
        assertEq(expiryB, expiryA);
    }

    function _openOverlappingBridgeWithdrawals() internal returns (uint64 unlockTime) {
        _contributeBridge(600e6);
        _succeed();
        _contributeBridge(400e6);

        // The mocked rate/exposure pair produces an exact 600 paired-unit
        // bridge floor after native-decimal rounding, leaving 400 of shared
        // executable excess across both owners.
        vm.mockCall(
            address(registry),
            abi.encodeWithSelector(registry.effectiveRate.selector, address(vault)),
            abi.encode(uint256(365e18))
        );
        vm.mockCall(
            address(registry),
            abi.encodeWithSelector(registry.redemptionExposure.selector, address(vault)),
            abi.encode(uint256(600e18) / 14)
        );
        assertEq(escrow.requiredBridge(), 600e6);
        assertEq(escrow.excessBridge(), 400e6);

        vm.prank(CURATOR_A);
        (,,, uint64 expiryA) = escrow.requestBridgeWithdrawal(300e6);
        vm.prank(CURATOR_B);
        (,, uint64 unlockB, uint64 expiryB) = escrow.requestBridgeWithdrawal(300e6);
        (, unlockTime,) = escrow.bridgeWithdrawalRequest(CURATOR_A);
        assertEq(unlockB, unlockTime);
        assertEq(expiryB, expiryA);
    }

    function _assertOverlappingBondExecutionOrder(address first, address second) internal {
        uint64 unlockTime = _openOverlappingBondWithdrawals();
        vm.warp(unlockTime);

        vm.prank(first);
        escrow.executeWithdrawal(300e6);
        assertEq(escrow.totalBonded(), 700e6);
        assertEq(escrow.excessBond(), 100e6);
        assertEq(escrow.executableAmount(second), 100e6);

        vm.prank(second);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.AmountExceedsExecutableAssets.selector, uint256(300e6), uint256(100e6)
            )
        );
        escrow.executeWithdrawal(300e6);
        assertEq(escrow.executableAmount(second), 100e6, "failed execution consumed the second request");

        vm.prank(second);
        escrow.executeWithdrawal(100e6);
        assertEq(escrow.totalBonded(), escrow.requiredBond());
        assertEq(escrow.excessBond(), 0);
        assertEq(escrow.executableAmount(first), 0);
        assertEq(escrow.executableAmount(second), 0);
    }

    function _assertOverlappingBridgeExecutionOrder(address first, address second) internal {
        uint64 unlockTime = _openOverlappingBridgeWithdrawals();
        vm.warp(unlockTime);

        vm.prank(first);
        escrow.executeBridgeWithdrawal(300e6);
        assertEq(escrow.bridgeAvailable(), 700e6);
        assertEq(escrow.excessBridge(), 100e6);
        assertEq(escrow.executableBridgeAmount(second), 100e6);

        vm.prank(second);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.AmountExceedsExecutableAssets.selector, uint256(300e6), uint256(100e6)
            )
        );
        escrow.executeBridgeWithdrawal(300e6);
        assertEq(escrow.executableBridgeAmount(second), 100e6, "failed bridge execution consumed the second request");

        vm.prank(second);
        escrow.executeBridgeWithdrawal(100e6);
        assertEq(escrow.bridgeAvailable(), escrow.requiredBridge());
        assertEq(escrow.excessBridge(), 0);
        assertEq(escrow.executableBridgeAmount(first), 0);
        assertEq(escrow.executableBridgeAmount(second), 0);
    }

    function test_FactoryBindsCanonicalEscrowAndRegistryReadsStrictly() public view {
        assertTrue(address(escrow) != address(0));
        assertEq(escrow.vault(), address(vault));
        assertEq(escrow.registry(), address(registry));
        assertEq(address(escrow.pairedAsset()), address(paired));
        assertEq(escrow.pairedScale(), 1e12);
        assertEq(registry.curatorBondEscrow(address(vault)), address(escrow));
        assertEq(registry.pairedBondOf(address(vault)), 0);
    }

    function test_ContributionIsGiftToActiveCuratorAndSurvivesSuccession() public {
        _contribute(600e6);
        _succeed();
        _contribute(400e6);

        assertEq(escrow.sharesOf(DONOR), 0, "contributor acquired a claim");
        assertEq(escrow.claimOf(CURATOR_A), 600e6, "predecessor ownership moved");
        assertEq(escrow.claimOf(CURATOR_B), 400e6, "successor contribution miscredited");
        assertEq(registry.pairedBondOf(address(vault)), 1000e6);
    }

    function test_BridgeContributionIsSeparateGiftAndSurvivesSuccession() public {
        _contribute(100e6);
        _contributeBridge(600e6);
        _succeed();
        _contributeBridge(400e6);

        assertEq(escrow.totalBonded(), 100e6);
        assertEq(escrow.bridgeAvailable(), 1000e6);
        assertEq(escrow.sharesOf(DONOR), 0);
        assertEq(escrow.bridgeSharesOf(DONOR), 0);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 600e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_B), 400e6);
        assertEq(escrow.claimOf(CURATOR_A), 100e6);
    }

    function test_BondAndBridgeWithdrawalWindowsAreIndependentAndPoolsStayDisjoint() public {
        _contribute(100e6);
        _contributeBridge(100e6);

        vm.prank(CURATOR_A);
        (, uint256 bondRequestShares, uint64 bondUnlock,) = escrow.requestWithdrawal(40e6);
        vm.prank(CURATOR_A);
        (, uint256 bridgeRequestShares, uint64 bridgeUnlock,) = escrow.requestBridgeWithdrawal(30e6);
        assertEq(bondUnlock, bridgeUnlock);

        _contribute(20e6);
        _contributeBridge(10e6);
        (uint256 liveBondRequest,,) = escrow.withdrawalRequest(CURATOR_A);
        (uint256 liveBridgeRequest,,) = escrow.bridgeWithdrawalRequest(CURATOR_A);
        assertEq(liveBondRequest, bondRequestShares);
        assertEq(liveBridgeRequest, bridgeRequestShares);

        vm.warp(bondUnlock);
        vm.prank(CURATOR_A);
        escrow.executeWithdrawal(40e6);
        assertEq(escrow.totalBonded(), 80e6);
        assertEq(escrow.bridgeAvailable(), 110e6);

        vm.prank(CURATOR_A);
        escrow.executeBridgeWithdrawal(30e6);
        assertEq(escrow.totalBonded(), 80e6);
        assertEq(escrow.bridgeAvailable(), 80e6);
    }

    function test_MultiOwnerBondRequestsShareCurrentExcessWhenFirstOwnerExecutesFirst() public {
        _assertOverlappingBondExecutionOrder(CURATOR_A, CURATOR_B);
    }

    function test_MultiOwnerBondRequestsShareCurrentExcessWhenSecondOwnerExecutesFirst() public {
        _assertOverlappingBondExecutionOrder(CURATOR_B, CURATOR_A);
    }

    function test_MultiOwnerBridgeRequestsShareCurrentExcessWhenFirstOwnerExecutesFirst() public {
        _assertOverlappingBridgeExecutionOrder(CURATOR_A, CURATOR_B);
    }

    function test_MultiOwnerBridgeRequestsShareCurrentExcessWhenSecondOwnerExecutesFirst() public {
        _assertOverlappingBridgeExecutionOrder(CURATOR_B, CURATOR_A);
    }

    function test_FloorIncreaseDuringCooldownRecomputesBothOwnersExecutableBondExcess() public {
        _contribute(600e6);
        _succeed();
        _contribute(400e6);

        vm.prank(CURATOR_A);
        (,, uint64 unlockTime,) = escrow.requestWithdrawal(300e6);
        vm.prank(CURATOR_B);
        escrow.requestWithdrawal(300e6);

        // The requests opened with no floor. Raising the floor during the
        // cooldown leaves only 100 of executable excess; neither request owns
        // or reserves that excess before execution.
        _postCdtRegistryBondFor(1_800_000e18);
        allocator.credit(registry, address(vault), 1_800_000e18);
        assertEq(escrow.requiredBond(), 900e6);
        vm.warp(unlockTime);
        assertEq(escrow.executableAmount(CURATOR_A), 100e6);
        assertEq(escrow.executableAmount(CURATOR_B), 100e6);

        vm.prank(CURATOR_A);
        escrow.executeWithdrawal(100e6);
        assertEq(escrow.totalBonded(), 900e6);
        assertEq(escrow.executableAmount(CURATOR_B), 0);

        vm.prank(CURATOR_B);
        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.AmountExceedsExecutableAssets.selector, uint256(1), uint256(0))
        );
        escrow.executeWithdrawal(1);
        assertEq(escrow.totalBonded(), escrow.requiredBond());
    }

    function test_PartialLenderYieldDebitDuringCooldownRepricesBothOwnersAndCannotReviveConsumedSnapshot() public {
        _contributeBridge(600e6);
        _succeed();
        _contributeBridge(400e6);

        vm.mockCall(
            address(registry),
            abi.encodeWithSelector(registry.effectiveRate.selector, address(vault)),
            abi.encode(uint256(365e18))
        );
        vm.mockCall(
            address(registry),
            abi.encodeWithSelector(registry.redemptionExposure.selector, address(vault)),
            abi.encode(uint256(500e18) / 14)
        );
        assertEq(escrow.requiredBridge(), 500e6);

        vm.prank(CURATOR_A);
        (,, uint64 unlockTime,) = escrow.requestBridgeWithdrawal(300e6);
        vm.prank(CURATOR_B);
        escrow.requestBridgeWithdrawal(300e6);

        // The canonical vault is the only authorized debit source. The odd
        // native-unit debit makes the 60/40 ownership split retain one
        // unassigned atom after both live claims round down.
        vm.prank(address(vault));
        assertEq(escrow.debitBridgeForLenderYield(42, 251_000_001), 251_000_001);
        assertEq(escrow.bridgeAvailable(), 748_999_999);
        assertEq(escrow.bridgeDeficit(), 251_000_001);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 449_399_999);
        assertEq(escrow.bridgeClaimOf(CURATOR_B), 299_599_999);
        assertEq(escrow.bridgeClaimOf(CURATOR_A) + escrow.bridgeClaimOf(CURATOR_B), 748_999_998);

        vm.warp(unlockTime);
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 224_699_999);
        assertEq(escrow.executableBridgeAmount(CURATOR_B), 224_699_999);

        vm.prank(CURATOR_A);
        escrow.executeBridgeWithdrawal(224_699_999);
        (uint256 roundedRequestDust,,) = escrow.bridgeWithdrawalRequest(CURATOR_A);
        assertGt(roundedRequestDust, 0, "rounding should leave request-share dust");
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 0);

        // The first execution leaves only 24.3 paired units above the current
        // vault-wide floor. B's earlier 300-unit request cannot reserve more.
        assertEq(escrow.executableBridgeAmount(CURATOR_B), 24_300_000);
        vm.prank(CURATOR_B);
        escrow.executeBridgeWithdrawal(24_300_000);
        assertEq(escrow.bridgeAvailable(), escrow.requiredBridge());
        assertEq(escrow.excessBridge(), 0);

        // A later refill creates fresh live shares for the active curator. It
        // cannot add shares to A's already-consumed request or give its
        // remaining share dust one executable native unit.
        _contributeBridge(100e6);
        (uint256 requestAfterRefill,,) = escrow.bridgeWithdrawalRequest(CURATOR_A);
        assertEq(requestAfterRefill, roundedRequestDust);
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 0);
        assertEq(escrow.bridgeAvailable(), 600e6);
        assertEq(escrow.excessBridge(), 100e6);
    }

    function test_BridgeWithdrawalWindowIsHalfOpenAndExpiryRelocksWithoutCleanup() public {
        _contributeBridge(100e6);
        vm.prank(CURATOR_A);
        (,, uint64 unlockTime, uint64 expiryTime) = escrow.requestBridgeWithdrawal(100e6);
        assertEq(unlockTime, block.timestamp + 14 days);
        assertEq(expiryTime, unlockTime + 2 days);

        vm.warp(expiryTime - 1);
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 100e6);
        vm.warp(expiryTime);
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 0);
        vm.prank(CURATOR_A);
        vm.expectRevert(
            abi.encodeWithSelector(
                CarryWithdrawalWindow.ExecutionWindowExpired.selector, uint256(expiryTime), expiryTime
            )
        );
        escrow.executeBridgeWithdrawal(1);
        assertEq(escrow.bridgeAvailable(), 100e6);
        assertTrue(escrow.cleanupExpiredBridgeRequest(CURATOR_A));
        assertFalse(escrow.cleanupExpiredBridgeRequest(CURATOR_A));
    }

    function test_BondLossCannotConsumeBridgeBacking() public {
        _contribute(100e6);
        _contributeBridge(200e6);

        vm.prank(address(vault));
        registry.debitPairedBondForLoss(address(vault), keccak256("isolated-loss"), 75e6, 0.75e18);

        assertEq(escrow.totalBonded(), 25e6);
        assertEq(escrow.bridgeAvailable(), 200e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 225e6);
    }

    function test_RequiredReserveRoundsUpTwiceIntoNativePairedUnits() public {
        _contribute(1);
        allocator.credit(registry, address(vault), 1);
        assertEq(escrow.requiredCanonicalBond(), 1);
        assertEq(escrow.requiredBond(), 1, "sub-native canonical floor rounded down");
        assertEq(escrow.requiredBondForAum(2000e18), 1e6, "arbitrary AUM reserve mismatch");
    }

    function test_BridgeFloorSaturatesAtFirstUnrepresentableRateBoundary() public {
        BondToken token = new BondToken("Wide Paired", "WPAIR", 18);
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow wideEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(token), address(0));
        uint256 denominator = 365e18;
        uint256 lastRateBelowOverflow = denominator / 14;

        tracked.setEffectiveRate(address(callbackVault), lastRateBelowOverflow);
        uint256 nearLimit = wideEscrow.requiredCanonicalBridgeForAum(type(uint256).max);
        assertLt(nearLimit, type(uint256).max);

        tracked.setEffectiveRate(address(callbackVault), lastRateBelowOverflow + 1);
        assertEq(wideEscrow.requiredCanonicalBridgeForAum(type(uint256).max), type(uint256).max);
    }

    function test_CoverageRejectsEscrowOutsideCanonicalFactoryBinding() public {
        CuratorBondEscrow rogue = new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.NotCanonicalEscrow.selector,
                address(vault),
                registry.curatorBondEscrow(address(vault))
            )
        );
        rogue.enforceCoverage(1);
    }

    function test_WithdrawalUsesIndependentFourteenDayAndExactTwoDayWindow() public {
        _contribute(1000e6);
        allocator.credit(registry, address(vault), 200e18); // 0.1 Q reserve

        vm.prank(CURATOR_A);
        (, uint256 requestedShares, uint64 unlockTime, uint64 expiryTime) = escrow.requestWithdrawal(300e6);
        assertEq(unlockTime, block.timestamp + 14 days);
        assertEq(expiryTime, unlockTime + 2 days);

        _contribute(500e6); // same curator; excluded from the open share snapshot
        vm.warp(unlockTime);
        assertEq(escrow.executableAmount(CURATOR_A), 300e6);
        vm.prank(CURATOR_A);
        escrow.executeWithdrawal(100e6);
        (uint256 remainingShares,,) = escrow.withdrawalRequest(CURATOR_A);
        assertLt(remainingShares, requestedShares);

        vm.warp(expiryTime);
        vm.prank(CURATOR_A);
        vm.expectRevert(
            abi.encodeWithSelector(
                CarryWithdrawalWindow.ExecutionWindowExpired.selector, uint256(expiryTime), expiryTime
            )
        );
        escrow.executeWithdrawal(1);
    }

    function test_OwedPhiBlocksBondExecutionWithoutConsumingRequestButBridgeStaysLive() public {
        _contribute(100e6);
        _contributeBridge(100e6);

        vm.prank(CURATOR_A);
        (, uint256 bondRequestShares, uint64 unlockTime,) = escrow.requestWithdrawal(40e6);
        vm.prank(CURATOR_A);
        (,, uint64 bridgeUnlock,) = escrow.requestBridgeWithdrawal(30e6);
        assertEq(bridgeUnlock, unlockTime);

        vm.warp(unlockTime);
        uint256 owed = 11e18;
        vm.mockCall(
            address(registry), abi.encodeWithSelector(registry.owedPhi.selector, address(vault)), abi.encode(owed)
        );
        assertEq(escrow.executableAmount(CURATOR_A), 0);
        assertEq(escrow.executableBridgeAmount(CURATOR_A), 30e6);

        uint256 bondedBefore = escrow.totalBonded();
        uint256 sharesBefore = escrow.sharesOf(CURATOR_A);
        vm.prank(CURATOR_A);
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.OutstandingPhi.selector, address(vault), owed));
        escrow.executeWithdrawal(10e6);
        (uint256 remainingRequestShares,,) = escrow.withdrawalRequest(CURATOR_A);
        assertEq(remainingRequestShares, bondRequestShares);
        assertEq(escrow.totalBonded(), bondedBefore);
        assertEq(escrow.sharesOf(CURATOR_A), sharesBefore);

        vm.prank(CURATOR_A);
        escrow.executeBridgeWithdrawal(30e6);
        assertEq(escrow.bridgeAvailable(), 70e6);
    }

    function test_LossDebitIsExactOnceAndProRataAcrossHistoricalCurators() public {
        paired.mint(address(allocator), 100e6);
        vm.startPrank(address(allocator));
        paired.approve(address(vault), 100e6);
        vault.deposit(100e6, DONOR);
        vm.stopPrank();
        uint256 baselineBefore = vault.lastSettledAssets();

        _contribute(600e6);
        _succeed();
        _contribute(400e6);
        bytes32 incidentId = keccak256("loss-1");

        vm.prank(address(vault));
        uint256 debited = registry.debitPairedBondForLoss(address(vault), incidentId, 250e6, 0.25e18);

        assertEq(debited, 250e6);
        assertEq(escrow.claimOf(CURATOR_A), 450e6);
        assertEq(escrow.claimOf(CURATOR_B), 300e6);
        assertEq(registry.pairedBondOf(address(vault)), 750e6);
        assertEq(vault.idleLedger(), 350e6, "recap was not credited to backing");
        assertEq(vault.lastSettledAssets(), baselineBefore, "recap raised the high-water baseline");

        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.IncidentAlreadyProcessed.selector, incidentId));
        registry.debitPairedBondForLoss(address(vault), incidentId, 1, 1);
    }

    function test_LossShrinksOpenRequestAndLaterFundingCannotReviveIt() public {
        _contribute(600e6);
        _succeed();
        _contribute(400e6);
        vm.prank(CURATOR_A);
        escrow.requestWithdrawal(300e6);

        vm.prank(address(vault));
        registry.debitPairedBondForLoss(address(vault), keccak256("loss-2"), 500e6, 0.5e18);
        _contribute(500e6);

        (, uint64 unlockTime,) = escrow.withdrawalRequest(CURATOR_A);
        vm.warp(unlockTime);
        assertEq(escrow.executableAmount(CURATOR_A), 150e6);
    }

    function test_PhiDebitTransfersExactBondWithoutVaultCallback() public {
        _contribute(100e6);
        bytes32 incidentId = keccak256("phi-exact");
        uint256 idleBefore = vault.idleLedger();

        vm.prank(address(registry));
        uint256 debited = escrow.debitPhi(incidentId, 25e6, PHI_RECIPIENT);

        assertEq(debited, 25e6);
        assertEq(escrow.totalBonded(), 75e6);
        assertEq(escrow.claimOf(CURATOR_A), 75e6);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 25e6);
        assertEq(paired.balanceOf(address(escrow)), 75e6);
        assertEq(vault.idleLedger(), idleBefore, "phi invoked loss recap callback");
        assertTrue(escrow.phiIncidentProcessed(incidentId));
        assertFalse(escrow.incidentProcessed(incidentId), "phi reused loss incident namespace");
    }

    function test_PhiDebitReducesTwoHistoricalOwnersProRata() public {
        _contribute(600e6);
        _succeed();
        _contribute(400e6);

        vm.prank(address(registry));
        escrow.debitPhi(keccak256("phi-pro-rata"), 250e6, PHI_RECIPIENT);

        assertEq(escrow.claimOf(CURATOR_A), 450e6);
        assertEq(escrow.claimOf(CURATOR_B), 300e6);
        assertEq(escrow.totalShares(), 1000e6 * 1e18);
    }

    function test_PhiDebitCannotConsumeBridgeCustody() public {
        _contribute(100e6);
        _contributeBridge(200e6);

        vm.prank(address(registry));
        escrow.debitPhi(keccak256("phi-bridge-isolation"), 75e6, PHI_RECIPIENT);

        assertEq(escrow.totalBonded(), 25e6);
        assertEq(escrow.bridgeAvailable(), 200e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 225e6);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 75e6);
    }

    function test_PhiDebitRejectsZeroAndDuplicateIncident() public {
        _contribute(100e6);
        vm.prank(address(registry));
        vm.expectRevert(ICuratorBondEscrow.ZeroPhiIncidentId.selector);
        escrow.debitPhi(bytes32(0), 1, PHI_RECIPIENT);

        bytes32 incidentId = keccak256("phi-duplicate");
        vm.prank(address(registry));
        escrow.debitPhi(incidentId, 1, PHI_RECIPIENT);
        vm.prank(address(registry));
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.PhiIncidentAlreadyProcessed.selector, incidentId));
        escrow.debitPhi(incidentId, 1, PHI_RECIPIENT);

        assertEq(escrow.totalBonded(), 100e6 - 1);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 1);
    }

    function test_PhiDebitRejectsZeroAmountWithoutConsumingIncident() public {
        _contribute(100e6);
        bytes32 incidentId = keccak256("phi-zero-amount");

        vm.prank(address(registry));
        vm.expectRevert(ICuratorBondEscrow.ZeroPhiAmount.selector);
        escrow.debitPhi(incidentId, 0, PHI_RECIPIENT);

        assertEq(escrow.totalBonded(), 100e6);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 0);
        assertFalse(escrow.phiIncidentProcessed(incidentId));
    }

    function test_PhiDebitPartiallyPaysAvailableBondAndLatchesIncident() public {
        _contribute(100e6);
        _contributeBridge(200e6);
        bytes32 incidentId = keccak256("phi-partial");
        uint256 idleBefore = vault.idleLedger();

        vm.prank(address(registry));
        uint256 debited = escrow.debitPhi(incidentId, 150e6, PHI_RECIPIENT);

        assertEq(debited, 100e6);
        assertEq(escrow.totalBonded(), 0);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 100e6);
        assertEq(escrow.bridgeAvailable(), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 200e6);
        assertEq(vault.idleLedger(), idleBefore, "partial phi invoked loss recap callback");
        assertTrue(escrow.phiIncidentProcessed(incidentId));
    }

    function test_PhiDebitWithZeroBondLatchesIncidentWithoutTouchingBridge() public {
        _contributeBridge(200e6);
        bytes32 incidentId = keccak256("phi-zero-bond");
        uint256 idleBefore = vault.idleLedger();

        vm.prank(address(registry));
        uint256 debited = escrow.debitPhi(incidentId, 50e6, PHI_RECIPIENT);

        assertEq(debited, 0);
        assertEq(escrow.totalBonded(), 0);
        assertEq(paired.balanceOf(PHI_RECIPIENT), 0);
        assertEq(escrow.bridgeAvailable(), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 200e6);
        assertEq(vault.idleLedger(), idleBefore, "zero-bond phi invoked loss recap callback");
        assertTrue(escrow.phiIncidentProcessed(incidentId));
    }

    function test_PhiDebitRejectsUnauthorizedCaller() public {
        _contribute(100e6);
        bytes32 incidentId = keccak256("phi-unauthorized");

        vm.prank(DONOR);
        vm.expectRevert(abi.encodeWithSelector(ICuratorBondEscrow.NotRegistry.selector, DONOR));
        escrow.debitPhi(incidentId, 1, PHI_RECIPIENT);

        assertFalse(escrow.phiIncidentProcessed(incidentId));
    }

    function test_PhiDebitRejectsZeroRecipient() public {
        _contribute(100e6);
        bytes32 incidentId = keccak256("phi-zero-recipient");

        vm.prank(address(registry));
        vm.expectRevert(ICuratorBondEscrow.ZeroPhiRecipient.selector);
        escrow.debitPhi(incidentId, 1, address(0));

        assertEq(escrow.totalBonded(), 100e6);
        assertFalse(escrow.phiIncidentProcessed(incidentId));
    }

    function test_PhiDebitRejectsInexactDeliveryAtomically() public {
        BondFeeToken feeToken = new BondFeeToken();
        feeToken.setFeeEnabled(false);
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        feeEscrow.contribute(100);
        vm.stopPrank();
        feeToken.setFeeEnabled(true);
        bytes32 incidentId = keccak256("phi-inexact-delivery");

        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.InexactPhiDebit.selector, uint256(50), uint256(50), uint256(49))
        );
        tracked.debitPhi(ICuratorBondEscrow(address(feeEscrow)), incidentId, 50, PHI_RECIPIENT);

        assertEq(feeEscrow.totalBonded(), 100);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 100);
        assertEq(feeToken.balanceOf(PHI_RECIPIENT), 0);
        assertFalse(feeEscrow.phiIncidentProcessed(incidentId));
    }

    function test_ContributionRejectsFeeOnTransferPairedAsset() public {
        BondFeeToken feeToken = new BondFeeToken();
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactContribution.selector, uint256(100), uint256(100), uint256(99)
            )
        );
        feeEscrow.contribute(100);
        vm.stopPrank();

        assertEq(feeEscrow.totalBonded(), 0);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 0);
        assertEq(feeToken.balanceOf(DONOR), 100);
    }

    function test_BridgeContributionRejectsFeeOnTransferPairedAsset() public {
        BondFeeToken feeToken = new BondFeeToken();
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactBridgeContribution.selector, uint256(100), uint256(100), uint256(99)
            )
        );
        feeEscrow.contributeBridge(100);
        vm.stopPrank();

        assertEq(feeEscrow.bridgeAvailable(), 0);
        assertEq(feeEscrow.bridgeTotalShares(), 0);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 0);
    }

    function test_BridgeWithdrawalRejectsFeeTokenAndPreservesAccounting() public {
        BondFeeToken feeToken = new BondFeeToken();
        feeToken.setFeeEnabled(false);
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        feeEscrow.contributeBridge(100);
        vm.stopPrank();
        vm.prank(CURATOR_A);
        (, uint256 requestShares, uint64 unlockTime,) = feeEscrow.requestBridgeWithdrawal(100);

        vm.warp(unlockTime);
        feeToken.setFeeEnabled(true);
        vm.prank(CURATOR_A);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactBridgeWithdrawal.selector, uint256(50), uint256(50), uint256(49)
            )
        );
        feeEscrow.executeBridgeWithdrawal(50);

        (uint256 remainingShares,,) = feeEscrow.bridgeWithdrawalRequest(CURATOR_A);
        assertEq(remainingShares, requestShares);
        assertEq(feeEscrow.bridgeAvailable(), 100);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 100);
    }

    function test_WithdrawalRejectsInexactRecipientAndPreservesAccounting() public {
        BondFeeToken feeToken = new BondFeeToken();
        feeToken.setFeeEnabled(false);
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        feeEscrow.contribute(100);
        vm.stopPrank();
        vm.prank(CURATOR_A);
        (, uint256 requestShares, uint64 unlockTime,) = feeEscrow.requestWithdrawal(100);

        vm.warp(unlockTime);
        feeToken.setFeeEnabled(true);
        vm.prank(CURATOR_A);
        vm.expectRevert(
            abi.encodeWithSelector(ICuratorBondEscrow.InexactWithdrawal.selector, uint256(50), uint256(50), uint256(49))
        );
        feeEscrow.executeWithdrawal(50);

        (uint256 remainingShares,,) = feeEscrow.withdrawalRequest(CURATOR_A);
        assertEq(remainingShares, requestShares);
        assertEq(feeEscrow.totalBonded(), 100);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 100);
        assertEq(feeToken.balanceOf(CURATOR_A), 0);
    }

    function test_LossDebitRejectsInexactRecapitalization() public {
        BondFeeToken feeToken = new BondFeeToken();
        feeToken.setFeeEnabled(false);
        BondCallbackVault callbackVault = new BondCallbackVault(CURATOR_A);
        BondTrackedRegistry tracked = new BondTrackedRegistry();
        CuratorBondEscrow feeEscrow =
            new CuratorBondEscrow(address(callbackVault), address(tracked), address(feeToken), address(0));
        feeToken.mint(DONOR, 100);
        vm.startPrank(DONOR);
        feeToken.approve(address(feeEscrow), 100);
        feeEscrow.contribute(100);
        vm.stopPrank();
        feeToken.setFeeEnabled(true);

        bytes32 incidentId = keccak256("fee-token-loss");
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InexactRecapitalization.selector, uint256(50), uint256(50), uint256(49)
            )
        );
        tracked.debit(ICuratorBondEscrow(address(feeEscrow)), incidentId, 50);

        assertEq(feeEscrow.totalBonded(), 100);
        assertEq(feeToken.balanceOf(address(feeEscrow)), 100);
        assertFalse(feeEscrow.incidentProcessed(incidentId));
    }

    function test_NegativeRebaseBlocksContributionWithdrawalAndLossDebit() public {
        _contribute(1000e6);
        vm.prank(CURATOR_A);
        (,, uint64 unlockTime,) = escrow.requestWithdrawal(1000e6);
        vm.warp(unlockTime);
        paired.burn(address(escrow), 1);

        vm.prank(DONOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientBacking.selector, uint256(1000e6 - 1), uint256(1000e6)
            )
        );
        escrow.contribute(1);

        vm.prank(CURATOR_A);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientBacking.selector, uint256(1000e6 - 1), uint256(1000e6)
            )
        );
        escrow.executeWithdrawal(1);

        vm.prank(address(registry));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientBacking.selector, uint256(1000e6 - 1), uint256(1000e6)
            )
        );
        escrow.debitForLoss(keccak256("underbacked"), 1);

        bytes32 phiIncidentId = keccak256("phi-underbacked");
        vm.prank(address(registry));
        vm.expectRevert(
            abi.encodeWithSelector(
                ICuratorBondEscrow.InsufficientBacking.selector, uint256(1000e6 - 1), uint256(1000e6)
            )
        );
        escrow.debitPhi(phiIncidentId, 1, PHI_RECIPIENT);
        assertFalse(escrow.phiIncidentProcessed(phiIncidentId));
    }

    function test_NegativeRebaseAcrossBridgeBlocksEveryValueMove() public {
        _contribute(100e6);
        _contributeBridge(200e6);
        vm.prank(CURATOR_A);
        (,, uint64 unlockTime,) = escrow.requestBridgeWithdrawal(100e6);
        vm.warp(unlockTime);
        paired.burn(address(escrow), 1);

        bytes memory underbacked =
            abi.encodeWithSelector(ICuratorBondEscrow.InsufficientBacking.selector, uint256(300e6 - 1), uint256(300e6));
        vm.prank(DONOR);
        vm.expectRevert(underbacked);
        escrow.contributeBridge(1);

        vm.prank(CURATOR_A);
        vm.expectRevert(underbacked);
        escrow.executeBridgeWithdrawal(1);

        vm.prank(address(registry));
        vm.expectRevert(underbacked);
        escrow.debitForLoss(keccak256("bridge-underbacked"), 1);
    }

    function test_DirectDonationRemainsOutsideBondOwnership() public {
        _contribute(100e6);
        vm.prank(DONOR);
        paired.transfer(address(escrow), 50e6);

        assertEq(escrow.totalBonded(), 100e6);
        assertEq(escrow.claimOf(CURATOR_A), 100e6);
        assertEq(paired.balanceOf(address(escrow)), 150e6);

        _contribute(100e6);
        assertEq(escrow.totalBonded(), 200e6);
        assertEq(escrow.claimOf(CURATOR_A), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 250e6);
    }

    function test_DirectDonationRemainsOutsideBothPoolsAndBridgeOwnership() public {
        _contribute(100e6);
        _contributeBridge(200e6);
        vm.prank(DONOR);
        paired.transfer(address(escrow), 50e6);

        assertEq(escrow.totalBonded(), 100e6);
        assertEq(escrow.bridgeAvailable(), 200e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 200e6);
        assertEq(paired.balanceOf(address(escrow)), 350e6);

        _contributeBridge(100e6);
        assertEq(escrow.bridgeAvailable(), 300e6);
        assertEq(escrow.bridgeClaimOf(CURATOR_A), 300e6);
        assertEq(paired.balanceOf(address(escrow)), 450e6);
    }

    function test_FactoryRejectsVaultWhoseAssetIsNotCanonicalPaired() public {
        BondToken foreign = new BondToken("Foreign", "BAD", 6);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVaultFactory.PairedAssetIdentityMismatch.selector,
                address(transmuter),
                address(foreign),
                address(paired)
            )
        );
        factory.createCuratorVault(_params(address(foreign)), bytes32("foreign-pair"));
    }
}
