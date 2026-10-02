// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MembraneAccessControl} from "../lib/AccessControl.sol";
import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";

/// @dev Initializer surface shared by every vault variant.
interface IVaultInit {
    function initialize(DeploymentVaultBase.CoreParams calldata p, bytes calldata venueData)
        external;
}

/// @title  DeploymentVaultFactory
/// @notice PERMISSIONLESS instantiation of DeploymentVaults (§11.8.1):
///         anyone deploys an ERC-1967 proxy over a protocol-registered
///         implementation, picking only (implementation, external venue,
///         deposit token ∈ {USDC, CDT}) — zero other risk params. The
///         factory temporarily owns the proxy only while it runs the funded
///         probe, then permanently disables upgrades and renounces ownership
///         before recording protocol provenance.
///
///         Creation runs a FUNDED CONFORMANCE PROBE: the creator seeds
///         `seedAmount`, the factory deposits it, withdraws half (proving
///         the full deposit→venue→withdraw round-trip), returns that half,
///         and keeps the rest as PERMANENT dead shares (inflation-attack
///         hardening on top of the vault's virtual-share offset).
/// @dev    Protocol trust model: implementations are owner-registered
///         (protocol-audited code); vault instances are untrusted by the
///         core (the CDP/LE venue machinery already assumes that) and
///         trusted only by their own depositors.
contract DeploymentVaultFactory is MembraneAccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // =================================================================
    // System refs (set once at construction)
    // =================================================================

    address public immutable cdt;
    address public immutable usdc;
    address public immutable transmuter;
    address public immutable liquidationEngine;
    address public immutable cdpContract;
    address public immutable sellWallRouter;

    /// @notice Minimum probe seed (absolute token units).
    uint256 public constant MIN_PROBE_SEED = 1_000;

    // =================================================================
    // Registry
    // =================================================================

    /// @notice Protocol-registered implementation contracts, by id
    ///         (e.g. bytes32("erc4626"), bytes32("aave-v3"), bytes32("susde")).
    mapping(bytes32 => address) public implementations;

    /// @notice One vault per (implementation, venue-data hash).
    mapping(address => mapping(bytes32 => address)) public vaultFor;

    /// @notice Registry consumed by UniswapV3SellWallRouter.onlyCdp.
    mapping(address => bool) public isFactoryVault;

    address[] public allVaults;

    // =================================================================
    // Errors / events
    // =================================================================

    error UnknownImplementation(bytes32 id);
    error UnknownConfigField(bytes32 fieldId);
    error InvalidDepositToken(address token);
    error VaultAlreadyExists(address existing);
    error SeedTooSmall(uint256 seed);
    error ProbeFailed(string leg);

    event ImplementationRegistered(bytes32 indexed id, address implementation);
    event VaultCreated(
        address indexed vault,
        bytes32 indexed implId,
        address indexed creator,
        address depositToken,
        bytes venueData,
        uint256 deadShareSeed
    );

    constructor(
        address owner_,
        address governance_,
        address cdt_,
        address usdc_,
        address transmuter_,
        address liquidationEngine_,
        address cdpContract_,
        address sellWallRouter_
    ) {
        _initAccessControl(owner_, governance_);
        if (
            cdt_ == address(0) || usdc_ == address(0) || transmuter_ == address(0)
                || liquidationEngine_ == address(0) || cdpContract_ == address(0)
                || sellWallRouter_ == address(0)
        ) revert ZeroAddress();
        cdt = cdt_;
        usdc = usdc_;
        transmuter = transmuter_;
        liquidationEngine = liquidationEngine_;
        cdpContract = cdpContract_;
        sellWallRouter = sellWallRouter_;
    }

    // =================================================================
    // Protocol: implementation registry
    // =================================================================

    /// @notice Owner-only: publish an audited vault implementation.
    ///         Instantiation from it is then permissionless.
    function registerImplementation(bytes32 id, address implementation) external onlyOwner {
        if (implementation == address(0)) revert ZeroAddress();
        implementations[id] = implementation;
        emit ImplementationRegistered(id, implementation);
    }

    // =================================================================
    // Permissionless: create a vault
    // =================================================================

    /// @param implId       Registered implementation id.
    /// @param depositToken USDC or CDT (nothing else).
    /// @param venueData    ABI-encoded venue wiring for the variant
    ///                     (4626/sUSDe: `abi.encode(venue)`;
    ///                     Aave: `abi.encode(pool, aToken)`).
    /// @param seedAmount   Probe funding pulled from the caller; half is
    ///                     returned after the probe, half stays as
    ///                     permanent dead shares.
    function createVault(
        bytes32 implId,
        address depositToken,
        string calldata name,
        string calldata symbol,
        bytes calldata venueData,
        uint256 seedAmount
    ) external nonReentrant returns (address vault) {
        address impl = implementations[implId];
        if (impl == address(0)) revert UnknownImplementation(implId);
        if (depositToken != usdc && depositToken != cdt) {
            revert InvalidDepositToken(depositToken);
        }
        if (seedAmount < MIN_PROBE_SEED) revert SeedTooSmall(seedAmount);
        bytes32 venueKey = keccak256(venueData);
        if (vaultFor[impl][venueKey] != address(0)) {
            revert VaultAlreadyExists(vaultFor[impl][venueKey]);
        }

        // [STEP 1: deploy the proxy + initialize. The factory is the temporary
        //          owner so no creator-controlled instance can enter protocol
        //          provenance; transmuter is wired only for USDC vaults.]
        DeploymentVaultBase.CoreParams memory p = DeploymentVaultBase.CoreParams({
            owner: address(this),
            asset: depositToken,
            name: name,
            symbol: symbol,
            cdt: cdt,
            transmuter: depositToken == cdt ? address(0) : transmuter,
            liquidationEngine: liquidationEngine,
            cdpContract: cdpContract,
            sellWallRouter: sellWallRouter
        });
        vault = address(
            new ERC1967Proxy(impl, abi.encodeCall(IVaultInit.initialize, (p, venueData)))
        );

        // [STEP 2: funded conformance probe — deposit the full seed,
        //          withdraw half (proves deposit→venue→withdraw both
        //          ways), return that half to the creator. Balance-delta
        //          asserted on each leg.]
        IERC20 token = IERC20(depositToken);
        token.safeTransferFrom(msg.sender, address(this), seedAmount);
        token.forceApprove(vault, seedAmount);
        uint256 shares = DeploymentVaultBase(vault).deposit(seedAmount, address(this));
        if (shares == 0 || DeploymentVaultBase(vault).totalAssets() < seedAmount) {
            revert ProbeFailed("deposit");
        }
        uint256 half = seedAmount / 2;
        uint256 preBal = token.balanceOf(address(this));
        DeploymentVaultBase(vault).withdraw(half, address(this), address(this));
        if (token.balanceOf(address(this)) - preBal < half) revert ProbeFailed("withdraw");
        token.safeTransfer(msg.sender, half);
        // The remaining shares stay with the factory FOREVER (dead shares).

        // [STEP 3: make the probed instance immutable and ownerless BEFORE
        //          protocol-counted admission. Order is load-bearing: once
        //          ownership is renounced there is no caller left that can
        //          disable UUPS upgrades.]
        DeploymentVaultBase(vault).renounceUpgrade();
        DeploymentVaultBase(vault).renounceOwnership();
        if (
            DeploymentVaultBase(vault).owner() != address(0)
                || !DeploymentVaultBase(vault).upgradesRenounced()
        ) {
            revert ProbeFailed("admission-freeze");
        }

        // [STEP 4: registry. Only ownerless, upgrade-frozen instances reach
        //          the provenance mapping consumed by deployed-principal
        //          accounting.]
        vaultFor[impl][venueKey] = vault;
        isFactoryVault[vault] = true;
        allVaults.push(vault);
        emit VaultCreated(vault, implId, msg.sender, depositToken, venueData, seedAmount - half);
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    /// @inheritdoc MembraneAccessControl
    /// @dev No timelocked config fields — system refs are immutable and
    ///      the implementation registry is deliberately owner-instant
    ///      (publishing a NEW implementation grants no authority over any
    ///      existing vault; instantiation remains opt-in per creator).
    function _applyConfigChange(bytes32 fieldId, bytes memory) internal pure override {
        revert UnknownConfigField(fieldId);
    }
}
