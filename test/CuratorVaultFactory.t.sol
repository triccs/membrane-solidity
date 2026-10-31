// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CuratorVaultFactory, CuratorVaultInitCodeStore} from "../contracts/CuratorVaultFactory.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorRedemptionFacet} from "../contracts/vaults/CuratorRedemptionFacet.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {KeeperExecutionReserveEscrow} from "../contracts/vaults/KeeperExecutionReserveEscrow.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorEscrowDeployer} from "../contracts/vaults/CuratorEscrowDeployer.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorInitCodeStores,
    deployCuratorVaultFactory
} from "./mocks/MockDeploymentVaultProvenance.sol";

/// @dev Minimal mintable ERC20 — CDT / deposit-asset stand-in.
contract MockToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MutableFactoryToken is MockToken {
    uint8 private _mutableDecimals;

    constructor(uint8 decimals_) MockToken("Mutable paired", "MP") {
        _mutableDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _mutableDecimals;
    }

    function setDecimals(uint8 decimals_) external {
        _mutableDecimals = decimals_;
    }
}

contract FactoryDecimalIdentity {
    address public immutable pairedAsset;
    uint8 public immutable pairedAssetDecimals;
    uint256 public immutable pairedScale;

    constructor(address asset_, uint8 decimals_) {
        pairedAsset = asset_;
        pairedAssetDecimals = decimals_;
        uint8 delta = decimals_ > 18 ? decimals_ - 18 : 18 - decimals_;
        pairedScale = 10 ** uint256(delta);
    }
}

contract MutableFactoryPairedAsset {
    address public pairedAsset;

    constructor(address asset_) {
        pairedAsset = asset_;
    }

    function setPairedAsset(address asset_) external {
        pairedAsset = asset_;
    }
}

contract FactoryCdpSource {
    address public immutable liquidationEngine = address(this);
}

contract FactoryAllocatorSource {
    address public immutable cdp;

    constructor(address cdp_) {
        cdp = cdp_;
    }

    function depositFor(CuratorVault vault, IERC20 token, address user, uint256 amount)
        external
        returns (uint256 shares)
    {
        token.approve(address(vault), amount);
        shares = vault.deposit(amount, user);
    }

    function setQueue(CuratorVault vault, address[] calldata queue) external {
        vault.setSupplyQueue(queue);
    }

    function redeemFor(CuratorVault vault, address user, uint256 shares) external returns (uint256 assets) {
        assets = vault.allocatorRedeem(user, shares);
    }

    function onSharesBurned(address, uint256, uint256) external pure returns (uint256 principalDebited) {
        return 0;
    }
}

contract FactoryRegistrySource {
    address public immutable curatorAllocator;
    address public immutable transmuter;

    constructor(address curatorAllocator_, address transmuter_) {
        curatorAllocator = curatorAllocator_;
        transmuter = transmuter_;
    }

    function trackedAum(address) external pure returns (uint256) {
        return 0;
    }
}

contract FactoryCarryVenue is ERC4626 {
    using Math for uint256;

    constructor(IERC20 asset_) ERC20("Factory carry venue", "fcv") ERC4626(asset_) {}

    function _convertToShares(uint256 assets, Math.Rounding rounding) internal view override returns (uint256) {
        return assets.mulDiv(1, 40, rounding);
    }

    function _convertToAssets(uint256 shares, Math.Rounding rounding) internal view override returns (uint256) {
        return shares.mulDiv(40, 1, rounding);
    }

    function markLoss(address receiver, uint256 amount) external {
        IERC20(asset()).transfer(receiver, amount);
    }
}

contract FactoryLossVenue is ERC4626 {
    constructor(IERC20 asset_) ERC20("Factory loss venue", "flv") ERC4626(asset_) {}

    function markLoss(address receiver, uint256 amount) external {
        IERC20(asset()).transfer(receiver, amount);
    }
}

contract WrongCarryLedgerIdentity {
    function implementationSelf() external pure returns (address) {
        return address(0);
    }
}

/// @title CuratorVaultFactoryTest
/// @notice Creation, recognition mapping, CREATE2 salt determinism, and the
///         full-args event for the constructor-based curator-vault factory.
contract CuratorVaultFactoryTest is Test {
    CuratorVaultFactory internal factory;
    MockToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant REVDIST = address(0xDDDD);
    address internal constant DRAW = address(0xD4A9);
    address internal constant CREATOR = address(0xC7EA704);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant SUCCESSOR = address(0x5CCCE550);
    address internal constant ATTACKER = address(0xBAD);
    address internal cdpSource;
    FactoryAllocatorSource internal allocatorSource;
    FactoryRegistrySource internal registrySource;

    event CuratorVaultCreated(
        address indexed vault, address indexed creator, bytes32 indexed salt, CuratorVault.CoreParams params
    );

    function setUp() public {
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        cdt = new MockToken("CDT", "CDT");
        cdpSource = address(new FactoryCdpSource());
        allocatorSource = new FactoryAllocatorSource(cdpSource);
        registrySource = new FactoryRegistrySource(address(allocatorSource), DRAW);
    }

    /// @dev A valid CDT-instance CoreParams (asset == cdt ⇒ drawTracker may be
    ///      zero; here we still pass a non-zero one for realism).
    function _params() internal view returns (CuratorVault.CoreParams memory p) {
        p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(cdt),
            name: "Curator CDT Vault",
            symbol: "cvCDT",
            cdt: address(cdt),
            registry: address(registrySource),
            drawTracker: DRAW,
            revenueDistributor: REVDIST,
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
    }

    function _completeOwnerlessSetup(CuratorVault vault) internal {
        vm.prank(OWNER);
        vault.setCdpContract(cdpSource);
        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
    }

    function _pairedParams(address asset, address registry_, address tracker)
        internal
        view
        returns (CuratorVault.CoreParams memory p)
    {
        p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: asset,
            name: "Curator paired vault",
            symbol: "cvPAIR",
            cdt: address(cdt),
            registry: registry_,
            drawTracker: tracker,
            revenueDistributor: REVDIST,
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
    }

    // ================================================================
    // Creation + recognition mapping
    // ================================================================

    function test_CreatePairedVaultRequiresCurrentMetadataToMatchCanonicalLatchedIdentity() public {
        MutableFactoryToken paired = new MutableFactoryToken(18);
        FactoryDecimalIdentity tracker = new FactoryDecimalIdentity(address(paired), 18);
        FactoryDecimalIdentity allocator = new FactoryDecimalIdentity(address(paired), 18);
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocator), address(tracker));
        paired.setDecimals(6);

        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVaultFactory.PairedDecimalIdentityMismatch.selector,
                address(tracker),
                uint8(6),
                uint8(18),
                uint256(1e12),
                uint256(1)
            )
        );
        factory.createCuratorVault(
            _pairedParams(address(paired), address(localRegistry), address(tracker)), bytes32("metadata-drift")
        );
    }

    function test_CreatePairedVaultRequiresAllocatorAndTransmuterIdentityToAgree() public {
        MutableFactoryToken paired = new MutableFactoryToken(18);
        FactoryDecimalIdentity tracker = new FactoryDecimalIdentity(address(paired), 18);
        FactoryDecimalIdentity allocator = new FactoryDecimalIdentity(address(paired), 6);
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocator), address(tracker));

        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVaultFactory.PairedDecimalIdentityMismatch.selector,
                address(allocator),
                uint8(18),
                uint8(6),
                uint256(1),
                uint256(1e12)
            )
        );
        factory.createCuratorVault(
            _pairedParams(address(paired), address(localRegistry), address(tracker)), bytes32("allocator-drift")
        );
    }

    function test_CreatePairedVaultAcceptsOneCanonicalLatchedIdentity() public {
        MutableFactoryToken paired = new MutableFactoryToken(24);
        FactoryDecimalIdentity tracker = new FactoryDecimalIdentity(address(paired), 24);
        FactoryDecimalIdentity allocator = new FactoryDecimalIdentity(address(paired), 24);
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocator), address(tracker));

        address vault = factory.createCuratorVault(
            _pairedParams(address(paired), address(localRegistry), address(tracker)), bytes32("identity-match")
        );
        assertTrue(factory.isCuratorVault(vault));
        address recovery = factory.bridgeRecoveryLedgerOf(vault);
        address escrow = factory.bondEscrowOf(vault);
        assertEq(recovery, factory.predictBridgeRecoveryLedger(vault));
        assertEq(recovery.code.length, 45, "recovery satellite is not EIP-1167");
        BridgeRecoveryLedger recoveryLedger = BridgeRecoveryLedger(recovery);
        assertTrue(recoveryLedger.initialized());
        assertEq(recoveryLedger.factory(), address(factory));
        assertEq(recoveryLedger.vault(), vault);
        assertEq(recoveryLedger.authorized(), escrow);
        assertEq(recoveryLedger.implementationSelf(), factory.bridgeRecoveryLedgerImplementation());
        assertEq(address(CuratorBondEscrow(escrow).bridgeRecoveryLedger()), recovery);
        assertEq(CuratorBondEscrow(escrow).vault(), vault);
        assertEq(CuratorBondEscrow(escrow).registry(), address(localRegistry));
        assertEq(address(CuratorBondEscrow(escrow).pairedAsset()), address(paired));
        assertEq(
            factory.bridgeRecoveryLedgerImplementation().codehash, factory.bridgeRecoveryLedgerImplementationCodeHash()
        );
        _assertKeeperReserveBinding(vault);
    }

    function test_Create_DeploysAndRecognizes() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(1));
        address predictedVault = factory.predictCuratorVault(p, salt);
        address predictedLedger = factory.predictCarryLedger(predictedVault);
        vm.prank(CREATOR);
        address vault = factory.createCuratorVault(p, salt);

        assertTrue(vault != address(0));
        assertTrue(factory.isCuratorVault(vault));
        // Factory provenance exists immediately, but deployed-principal
        // admission stays closed until the temporary owner is removed.
        assertFalse(factory.isFactoryVault(vault));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(factory.allVaults(0), vault);
        assertEq(factory.carryLedgerOf(vault), predictedLedger);
        _assertKeeperReserveBinding(vault);
        assertEq(factory.bridgeRecoveryLedgerOf(vault), address(0), "CDT vault should not have recovery ledger");
        assertEq(predictedLedger.code.length, 45, "carry satellite is not EIP-1167");
        CuratorCarryLedger ledger = CuratorCarryLedger(predictedLedger);
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.vault(), vault);
        assertEq(ledger.asset(), address(cdt));
        assertEq(ledger.registry(), address(registrySource));
        assertEq(ledger.implementationSelf(), factory.carryLedgerImplementation());
        assertEq(factory.carryLedgerImplementation().codehash, factory.carryLedgerImplementationCodeHash());

        // Constructor wiring landed as immutables (byte-identical template).
        CuratorVault cv = CuratorVault(vault);
        assertEq(cv.owner(), OWNER);
        assertEq(cv.asset(), address(cdt));
        assertEq(address(cv.registry()), address(registrySource));
        assertEq(cv.revenueDistributor(), REVDIST);
        assertEq(cv.timelock(), 1 days);
        assertEq(cv.bufferTargetWad(), 1e17);

        _completeOwnerlessSetup(cv);
        assertEq(cv.owner(), address(0));
        assertEq(cv.curator(), CURATOR);
        assertTrue(factory.isFactoryVault(vault));
        assertEq(ledger.currentCurator(), CURATOR, "vault constructor did not install mapped ledger");
    }

    function test_RegistryHardSyncCheckpointsExactDrawRetireAndRedemptionHistory() public {
        CuratorRegistry canonical = new CuratorRegistry(OWNER, address(0xB0B), IERC20(address(cdt)));
        vm.startPrank(OWNER);
        canonical.initialize(REVDIST, address(factory), address(0xE491E), address(allocatorSource));
        canonical.setTransmuter(DRAW);
        vm.stopPrank();

        CuratorVault.CoreParams memory p = _params();
        p.registry = address(canonical);
        CuratorVault vault = CuratorVault(factory.createCuratorVault(p, bytes32("raw-exposure-history")));
        _completeOwnerlessSetup(vault);
        canonical.list(address(vault));
        CuratorCarryLedger ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));
        assertEq(ledger.registry(), address(canonical), "factory did not bind canonical registry");

        vm.prank(DRAW);
        canonical.syncRedemptionExposure(address(vault), 100); // draw
        vm.warp(block.timestamp + 10);
        vm.prank(DRAW);
        canonical.syncRedemptionExposure(address(vault), 60); // retire
        vm.warp(block.timestamp + 5);
        vm.prank(DRAW);
        canonical.syncRedemptionExposure(address(vault), 25); // redemption

        assertEq(ledger.exposureCheckpointCount(), 3);
        ICuratorCarryLedger.ExposureCheckpoint memory drawPoint = ledger.exposureCheckpointAt(0);
        ICuratorCarryLedger.ExposureCheckpoint memory retirePoint = ledger.exposureCheckpointAt(1);
        ICuratorCarryLedger.ExposureCheckpoint memory redemptionPoint = ledger.exposureCheckpointAt(2);
        assertEq(drawPoint.liveExposure, 100);
        assertEq(drawPoint.cumulativeExposureSeconds, 0);
        assertEq(retirePoint.liveExposure, 60);
        assertEq(retirePoint.cumulativeExposureSeconds, 1000);
        assertEq(redemptionPoint.liveExposure, 25);
        assertEq(redemptionPoint.cumulativeExposureSeconds, 1300);
        assertEq(canonical.redemptionExposure(address(vault)), 25);
    }

    function test_RegistryCheckpointFailureRollsBackExposureMutation() public {
        CuratorRegistry canonical = new CuratorRegistry(OWNER, address(0xB0B), IERC20(address(cdt)));
        vm.startPrank(OWNER);
        canonical.initialize(REVDIST, address(factory), address(0xE491E), address(allocatorSource));
        canonical.setTransmuter(DRAW);
        vm.stopPrank();

        CuratorVault.CoreParams memory p = _params();
        p.registry = address(canonical);
        CuratorVault vault = CuratorVault(factory.createCuratorVault(p, bytes32("raw-exposure-rollback")));
        _completeOwnerlessSetup(vault);
        canonical.list(address(vault));
        address ledgerAddress = factory.carryLedgerOf(address(vault));
        vm.prank(DRAW);
        canonical.syncRedemptionExposure(address(vault), 100);

        vm.mockCallRevert(
            ledgerAddress,
            abi.encodeWithSelector(ICuratorCarryLedger.recordExposureCheckpoint.selector),
            abi.encodeWithSelector(CuratorCarryLedger.NotRegistry.selector)
        );
        vm.prank(DRAW);
        vm.expectRevert(CuratorCarryLedger.NotRegistry.selector);
        canonical.syncRedemptionExposure(address(vault), 40);

        assertEq(canonical.redemptionExposure(address(vault)), 100, "registry exposure escaped rollback");
        assertEq(CuratorCarryLedger(ledgerAddress).liveExposure(), 100, "ledger exposure changed on failure");
        assertEq(CuratorCarryLedger(ledgerAddress).exposureCheckpointCount(), 1);
        vm.clearMockedCalls();
    }

    /// @dev Exact-instance regression: an owned CuratorVault must never satisfy
    ///      the factory gate consumed by deployed-principal admission.
    function test_Regression_OwnedCuratorVaultCannotBeAdmitted() public {
        CuratorVault vault = CuratorVault(factory.createCuratorVault(_params(), bytes32("ownerless-regression")));
        assertTrue(factory.isCuratorVault(address(vault)), "factory provenance missing");
        assertFalse(factory.isFactoryVault(address(vault)), "owned vault entered admission");

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CdpContractNotWired.selector);
        vault.renounceOwnership();

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CdpContractNotWired.selector);
        vault.setCdpContract(address(0xCD0));

        // A contract cannot self-certify as Cdp merely by returning a live
        // LiquidationEngine. It must match the registry's allocator->Cdp wire.
        address fakeCdp = address(new FactoryCdpSource());
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CdpContractNotWired.selector);
        vault.setCdpContract(fakeCdp);

        vm.prank(OWNER);
        vault.setCdpContract(cdpSource);
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CuratorNotAccepted.selector);
        vault.renounceOwnership();

        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.CuratorNotAccepted.selector);
        vault.renounceOwnership();

        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.setCurator(SUCCESSOR);
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.setBufferTargetWad(2e17);
        address[] memory emptyQueue = new address[](0);

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotAllocator.selector);
        vault.setSupplyQueue(emptyQueue);

        // Legacy allocator authority remains usable while the instance is
        // explicitly mutable and therefore inadmissible.
        vm.prank(OWNER);
        vault.setIsAllocator(ATTACKER, true);
        vm.prank(ATTACKER);
        vault.setSupplyQueue(emptyQueue);

        vm.prank(OWNER);
        vault.renounceOwnership();

        assertEq(vault.owner(), address(0));
        assertEq(vault.curator(), CURATOR, "setup owner replaced accepted curator");
        assertTrue(factory.isFactoryVault(address(vault)), "ownerless vault not admitted");

        // An owner-granted allocator cannot retain routing power after the
        // setup owner is permanently removed.
        vm.prank(ATTACKER);
        vm.expectRevert(CuratorVault.NotAllocator.selector);
        vault.setSupplyQueue(emptyQueue);
        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotAllocator.selector);
        vault.setSupplyQueue(emptyQueue);
    }

    function test_CuratorControlsTwoStepSuccessionAfterOwnerRemoval() public {
        CuratorVault vault = CuratorVault(factory.createCuratorVault(_params(), bytes32("ownerless-succession")));
        _completeOwnerlessSetup(vault);

        vm.prank(OWNER);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.setBufferTargetWad(2e17);

        vm.prank(CURATOR);
        vault.setCurator(SUCCESSOR);
        assertEq(vault.curator(), CURATOR, "proposal changed active curator");

        vm.prank(SUCCESSOR);
        vault.acceptCurator();
        assertEq(vault.curator(), SUCCESSOR, "successor did not become active");
        assertEq(vault.owner(), address(0), "succession restored ownership");

        vm.prank(CURATOR);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.setBufferTargetWad(2e17);
        vm.prank(SUCCESSOR);
        vault.setBufferTargetWad(2e17);
        assertEq(vault.bufferTargetWad(), 2e17);

        CuratorCarryLedger ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));
        assertEq(ledger.curatorTenureCount(), 2);
        CuratorCarryLedger.CuratorTenure memory first = ledger.curatorTenureAt(0);
        CuratorCarryLedger.CuratorTenure memory second = ledger.curatorTenureAt(1);
        assertEq(first.curator, CURATOR);
        assertTrue(first.endedAt != 0);
        assertEq(second.curator, SUCCESSOR);
        assertEq(second.endedAt, 0);
    }

    /// @dev Class detector over CREATE2 instances and salts: factory admission
    ///      implies the instance has permanently removed its setup owner.
    function testFuzz_Class_FactoryAdmissionImpliesOwnerless(bytes32 salt) public {
        CuratorVault vault = CuratorVault(factory.createCuratorVault(_params(), salt));
        assertFalse(factory.isFactoryVault(address(vault)));
        _completeOwnerlessSetup(vault);
        assertTrue(factory.isFactoryVault(address(vault)));
        assertEq(vault.owner(), address(0));
    }

    function test_InitCodeStore_IsExactAndBounded() public {
        address store = address(factory.curatorVaultInitCodeStore());
        address tailStore = address(factory.curatorVaultInitCodeStoreTail());
        bytes memory expected = type(CuratorVault).creationCode;
        bytes memory headCode = store.code;
        bytes memory tailCode = tailStore.code;
        assertEq(uint8(headCode[0]), 0, "head shard lacks EIP-3541 sentinel");
        assertEq(uint8(tailCode[0]), 0, "tail shard lacks EIP-3541 sentinel");

        uint256 headLength = headCode.length - 1;
        uint256 tailLength = tailCode.length - 1;
        bytes memory reconstructed = new bytes(headLength + tailLength);
        assembly ("memory-safe") {
            extcodecopy(store, add(reconstructed, 0x20), 1, headLength)
            extcodecopy(tailStore, add(add(reconstructed, 0x20), headLength), 1, tailLength)
        }
        assertEq(reconstructed.length, expected.length, "reconstructed initcode length");
        assertEq(keccak256(reconstructed), keccak256(expected), "reconstructed initcode hash");
        assertLt(store.code.length, 24_576, "initcode store exceeds EIP-170");
        assertLt(tailStore.code.length, 24_576, "tail initcode store exceeds EIP-170");
        assertLt(address(factory).code.length, 24_576, "base factory exceeds EIP-170");
        assertLt(type(CuratorVaultFactory).creationCode.length, 49_152, "factory initcode exceeds EIP-3860");
    }

    function test_Recognition_UnknownAddressNotRecognized() public view {
        assertFalse(factory.isCuratorVault(address(0xBEEF)));
        assertFalse(factory.isFactoryVault(address(0xBEEF)));
    }

    function test_AdmissionRejectsNonCanonicalDrawTrackerAfterOwnerRemoval() public {
        CuratorVault.CoreParams memory p = _params();
        p.drawTracker = address(0xBAD7A);
        CuratorVault vault = CuratorVault(factory.createCuratorVault(p, bytes32("foreign-draw-tracker")));
        _completeOwnerlessSetup(vault);

        assertTrue(factory.isCuratorVault(address(vault)), "factory provenance missing");
        assertFalse(factory.isFactoryVault(address(vault)), "foreign tracker admitted");
    }

    function test_RegistryRejectsFactoryVaultBoundToAttackerRegistryAndTracker() public {
        CuratorVault vault = CuratorVault(factory.createCuratorVault(_params(), bytes32("attacker-registry")));
        _completeOwnerlessSetup(vault);
        assertTrue(factory.isFactoryVault(address(vault)), "fixture must satisfy attacker registry");

        CuratorRegistry canonical = new CuratorRegistry(OWNER, address(0xB0B), IERC20(address(cdt)));
        vm.startPrank(OWNER);
        canonical.initialize(REVDIST, address(factory), address(0xE491E), address(0xA110C));
        canonical.setTransmuter(DRAW);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.InvalidVaultWiring.selector, address(vault)));
        canonical.list(address(vault));
    }

    function test_Create_TwoDistinctSaltsTwoVaults() public {
        address v1 = factory.createCuratorVault(_params(), bytes32(uint256(1)));
        address v2 = factory.createCuratorVault(_params(), bytes32(uint256(2)));
        assertTrue(v1 != v2);
        assertTrue(factory.isCuratorVault(v1));
        assertTrue(factory.isCuratorVault(v2));
        assertEq(factory.allVaultsLength(), 2);
    }

    // ================================================================
    // CREATE2 salt determinism
    // ================================================================

    function test_Predict_MatchesDeployedAddress() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("deterministic");
        address predicted = factory.predictCuratorVault(p, salt);

        address actual = factory.createCuratorVault(p, salt);
        assertEq(actual, predicted);
        bytes32 ledgerSalt = keccak256(abi.encode(keccak256("membrane.curator.carry.ledger.v1"), predicted));
        address independentLedger =
            Clones.predictDeterministicAddress(factory.carryLedgerImplementation(), ledgerSalt, address(factory));
        assertEq(factory.predictCarryLedger(predicted), independentLedger);
        assertEq(factory.carryLedgerOf(actual), independentLedger);
        bytes32 keeperSalt = keccak256(abi.encode(keccak256("membrane.curator.keeper.reserve.v1"), predicted));
        address independentKeeper = Clones.predictDeterministicAddress(
            factory.keeperExecutionReserveLedgerImplementation(), keeperSalt, address(factory)
        );
        assertEq(factory.predictKeeperExecutionReserveLedger(predicted), independentKeeper);
        assertEq(factory.keeperExecutionReserveLedgerOf(actual), independentKeeper);
    }

    function test_Predict_MatchesIndependentFactoryAddressFormula() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("independent-factory-address-formula");
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(CuratorVault).creationCode,
                abi.encode(p, factory.deploymentVaultFactory(), address(factory.curatorIncentiveFacet()))
            )
        );
        address independentlyPredicted =
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(factory), salt, initCodeHash)))));
        assertEq(factory.predictCuratorVault(p, salt), independentlyPredicted);
    }

    function test_Predict_SaltChangesAddress() public view {
        CuratorVault.CoreParams memory p = _params();
        address a = factory.predictCuratorVault(p, bytes32(uint256(7)));
        address b = factory.predictCuratorVault(p, bytes32(uint256(8)));
        assertTrue(a != b);
    }

    function test_OversizedConstructorStringsRejectForPredictAndCreate() public {
        CuratorVault.CoreParams memory p = _params();
        p.name = new string(30_000);
        vm.expectPartialRevert(CuratorVaultFactory.InitCodeTooLarge.selector);
        factory.predictCuratorVault(p, bytes32(uint256(77)));
        vm.expectPartialRevert(CuratorVaultFactory.InitCodeTooLarge.selector);
        factory.createCuratorVault(p, bytes32(uint256(77)));
    }

    function test_Create_SameSaltReverts() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(42));
        address vault = factory.createCuratorVault(p, salt);
        address ledger = factory.carryLedgerOf(vault);
        address keeper = factory.keeperExecutionReserveLedgerOf(vault);
        // CREATE2 collision on identical (initcode, salt) ⇒ deploy reverts.
        vm.expectRevert();
        factory.createCuratorVault(p, salt);
        assertEq(factory.carryLedgerOf(vault), ledger);
        assertEq(factory.keeperExecutionReserveLedgerOf(vault), keeper);
        assertEq(keeper.code.length, 45);
        assertEq(factory.allVaultsLength(), 1);
    }

    function test_Create_VaultFailureRollsBackLedgerCloneAndMapping() public {
        CuratorVault.CoreParams memory p = _params();
        p.owner = address(0);
        bytes32 salt = keccak256("atomic-ledger-rollback");
        address predictedVault = factory.predictCuratorVault(p, salt);
        address predictedLedger = factory.predictCarryLedger(predictedVault);
        address predictedKeeper = factory.predictKeeperExecutionReserveLedger(predictedVault);

        vm.expectRevert(CuratorVaultFactory.DeployFailed.selector);
        factory.createCuratorVault(p, salt);

        assertEq(factory.carryLedgerOf(predictedVault), address(0));
        assertEq(factory.keeperExecutionReserveLedgerOf(predictedVault), address(0));
        assertEq(predictedLedger.code.length, 0);
        assertEq(predictedKeeper.code.length, 0);
        assertEq(factory.allVaultsLength(), 0);
    }

    function test_Create_PairedVaultFailureRollsBackSplitDeployerEscrowAndRecovery() public {
        MutableFactoryToken paired = new MutableFactoryToken(18);
        FactoryDecimalIdentity tracker = new FactoryDecimalIdentity(address(paired), 18);
        FactoryDecimalIdentity allocator = new FactoryDecimalIdentity(address(paired), 18);
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocator), address(tracker));
        CuratorVault.CoreParams memory p = _pairedParams(address(paired), address(localRegistry), address(tracker));
        p.owner = address(0);
        bytes32 salt = keccak256("paired-split-escrow-rollback");
        address predictedVault = factory.predictCuratorVault(p, salt);
        address predictedRecovery = factory.predictBridgeRecoveryLedger(predictedVault);

        vm.expectRevert(CuratorVaultFactory.DeployFailed.selector);
        factory.createCuratorVault(p, salt);

        assertEq(predictedVault.code.length, 0);
        assertEq(predictedRecovery.code.length, 0);
        assertEq(factory.bondEscrowOf(predictedVault), address(0));
        assertEq(factory.bridgeRecoveryLedgerOf(predictedVault), address(0));
        assertEq(factory.carryLedgerOf(predictedVault), address(0));
        assertEq(factory.keeperExecutionReserveLedgerOf(predictedVault), address(0));
        assertEq(factory.allVaultsLength(), 0);
    }

    function test_SplitEscrowDeployerRejectsDirectCalls() public {
        CuratorEscrowDeployer deployer = factory.curatorEscrowDeployer();
        assertGt(address(deployer).code.length, 0);
        assertEq(deployer.factory(), address(factory));
        address keeperImplementation = factory.keeperExecutionReserveLedgerImplementation();
        vm.expectRevert(abi.encodeWithSelector(CuratorEscrowDeployer.NotFactory.selector, address(this)));
        deployer.deployBond(address(0xB0D), address(registrySource), address(cdt), address(0xB12));
        vm.expectRevert(abi.encodeWithSelector(CuratorEscrowDeployer.NotFactory.selector, address(this)));
        deployer.deployKeeper(address(0xB0D), address(cdt), keeperImplementation);
    }

    function test_Create_KeeperInitializationFailureRollsBackVaultAndAllSatellites() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = keccak256("keeper-initialize-rollback");
        address predictedVault = factory.predictCuratorVault(p, salt);
        address predictedCarry = factory.predictCarryLedger(predictedVault);
        address predictedKeeper = factory.predictKeeperExecutionReserveLedger(predictedVault);
        address keeperImplementation = factory.keeperExecutionReserveLedgerImplementation();
        KeeperExecutionReserveLedger mismatchedImplementation = new KeeperExecutionReserveLedger();
        // Keep the CREATE2 destination empty. The real initializer must reach its
        // factory-identity check after validating the deployed vault and carry ledger.
        // This runtime embeds a different implementationSelf, forcing that check to fail.
        vm.etch(keeperImplementation, address(mismatchedImplementation).code);
        assertEq(KeeperExecutionReserveLedger(keeperImplementation).implementationSelf(), address(mismatchedImplementation));
        assertEq(predictedVault.code.length, 0);
        assertEq(predictedCarry.code.length, 0);
        assertEq(predictedKeeper.code.length, 0);
        bytes memory failure = abi.encodeWithSelector(KeeperExecutionReserveLedger.UnauthorizedFactory.selector);

        vm.expectRevert(failure);
        factory.createCuratorVault(p, salt);

        assertEq(predictedVault.code.length, 0);
        assertEq(predictedCarry.code.length, 0);
        assertEq(predictedKeeper.code.length, 0);
        assertEq(factory.carryLedgerOf(predictedVault), address(0));
        assertEq(factory.keeperExecutionReserveLedgerOf(predictedVault), address(0));
        assertEq(factory.allVaultsLength(), 0);
    }

    function test_SatellitesOfRetainsTwoAddressAbi() public {
        address vault = factory.createCuratorVault(_params(), keccak256("satellites-abi"));
        (bool ok, bytes memory ret) = address(factory).staticcall(
            abi.encodeWithSelector(CuratorVaultFactory.satellitesOf.selector, vault)
        );
        assertTrue(ok);
        assertEq(ret.length, 64);
        (address bondEscrow, address carryLedger) = abi.decode(ret, (address, address));
        assertEq(bondEscrow, address(0));
        assertEq(carryLedger, factory.carryLedgerOf(vault));
        assertTrue(factory.keeperExecutionReserveLedgerOf(vault) != address(0));
    }

    function test_KeeperEscrowRejectsUnauthenticatedCallerAndUnresolvedCanonicalToken() public {
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.UnauthorizedKeeperExecutionReserveVault.selector, address(this))
        );
        factory.ensureKeeperExecutionReserveEscrow();

        address vault = factory.createCuratorVault(_params(), keccak256("unresolved-keeper-token"));
        vm.prank(vault);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.UnresolvedKeeperExecutionReservePairedAsset.selector, DRAW)
        );
        factory.ensureKeeperExecutionReserveEscrow();
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), address(0));
    }

    function test_KeeperEscrowPinsCanonicalPairedTokenAndRepeatedCallReturnsSameAddress() public {
        MockToken paired = new MockToken("Paired", "PAIR");
        MutableFactoryPairedAsset transmuter = new MutableFactoryPairedAsset(address(paired));
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocatorSource), address(transmuter));
        CuratorVault.CoreParams memory p = _params();
        p.registry = address(localRegistry);
        p.drawTracker = address(0); // CDT vaults may fund after the registry resolves its paired token.
        address vault = factory.createCuratorVault(p, keccak256("keeper-paired-custody"));
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), address(0));

        vm.prank(vault);
        address escrow = factory.ensureKeeperExecutionReserveEscrow();
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), escrow);
        assertGt(escrow.code.length, 0);
        assertEq(factory.curatorEscrowDeployer().factory(), address(factory));
        KeeperExecutionReserveEscrow custody = KeeperExecutionReserveEscrow(escrow);
        assertEq(custody.vault(), vault);
        assertEq(address(custody.pairedAsset()), address(paired));
        assertEq(address(custody.reserveLedger()), factory.keeperExecutionReserveLedgerOf(vault));

        vm.prank(vault);
        assertEq(factory.ensureKeeperExecutionReserveEscrow(), escrow);
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), escrow);

        MockToken replacement = new MockToken("Replacement", "RPL");
        transmuter.setPairedAsset(address(replacement));
        vm.prank(vault);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVaultFactory.KeeperExecutionReservePairedAssetMismatch.selector,
                address(paired),
                address(replacement)
            )
        );
        factory.ensureKeeperExecutionReserveEscrow();
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), escrow, "escrow was rebound");
    }

    function test_KeeperEscrowRejectsCanonicalTokenWithoutCode() public {
        MutableFactoryPairedAsset transmuter = new MutableFactoryPairedAsset(address(0xBEEF));
        FactoryRegistrySource localRegistry = new FactoryRegistrySource(address(allocatorSource), address(transmuter));
        CuratorVault.CoreParams memory p = _params();
        p.registry = address(localRegistry);
        address vault = factory.createCuratorVault(p, keccak256("keeper-token-without-code"));

        vm.prank(vault);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVaultFactory.UnresolvedKeeperExecutionReservePairedAsset.selector, address(0xBEEF)
            )
        );
        factory.ensureKeeperExecutionReserveEscrow();
        assertEq(factory.keeperExecutionReserveEscrowOf(vault), address(0));
    }

    function _assertKeeperReserveBinding(address vault) internal view {
        address keeper = factory.keeperExecutionReserveLedgerOf(vault);
        assertEq(keeper, factory.predictKeeperExecutionReserveLedger(vault));
        assertEq(keeper.code.length, 45, "keeper reserve satellite is not EIP-1167");
        KeeperExecutionReserveLedger ledger = KeeperExecutionReserveLedger(keeper);
        assertTrue(ledger.initialized());
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.vault(), vault);
        assertEq(ledger.carryLedger(), factory.carryLedgerOf(vault));
        assertEq(ledger.implementationSelf(), factory.keeperExecutionReserveLedgerImplementation());
        assertEq(
            factory.keeperExecutionReserveLedgerImplementation().codehash,
            factory.keeperExecutionReserveLedgerImplementationCodeHash()
        );
        assertEq(ledger.availableNative(), 0);
        assertFalse(ledger.automationEnabled());
    }

    function test_ConstructorRejectsInvalidCarryImplementations() public {
        (address head, address tail) = deployCuratorInitCodeStores();
        address provenance = address(new AllowAllDeploymentVaultProvenance());
        address facet = address(new CuratorIncentiveFacet());
        address recovery = address(new BridgeRecoveryLedger());
        address keeper = address(new KeeperExecutionReserveLedger());
        vm.expectRevert(CuratorVaultFactory.ZeroAddress.selector);
        new CuratorVaultFactory(provenance, facet, head, tail, address(0), recovery, keeper);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.InvalidCarryLedgerImplementation.selector, address(0xBEEF))
        );
        new CuratorVaultFactory(provenance, facet, head, tail, address(0xBEEF), recovery, keeper);
        WrongCarryLedgerIdentity wrong = new WrongCarryLedgerIdentity();
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.InvalidCarryLedgerImplementation.selector, address(wrong))
        );
        new CuratorVaultFactory(provenance, facet, head, tail, address(wrong), recovery, keeper);
    }

    function test_ConstructorRejectsInvalidKeeperReserveImplementations() public {
        (address head, address tail) = deployCuratorInitCodeStores();
        address provenance = address(new AllowAllDeploymentVaultProvenance());
        address facet = address(new CuratorIncentiveFacet());
        address carry = address(new CuratorCarryLedger());
        address recovery = address(new BridgeRecoveryLedger());
        vm.expectRevert(CuratorVaultFactory.ZeroAddress.selector);
        new CuratorVaultFactory(provenance, facet, head, tail, carry, recovery, address(0));
        vm.expectRevert(abi.encodeWithSelector(
            CuratorVaultFactory.InvalidKeeperExecutionReserveLedgerImplementation.selector, address(0xBEEF)
        ));
        new CuratorVaultFactory(provenance, facet, head, tail, carry, recovery, address(0xBEEF));
        WrongCarryLedgerIdentity wrong = new WrongCarryLedgerIdentity();
        vm.expectRevert(abi.encodeWithSelector(
            CuratorVaultFactory.InvalidKeeperExecutionReserveLedgerImplementation.selector, address(wrong)
        ));
        new CuratorVaultFactory(provenance, facet, head, tail, carry, recovery, address(wrong));
    }

    function test_ConstructorRejectsInvalidIncentiveFacet() public {
        (address head, address tail) = deployCuratorInitCodeStores();
        address provenance = address(new AllowAllDeploymentVaultProvenance());
        address carry = address(new CuratorCarryLedger());
        address recovery = address(new BridgeRecoveryLedger());
        address keeper = address(new KeeperExecutionReserveLedger());
        vm.expectRevert(CuratorVaultFactory.ZeroAddress.selector);
        new CuratorVaultFactory(provenance, address(0), head, tail, carry, recovery, keeper);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorVaultFactory.InvalidCuratorIncentiveFacet.selector, address(0xBEEF))
        );
        new CuratorVaultFactory(provenance, address(0xBEEF), head, tail, carry, recovery, keeper);
    }

    function test_RealVaultHooksSharesVenueBasisAndExcludesDonatedVenueShares() public {
        CuratorVault.CoreParams memory params = _params();
        params.bufferTargetWad = 0;
        CuratorVault vault = CuratorVault(factory.createCuratorVault(params, keccak256("carry-hooks")));
        _completeOwnerlessSetup(vault);
        FactoryCarryVenue venue = new FactoryCarryVenue(IERC20(address(cdt)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), type(uint192).max);
        vm.warp(block.timestamp + 1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);

        cdt.mint(address(allocatorSource), 120e18);
        allocatorSource.depositFor(vault, IERC20(address(cdt)), CREATOR, 120e18);
        CuratorCarryLedger ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));
        assertEq(ledger.userCheckpointCount(CREATOR), 1);
        uint256 globalCheckpoints = ledger.globalCheckpointCount();
        uint256 zeroStart = block.timestamp;
        for (uint256 i; i < 3; ++i) {
            vm.warp(zeroStart + i + 1);
            allocatorSource.depositFor(vault, IERC20(address(cdt)), ATTACKER, 0);
        }
        assertEq(ledger.userCheckpointCount(ATTACKER), 0, "zero deposit bloated user history");
        assertEq(ledger.globalCheckpointCount(), globalCheckpoints, "zero deposit bloated global history");
        (uint256 units,, uint256 basisNative) = ledger.venueState(address(venue));
        assertEq(units, 3e18);
        assertEq(basisNative, 120e18);

        cdt.mint(ATTACKER, 40e18);
        vm.startPrank(ATTACKER);
        cdt.approve(address(venue), 40e18);
        uint256 donatedShares = venue.deposit(40e18, ATTACKER);
        venue.transfer(address(vault), donatedShares);
        vm.stopPrank();

        vm.warp(2 days);
        uint256 donationFraction;
        allocatorSource.redeemFor(vault, CREATOR, vault.balanceOf(CREATOR));
        (units, donationFraction, basisNative) = ledger.venueState(address(venue));
        assertEq(units, 0);
        assertEq(donationFraction, 0);
        assertEq(basisNative, 0);
        assertEq(
            ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT),
            0,
            "donated venue shares inflated eligible yield"
        );
        assertEq(ledger.userCheckpointCount(CREATOR), 2, "exit history checkpoint missing");
        assertApproxEqAbs(cdt.balanceOf(CREATOR), 160e18, 1, "donated value did not remain shareholder backing");

        uint256 receiptCount = ledger.receiptCount();
        (bool convertedRewardReachable,) = address(vault)
            .call(
                abi.encodeCall(
                    ICuratorCarryLedger.recordConvertedReward,
                    (address(venue), 1, uint64(block.timestamp), uint64(block.timestamp))
                )
            );
        assertFalse(convertedRewardReachable, "dormant conversion hook exposed by vault");
        assertEq(ledger.receiptCount(), receiptCount);
    }

    function test_DonatedVenueValueCannotMaskAuthenticatedPrincipalLoss() public {
        CuratorVault.CoreParams memory params = _params();
        params.bufferTargetWad = 0;
        CuratorVault vault = CuratorVault(factory.createCuratorVault(params, keccak256("donation-loss-mask")));
        _completeOwnerlessSetup(vault);
        FactoryLossVenue venue = new FactoryLossVenue(IERC20(address(cdt)));
        FactoryLossVenue safeVenue = new FactoryLossVenue(IERC20(address(cdt)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), type(uint192).max);
        vm.prank(CURATOR);
        vault.submitCap(address(safeVenue), type(uint192).max);
        vm.warp(block.timestamp + 1 days);
        vault.acceptCap(address(venue));
        vault.acceptCap(address(safeVenue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);

        cdt.mint(address(allocatorSource), 100e18);
        allocatorSource.depositFor(vault, IERC20(address(cdt)), CREATOR, 100e18);
        venue.markLoss(ATTACKER, 50e18);
        cdt.mint(ATTACKER, 50e18);
        vm.startPrank(ATTACKER);
        cdt.approve(address(venue), 50e18);
        uint256 donatedShares = venue.deposit(50e18, ATTACKER);
        venue.transfer(address(vault), donatedShares);
        vm.stopPrank();

        CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
        moves[0] = CuratorVault.Reallocation({venue: address(venue), targetAssets: 0});
        moves[1] = CuratorVault.Reallocation({venue: address(safeVenue), targetAssets: 100e18});
        vm.prank(CURATOR);
        vault.reallocate(moves);
        CuratorCarryLedger ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));
        assertApproxEqAbs(vault.pendingCuratorLoss(), 50e18, 2, "donated value masked authentic venue loss");
        assertEq(
            ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT),
            0,
            "loss masking created eligible yield"
        );
    }

    // ================================================================
    // Full-args event
    // ================================================================

    function test_Create_EmitsFullArgsEvent() public {
        CuratorVault.CoreParams memory p = _params();
        bytes32 salt = bytes32(uint256(99));
        address predicted = factory.predictCuratorVault(p, salt);

        vm.expectEmit(true, true, true, true, address(factory));
        emit CuratorVaultCreated(predicted, CREATOR, salt, p);

        vm.prank(CREATOR);
        factory.createCuratorVault(p, salt);
    }

    function test_RedemptionFacetIsFixedAndRejectsDirectCalls() public {
        CuratorRedemptionFacet redemption = factory.curatorIncentiveFacet().redemptionFacet();
        assertGt(address(redemption).code.length, 0);
        address[] memory venues = new address[](0);
        vm.expectRevert(CuratorRedemptionFacet.OnlyDelegateCall.selector);
        redemption.drainForRedemption(venues, 0, address(cdt), 0);
    }
}
