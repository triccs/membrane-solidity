// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {CuratorVault} from "./vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "./vaults/CuratorIncentiveFacet.sol";
import {KeeperExecutionReserveEscrow} from "./vaults/KeeperExecutionReserveEscrow.sol";
import {CuratorEscrowDeployer} from "./vaults/CuratorEscrowDeployer.sol";
import {ICuratorCarryLedger} from "./interfaces/ICuratorCarryLedger.sol";
import {IBridgeRecoveryLedger} from "./interfaces/IBridgeRecoveryLedger.sol";
import {IKeeperExecutionReserveLedger} from "./interfaces/IKeeperExecutionReserveLedger.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";

interface ICuratorVaultOwnerView {
    function owner() external view returns (address);
    function registry() external view returns (address);
    function drawTracker() external view returns (address);
}

interface ICuratorRegistryTransmuterView {
    function transmuter() external view returns (address);
    function curatorAllocator() external view returns (address);
}

interface IPairedDecimalIdentity {
    function pairedAsset() external view returns (address);
    function pairedAssetDecimals() external view returns (uint8);
    function pairedScale() external view returns (uint256);
}

/// @notice Runtime container for the exact `CuratorVault` creation bytecode.
/// @dev The factory copies this code when constructing CREATE2 initcode, keeping
///      the template out of the factory runtime while preserving its deployer
///      address and deterministic addresses.
contract CuratorVaultInitCodeStore {
    constructor(bytes memory initCode) {
        // EIP-3541 rejects runtime code beginning with 0xEF. Prefix every
        // shard with a STOP sentinel and have the factory copy from offset 1,
        // so arbitrary template bytes are safe at shard boundaries.
        bytes memory stored = bytes.concat(hex"00", initCode);
        assembly ("memory-safe") {
            return(add(stored, 0x20), mload(stored))
        }
    }
}

/// @title  CuratorVaultFactory
/// @notice Curator-layer instantiation (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md
///         HP-52 template model): a trivial CREATE2 factory that deploys
///         `CuratorVault` instances and records recognition, so
///         `CuratorRegistry.list()` can gate listing on factory-minted vaults.
///         PORT-ONLY — no Rust analogue.
///
///         ── WHY CONSTRUCTOR-BASED, NOT THE CLONE/UUPS FACTORY SHAPE ──
///         The existing `DeploymentVaultFactory` mints ERC-1967 *proxies* over
///         an owner-registered implementation and runs a FUNDED CONFORMANCE
///         PROBE (deposit→venue→withdraw round-trip + permanent dead shares) —
///         that probe exists to catch a mis-`initialize`d proxy and to harden
///         the upgradeable instance. `CuratorVault` (committed be35557) is a
///         plain CONSTRUCTOR-deployed contract: all wiring (cdt, registry,
///         drawTracker, revenueDistributor, timelock, bufferTarget) is
///         `immutable`, set once in the constructor, with NO `initialize` step
///         and NO upgrade path (no proxy, no UUPS, no clone). The audited
///         template IS the deployed code. Its exact creation bytecode lives in
///         an immutable runtime store; the factory copies it and appends the
///         constructor arguments before CREATE2, so every instance remains
///         byte-identical while the factory runtime stays below EIP-170.
///         There is therefore no post-deploy state to probe: constructor
///         immutability + the template audit already cover what the
///         `DeploymentVaultFactory` probe covers for its proxies. The
///         MetaMorpho-style factory shape (this file) is the scaffold-consistent
///         resolution (docs/W2-SCAFFOLD.md M2): the registry's `IFactoryView`
///         gate points at THIS factory rather than the clone factory, because
///         curator vaults are constructor-based.
/// @dev    `isCuratorVault` records immutable factory provenance immediately.
///         `isFactoryVault`, consumed by `CuratorRegistry.IFactoryView`, adds
///         the ownerless-admission gate required before a CuratorVault may enter
///         deployed-principal accounting. Deploy wiring: pass this factory's
///         address as `CuratorRegistry.initialize(..., vaultFactory_, ...)`.
contract CuratorVaultFactory {
    bytes32 private constant CARRY_LEDGER_SALT_DOMAIN = keccak256("membrane.curator.carry.ledger.v1");
    bytes32 private constant BRIDGE_RECOVERY_SALT_DOMAIN = keccak256("membrane.curator.bridge.recovery.v1");
    bytes32 private constant KEEPER_RESERVE_SALT_DOMAIN = keccak256("membrane.curator.keeper.reserve.v1");
    /// @notice Immutable commitment to the exact template bytes held by this
    ///         factory's two code stores. These cannot be compile-time
    ///         constants: Foundry's sparse test compilation can produce a
    ///         different metadata suffix than the production script build.
    uint256 public immutable curatorVaultInitCodeLength;
    bytes32 public immutable curatorVaultInitCodeHash;
    /// @notice Exact DeploymentVaultFactory lineage admitted by every
    ///         CuratorVault minted from this factory.
    address public immutable deploymentVaultFactory;
    /// @notice Shared immutable delegatecall implementation used by every vault.
    CuratorIncentiveFacet public immutable curatorIncentiveFacet;
    /// @notice External immutable implementation for deterministic EIP-1167
    ///         carry-ledger clones. Kept out of this factory's initcode budget.
    address public immutable carryLedgerImplementation;
    bytes32 public immutable carryLedgerImplementationCodeHash;
    address public immutable bridgeRecoveryLedgerImplementation;
    bytes32 public immutable bridgeRecoveryLedgerImplementationCodeHash;
    address public immutable keeperExecutionReserveLedgerImplementation;
    bytes32 public immutable keeperExecutionReserveLedgerImplementationCodeHash;
    /// @notice Immutable runtime container for the audited vault initcode.
    CuratorVaultInitCodeStore public immutable curatorVaultInitCodeStore;
    CuratorVaultInitCodeStore public immutable curatorVaultInitCodeStoreTail;
    /// @notice Factory-bound split deployer holding bond and keeper escrow initcode.
    CuratorEscrowDeployer public immutable curatorEscrowDeployer;

    /// @notice Recognition set — true iff `vault` was minted by this factory.
    mapping(address => bool) public isCuratorVault;
    /// @notice Per-paired-asset CuratorVault bond custody. CDT-only vaults are
    ///         outside the redemption-facing phi reserve and map to zero.
    mapping(address => address) public bondEscrowOf;
    /// @notice Deterministic fact-ledger satellite for every factory vault.
    mapping(address => address) public carryLedgerOf;
    mapping(address => address) public bridgeRecoveryLedgerOf;
    mapping(address => address) public keeperExecutionReserveLedgerOf;
    /// @notice Lazy paired-token custody for a recognized CuratorVault.
    mapping(address => address) public keeperExecutionReserveEscrowOf;

    /// @dev CuratorVault instances remain provenance-recorded at creation, but
    ///      cannot enter deployed-principal accounting until their temporary
    ///      setup owner has been removed. Kept separate because subclasses also
    ///      use `isCuratorVault` for non-CuratorVault templates.
    mapping(address => bool) internal _requiresOwnerlessAdmission;

    /// @notice Enumerable listing of every minted vault.
    address[] public allVaults;

    error DeployFailed();
    error InitCodeTooLarge(uint256 length);
    error InvalidInitCodeStore(uint256 length, bytes32 codeHash);
    error InvalidCuratorIncentiveFacet(address implementation);
    error InvalidCarryLedgerImplementation(address implementation);
    error InvalidBridgeRecoveryLedgerImplementation(address implementation);
    error InvalidKeeperExecutionReserveLedgerImplementation(address implementation);
    error UnauthorizedKeeperExecutionReserveVault(address vault);
    error InvalidKeeperExecutionReserveBinding(address vault);
    error UnresolvedKeeperExecutionReservePairedAsset(address source);
    error KeeperExecutionReservePairedAssetMismatch(address expected, address actual);
    error PairedAssetIdentityMismatch(address organ, address expected, address actual);
    error PairedDecimalIdentityMismatch(
        address organ, uint8 expectedDecimals, uint8 actualDecimals, uint256 expectedScale, uint256 actualScale
    );
    error ZeroAddress();

    event CuratorVaultCreated(
        address indexed vault, address indexed creator, bytes32 indexed salt, CuratorVault.CoreParams params
    );
    event CuratorBondEscrowCreated(address indexed vault, address indexed escrow, address indexed pairedAsset);
    event CuratorCarryLedgerCreated(address indexed vault, address indexed ledger, address indexed implementation);
    event BridgeRecoveryLedgerCreated(address indexed vault, address indexed ledger, address indexed implementation);
    event KeeperExecutionReserveLedgerCreated(address indexed vault, address indexed ledger, address indexed implementation);
    event KeeperExecutionReserveEscrowCreated(
        address indexed vault, address indexed escrow, address indexed pairedAsset, address reserveLedger
    );

    constructor(
        address deploymentVaultFactory_,
        address curatorIncentiveFacet_,
        address initCodeStore_,
        address initCodeStoreTail_,
        address carryLedgerImplementation_,
        address bridgeRecoveryLedgerImplementation_,
        address keeperExecutionReserveLedgerImplementation_
    ) {
        if (
            deploymentVaultFactory_ == address(0) || curatorIncentiveFacet_ == address(0)
                || initCodeStore_ == address(0) || initCodeStoreTail_ == address(0)
                || carryLedgerImplementation_ == address(0) || bridgeRecoveryLedgerImplementation_ == address(0)
                || keeperExecutionReserveLedgerImplementation_ == address(0)
        ) revert ZeroAddress();
        if (curatorIncentiveFacet_.code.length == 0) {
            revert InvalidCuratorIncentiveFacet(curatorIncentiveFacet_);
        }
        if (carryLedgerImplementation_.code.length == 0) {
            revert InvalidCarryLedgerImplementation(carryLedgerImplementation_);
        }
        try ICuratorCarryLedger(carryLedgerImplementation_).implementationSelf() returns (address self) {
            if (self != carryLedgerImplementation_) {
                revert InvalidCarryLedgerImplementation(carryLedgerImplementation_);
            }
        } catch {
            revert InvalidCarryLedgerImplementation(carryLedgerImplementation_);
        }
        if (bridgeRecoveryLedgerImplementation_.code.length == 0) {
            revert InvalidBridgeRecoveryLedgerImplementation(bridgeRecoveryLedgerImplementation_);
        }
        try IBridgeRecoveryLedger(bridgeRecoveryLedgerImplementation_).implementationSelf() returns (address self) {
            if (self != bridgeRecoveryLedgerImplementation_) {
                revert InvalidBridgeRecoveryLedgerImplementation(bridgeRecoveryLedgerImplementation_);
            }
        } catch {
            revert InvalidBridgeRecoveryLedgerImplementation(bridgeRecoveryLedgerImplementation_);
        }
        if (keeperExecutionReserveLedgerImplementation_.code.length == 0) {
            revert InvalidKeeperExecutionReserveLedgerImplementation(keeperExecutionReserveLedgerImplementation_);
        }
        try IKeeperExecutionReserveLedger(keeperExecutionReserveLedgerImplementation_).implementationSelf() returns (address self) {
            if (self != keeperExecutionReserveLedgerImplementation_) {
                revert InvalidKeeperExecutionReserveLedgerImplementation(keeperExecutionReserveLedgerImplementation_);
            }
        } catch {
            revert InvalidKeeperExecutionReserveLedgerImplementation(keeperExecutionReserveLedgerImplementation_);
        }
        deploymentVaultFactory = deploymentVaultFactory_;
        curatorIncentiveFacet = CuratorIncentiveFacet(curatorIncentiveFacet_);
        carryLedgerImplementation = carryLedgerImplementation_;
        carryLedgerImplementationCodeHash = carryLedgerImplementation_.codehash;
        bridgeRecoveryLedgerImplementation = bridgeRecoveryLedgerImplementation_;
        bridgeRecoveryLedgerImplementationCodeHash = bridgeRecoveryLedgerImplementation_.codehash;
        keeperExecutionReserveLedgerImplementation = keeperExecutionReserveLedgerImplementation_;
        keeperExecutionReserveLedgerImplementationCodeHash = keeperExecutionReserveLedgerImplementation_.codehash;
        curatorVaultInitCodeStore = CuratorVaultInitCodeStore(initCodeStore_);
        curatorVaultInitCodeStoreTail = CuratorVaultInitCodeStore(initCodeStoreTail_);
        curatorEscrowDeployer = new CuratorEscrowDeployer();

        uint256 headLength = initCodeStore_.code.length;
        uint256 tailLength = initCodeStoreTail_.code.length;
        if (headLength == 0 || tailLength == 0) revert InvalidInitCodeStore(0, bytes32(0));
        uint256 reconstructedLength = headLength + tailLength - 2;
        if (reconstructedLength > 49_152) revert InitCodeTooLarge(reconstructedLength);
        bytes memory reconstructed = new bytes(reconstructedLength);
        assembly ("memory-safe") {
            extcodecopy(initCodeStore_, add(reconstructed, 0x20), 1, sub(headLength, 1))
            extcodecopy(initCodeStoreTail_, add(add(reconstructed, 0x20), sub(headLength, 1)), 1, sub(tailLength, 1))
        }
        bytes32 reconstructedHash = keccak256(reconstructed);
        curatorVaultInitCodeLength = reconstructedLength;
        curatorVaultInitCodeHash = reconstructedHash;
    }

    /// @notice Deterministically deploy a `CuratorVault` from `params` at `salt`
    ///         (CREATE2), record recognition, and emit the full constructor
    ///         args. Permissionless — the template code is audited and immutable,
    ///         so instantiation carries no protocol authority (mirrors the
    ///         DeploymentVaultFactory trust model).
    function createCuratorVault(CuratorVault.CoreParams calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        _assertCanonicalPairedIdentity(params);
        bytes memory initCode = _curatorVaultInitCode(params);
        address expected = Create2.computeAddress(salt, keccak256(initCode), address(this));
        address ledger = Clones.cloneDeterministic(carryLedgerImplementation, _carryLedgerSalt(expected));
        ICuratorCarryLedger(ledger).initialize(expected, params.asset, params.registry);
        carryLedgerOf[expected] = ledger;
        address keeperReserveLedger =
            Clones.cloneDeterministic(keeperExecutionReserveLedgerImplementation, _keeperReserveSalt(expected));
        keeperExecutionReserveLedgerOf[expected] = keeperReserveLedger;
        address escrow;
        address recoveryLedger;
        if (params.asset != params.cdt) {
            recoveryLedger = Clones.cloneDeterministic(
                bridgeRecoveryLedgerImplementation, _bridgeRecoverySalt(expected)
            );
            escrow = curatorEscrowDeployer.deployBond(expected, params.registry, params.asset, recoveryLedger);
            bondEscrowOf[expected] = escrow;
        }
        assembly ("memory-safe") {
            vault := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        if (vault == address(0) || vault != expected) revert DeployFailed();
        IKeeperExecutionReserveLedger(keeperReserveLedger).initialize(vault, ledger);
        if (recoveryLedger != address(0)) {
            IBridgeRecoveryLedger(recoveryLedger).initialize(vault, escrow);
            bridgeRecoveryLedgerOf[vault] = recoveryLedger;
        }

        isCuratorVault[vault] = true;
        _requiresOwnerlessAdmission[vault] = true;
        if (escrow != address(0)) {
            emit CuratorBondEscrowCreated(vault, escrow, params.asset);
            emit BridgeRecoveryLedgerCreated(vault, recoveryLedger, bridgeRecoveryLedgerImplementation);
        }
        emit CuratorCarryLedgerCreated(vault, ledger, carryLedgerImplementation);
        emit KeeperExecutionReserveLedgerCreated(vault, keeperReserveLedger, keeperExecutionReserveLedgerImplementation);
        allVaults.push(vault);

        emit CuratorVaultCreated(vault, msg.sender, salt, params);
    }

    /// @notice Admission view consumed by `CuratorRegistry.IFactoryView`.
    ///         CuratorVault provenance alone is insufficient while its temporary
    ///         setup owner remains active.
    function isFactoryVault(address vault) external view returns (bool) {
        if (!isCuratorVault[vault]) return false;
        if (!_requiresOwnerlessAdmission[vault]) return true;
        try ICuratorVaultOwnerView(vault).owner() returns (address currentOwner) {
            if (currentOwner != address(0)) return false;
        } catch {
            return false;
        }
        address vaultRegistry;
        try ICuratorVaultOwnerView(vault).registry() returns (address configuredRegistry) {
            vaultRegistry = configuredRegistry;
        } catch {
            return false;
        }
        address canonicalTracker;
        try ICuratorRegistryTransmuterView(vaultRegistry).transmuter() returns (address configuredTracker) {
            canonicalTracker = configuredTracker;
        } catch {
            return false;
        }
        if (canonicalTracker == address(0)) return false;
        try ICuratorVaultOwnerView(vault).drawTracker() returns (address configuredTracker) {
            return configuredTracker == canonicalTracker;
        } catch {
            return false;
        }
    }

    /// @notice True only for constructor-deployed CuratorVault instances whose
    ///         admission is subject to the permanent ownerless gate.
    function isOwnerlessCuratorVault(address vault) external view returns (bool) {
        return isCuratorVault[vault] && _requiresOwnerlessAdmission[vault];
    }

    /// @notice Deploy paired-token reserve custody on the first authenticated
    ///         request from a CuratorVault. The token comes only from the
    ///         vault's immutable registry and that registry's canonical
    ///         Transmuter. This does not admit the vault to protocol liquidity.
    function ensureKeeperExecutionReserveEscrow() external returns (address escrow) {
        address vault = msg.sender;
        // RuleVaultFactory also recognizes LqBidderVaults. The species flag
        // excludes that family without requiring ownerless/listed admission.
        if (!isCuratorVault[vault] || !_requiresOwnerlessAdmission[vault]) {
            revert UnauthorizedKeeperExecutionReserveVault(vault);
        }

        address reserveLedger = keeperExecutionReserveLedgerOf[vault];
        address carryLedger = carryLedgerOf[vault];
        if (reserveLedger.code.length == 0 || carryLedger.code.length == 0) {
            revert InvalidKeeperExecutionReserveBinding(vault);
        }
        IKeeperExecutionReserveLedger ledger = IKeeperExecutionReserveLedger(reserveLedger);
        if (
            !ledger.initialized() || ledger.factory() != address(this) || ledger.vault() != vault
                || ledger.carryLedger() != carryLedger
        ) revert InvalidKeeperExecutionReserveBinding(vault);

        address registry = ICuratorVaultOwnerView(vault).registry();
        if (registry.code.length == 0) revert UnresolvedKeeperExecutionReservePairedAsset(registry);
        address transmuter = ICuratorRegistryTransmuterView(registry).transmuter();
        if (transmuter.code.length == 0) revert UnresolvedKeeperExecutionReservePairedAsset(transmuter);
        address pairedAsset = IPairedDecimalIdentity(transmuter).pairedAsset();
        if (pairedAsset.code.length == 0) revert UnresolvedKeeperExecutionReservePairedAsset(pairedAsset);

        escrow = keeperExecutionReserveEscrowOf[vault];
        if (escrow != address(0)) {
            if (escrow.code.length == 0) revert InvalidKeeperExecutionReserveBinding(vault);
            KeeperExecutionReserveEscrow existing = KeeperExecutionReserveEscrow(escrow);
            address pinnedAsset = address(existing.pairedAsset());
            if (pinnedAsset != pairedAsset) revert KeeperExecutionReservePairedAssetMismatch(pinnedAsset, pairedAsset);
            if (existing.vault() != vault || address(existing.reserveLedger()) != reserveLedger) {
                revert InvalidKeeperExecutionReserveBinding(vault);
            }
            return escrow;
        }

        escrow = curatorEscrowDeployer.deployKeeper(vault, pairedAsset, reserveLedger);
        keeperExecutionReserveEscrowOf[vault] = escrow;
        emit KeeperExecutionReserveEscrowCreated(vault, escrow, pairedAsset, reserveLedger);
    }

    /// @notice Counterfactual address for `(params, salt)` — the CREATE2 address
    ///         this factory WOULD deploy, without deploying. Init-code hash binds
    ///         the audited template bytecode + the exact constructor args.
    function predictCuratorVault(CuratorVault.CoreParams calldata params, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash = keccak256(_curatorVaultInitCode(params));
        return Create2.computeAddress(salt, initCodeHash, address(this));
    }

    /// @notice Counterfactual carry-ledger clone for a predicted vault address.
    function predictCarryLedger(address predictedVault) public view returns (address) {
        return
            Clones.predictDeterministicAddress(
                carryLedgerImplementation, _carryLedgerSalt(predictedVault), address(this)
            );
    }

    function predictBridgeRecoveryLedger(address predictedVault) public view returns (address) {
        return Clones.predictDeterministicAddress(
            bridgeRecoveryLedgerImplementation, _bridgeRecoverySalt(predictedVault), address(this)
        );
    }

    function predictKeeperExecutionReserveLedger(address predictedVault) public view returns (address) {
        return Clones.predictDeterministicAddress(
            keeperExecutionReserveLedgerImplementation, _keeperReserveSalt(predictedVault), address(this)
        );
    }

    /// @notice Single constructor lookup minimizes CuratorVault runtime while
    ///         retaining the public per-satellite mappings above.
    function satellitesOf(address vault) external view returns (address bondEscrow, address carryLedger) {
        return (bondEscrowOf[vault], carryLedgerOf[vault]);
    }

    function _carryLedgerSalt(address predictedVault) private pure returns (bytes32) {
        return keccak256(abi.encode(CARRY_LEDGER_SALT_DOMAIN, predictedVault));
    }

    function _bridgeRecoverySalt(address predictedVault) private pure returns (bytes32) {
        return keccak256(abi.encode(BRIDGE_RECOVERY_SALT_DOMAIN, predictedVault));
    }

    function _keeperReserveSalt(address predictedVault) private pure returns (bytes32) {
        return keccak256(abi.encode(KEEPER_RESERVE_SALT_DOMAIN, predictedVault));
    }

    /// @dev Once the registry points at a deployed canonical Transmuter, every
    ///      later paired vault must share the same deployment-latched decimal
    ///      identity. Foreign-tracker vaults may still be constructed for
    ///      isolation, but the registry's ownerless admission gate excludes
    ///      them from protocol accounting.
    function _assertCanonicalPairedIdentity(CuratorVault.CoreParams calldata params) private view {
        if (params.asset == params.cdt) return;

        address canonicalTracker = ICuratorRegistryTransmuterView(params.registry).transmuter();
        if (params.drawTracker != canonicalTracker || canonicalTracker.code.length == 0) return;

        uint8 currentDecimals = IERC20Metadata(params.asset).decimals();
        uint256 currentScale = DecimalNormalizer.scale(currentDecimals);
        _assertOrganIdentity(canonicalTracker, params.asset, currentDecimals, currentScale);

        address allocator = ICuratorRegistryTransmuterView(params.registry).curatorAllocator();
        if (allocator.code.length != 0) {
            _assertOrganIdentity(allocator, params.asset, currentDecimals, currentScale);
        }
    }

    function _assertOrganIdentity(address organ, address asset, uint8 decimals_, uint256 scale_) private view {
        address organAsset = IPairedDecimalIdentity(organ).pairedAsset();
        if (organAsset != asset) revert PairedAssetIdentityMismatch(organ, asset, organAsset);
        uint8 organDecimals = IPairedDecimalIdentity(organ).pairedAssetDecimals();
        uint256 organScale = IPairedDecimalIdentity(organ).pairedScale();
        if (organDecimals != decimals_ || organScale != scale_) {
            revert PairedDecimalIdentityMismatch(organ, decimals_, organDecimals, scale_, organScale);
        }
    }

    function _curatorVaultInitCode(CuratorVault.CoreParams calldata params)
        internal
        view
        returns (bytes memory initCode)
    {
        address store = address(curatorVaultInitCodeStore);
        address tailStore = address(curatorVaultInitCodeStoreTail);
        uint256 headLength = store.code.length - 1;
        uint256 tailLength = tailStore.code.length - 1;
        uint256 templateLength = headLength + tailLength;
        bytes memory encodedParams = abi.encode(params, deploymentVaultFactory, address(curatorIncentiveFacet));
        uint256 initCodeLength = templateLength + encodedParams.length;
        if (initCodeLength > 49_152) revert InitCodeTooLarge(initCodeLength);
        initCode = new bytes(initCodeLength);
        assembly ("memory-safe") {
            extcodecopy(store, add(initCode, 0x20), 1, headLength)
            extcodecopy(tailStore, add(add(initCode, 0x20), headLength), 1, tailLength)
        }
        uint256 destination;
        assembly ("memory-safe") {
            destination := add(add(initCode, 0x20), templateLength)
        }
        for (uint256 i = 0; i < encodedParams.length; i += 0x20) {
            assembly ("memory-safe") {
                mstore(add(destination, i), mload(add(add(encodedParams, 0x20), i)))
            }
        }
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }
}
