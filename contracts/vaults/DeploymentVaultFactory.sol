// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MembraneAccessControl} from "../lib/AccessControl.sol";
import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {ICanonicalVenueSource} from "../interfaces/ICarryCoverage.sol";

/// @dev CS-3 containment seam (docs/CS3-CONTAINMENT-DESIGN.md §4). Only the two
///      public-mapping getters this factory needs off `CuratorRegistry`; a local
///      seam rather than the full `ICuratorRegistry` so the factory takes no
///      dependency on a surface three other lanes are concurrently reworking.
interface ICuratorContainment {
    function isListed(address vault) external view returns (bool);
    function redemptionExposed(address vault) external view returns (bool);
}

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
///         creator becomes the vault owner (delayed-UUPS upgrades,
///         renounceable to immutable).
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
contract DeploymentVaultFactory is
    MembraneAccessControl,
    ReentrancyGuard,
    ICanonicalVenueSource
{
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
    // Carry-spine canonical-target allowlist (CS-1, docs/CARRY-SPINE-DESIGN.md)
    // =================================================================

    /// @notice Owner's canonical-target allowlist, keyed by
    ///         `keccak256(abi.encode(implId, venueData))`. TRUE means the
    ///         owner audited that (implementation, external venue) pair and
    ///         trusts its marks for rate-eligibility. Curation is launch-
    ///         window-only: it freezes at renounce like every other config
    ///         sink (the repo's settled philosophy — intended).
    mapping(bytes32 => bool) public canonicalTarget;

    /// @notice The target key stamped at creation for each factory vault, so
    ///         `canonicalVenue` is computed LIVE — registering a target
    ///         canonicalizes pre-existing instances of it retroactively.
    mapping(address => bytes32) public vaultTargetKey;

    // =================================================================
    // CS-3 containment (docs/CS3-CONTAINMENT-DESIGN.md, board ruling T15)
    // =================================================================

    /// @notice The CuratorRegistry this factory consults for containment.
    ///         SET-ONCE (HP-A19-class wiring discipline). While unset,
    ///         `canonicalVenue` returns false for EVERYTHING, so coverage is
    ///         globally zero and every borrower pays the full rate — the
    ///         fail-safe direction. Also deploy-fatal, so it cannot ship unset.
    address public curatorRegistry;

    /// @notice Owner's coverage-vault allowlist (ruling C2). TRUE means the
    ///         owner audited this CuratorVault and is willing to let its
    ///         depositors' principal zero-rate debt. Necessary but NOT
    ///         sufficient: `canonicalVenue` also requires the registry to say
    ///         the vault is listed AND redemption-exposed.
    ///
    ///         Why an owner allowlist at all, when listing already gates on the
    ///         factory: `CuratorRegistry.list()` is PERMISSIONLESS
    ///         (`CuratorRegistry.sol:391-393` — the only gate is
    ///         `isFactoryVault`), so listing proves code identity, not good
    ///         behaviour. The economic machinery that gives listing teeth (φ,
    ///         exclusion-on-failure, the tracked AUM denominator) is not built
    ///         yet; until it is, listing alone would make coverage
    ///         permissionlessly claimable. Pre-renounce curation window;
    ///         freezes at renounce like every other config sink.
    mapping(address => bool) public canonicalCoverageVault;

    // =================================================================
    // Errors / events
    // =================================================================

    error UnknownImplementation(bytes32 id);
    error UnknownConfigField(bytes32 fieldId);
    error CuratorRegistryAlreadyWired();
    error InvalidDepositToken(address token);
    error VaultAlreadyExists(address existing);
    error SeedTooSmall(uint256 seed);
    error ProbeFailed(string leg);

    event ImplementationRegistered(bytes32 indexed id, address implementation);
    event CanonicalTargetRegistered(bytes32 indexed targetKey, bytes32 indexed implId, bytes venueData);
    event CanonicalTargetUnregistered(bytes32 indexed targetKey, bytes32 indexed implId, bytes venueData);
    event CuratorRegistryWired(address indexed registry);
    event CanonicalCoverageVaultRegistered(address indexed vault);
    event CanonicalCoverageVaultUnregistered(address indexed vault);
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
    // Carry-spine: canonical-target curation (CS-1)
    // =================================================================

    /// @notice Owner-only: allowlist an (implementation, external venue) pair
    ///         as a CANONICAL rate-eligibility target. `implId` + `venueData`
    ///         must match the values a vault was (or will be) created with —
    ///         the key is `keccak256(abi.encode(implId, venueData))`, computed
    ///         identically at creation. Registration is RETROACTIVE: existing
    ///         instances of the pair become canonical the moment this lands.
    ///         Pre-renounce curation window; freezes at renounce.
    function registerCanonicalVenueTarget(bytes32 implId, bytes calldata venueData)
        external
        onlyOwner
    {
        bytes32 targetKey = keccak256(abi.encode(implId, venueData));
        canonicalTarget[targetKey] = true;
        emit CanonicalTargetRegistered(targetKey, implId, venueData);
    }

    /// @notice Owner-only: remove a target from the canonical allowlist
    ///         (symmetric with `registerCanonicalVenueTarget`; retroactive —
    ///         flips every instance of the pair to non-canonical).
    function unregisterCanonicalVenueTarget(bytes32 implId, bytes calldata venueData)
        external
        onlyOwner
    {
        bytes32 targetKey = keccak256(abi.encode(implId, venueData));
        canonicalTarget[targetKey] = false;
        emit CanonicalTargetUnregistered(targetKey, implId, venueData);
    }

    // =================================================================
    // CS-3 containment: coverage-vault curation + the eligibility predicate
    // =================================================================

    /// @notice Owner-only, SET-ONCE: wire the CuratorRegistry that
    ///         `canonicalVenue` consults for listing + redemption exposure.
    function setCuratorRegistry(address registry_) external onlyOwner {
        if (curatorRegistry != address(0)) revert CuratorRegistryAlreadyWired();
        if (registry_ == address(0)) revert ZeroAddress();
        curatorRegistry = registry_;
        emit CuratorRegistryWired(registry_);
    }

    /// @notice Owner-only: allowlist a CuratorVault as a coverage venue.
    ///         RETROACTIVE in both directions, exactly like
    ///         `registerCanonicalVenueTarget` — the predicate is computed live
    ///         at every accrual, so unregistering drops coverage to zero on the
    ///         next accrual with no per-position bookkeeping to unwind.
    ///         Pre-renounce curation window; freezes at renounce.
    function registerCanonicalCoverageVault(address vault) external onlyOwner {
        if (vault == address(0)) revert ZeroAddress();
        canonicalCoverageVault[vault] = true;
        emit CanonicalCoverageVaultRegistered(vault);
    }

    /// @notice Owner-only: symmetric removal.
    function unregisterCanonicalCoverageVault(address vault) external onlyOwner {
        canonicalCoverageVault[vault] = false;
        emit CanonicalCoverageVaultUnregistered(vault);
    }

    /// @inheritdoc ICanonicalVenueSource
    /// @dev CS-3 CONTAINMENT (docs/CS3-CONTAINMENT-DESIGN.md §4-§5, board T15).
    ///      This selector keeps its meaning — "this address is an owner-blessed
    ///      coverage venue" — but under containment only a CuratorVault can be
    ///      one:
    ///
    ///          canonicalCoverageVault[v] ∧ isListed(v) ∧ redemptionExposed(v)
    ///
    ///      The DEPLOYMENT-VAULT LEG IS RETIRED (ruling C3). A DeploymentVault
    ///      sits in no listed vault, so `RedemptionEngine._walk` — which
    ///      iterates `bucketMembers` and skips anything not
    ///      `redemptionExposed` (`RedemptionEngine.sol:243,254`) — can never
    ///      reach it. Zero-rating capital the protocol cannot test is the
    ///      fake-venue class CS-3 exists to close, so direct-to-DV depositors
    ///      are simply never coverage-eligible (ruling C1: allowed, not
    ///      refused). `canonicalTarget`/`vaultTargetKey` are RETAINED as the
    ///      owner's audit record of reviewed DV targets and still gate nothing
    ///      else; they no longer gate coverage.
    ///
    ///      Note the mark-inflation defence (HP-38b) never lived here — it
    ///      lives in the `min(claim, depositPrincipal)` cap inside
    ///      `coverageOf`, which is ported to the CuratorVault unchanged. An
    ///      inflated mark cannot mint coverage above what was deposited, at
    ///      either layer.
    ///
    ///      Every failure mode returns FALSE (registry unwired, no code at the
    ///      registry, a reverting or gas-bombing view): coverage 0, charge
    ///      side, never the free side. Cdp already gas-caps this call at
    ///      `VENUE_VIEW_GAS_LIMIT` and treats a revert as zero coverage, so the
    ///      internal try/catch here is belt-and-braces for the callers that do
    ///      not.
    function canonicalVenue(address vault) external view returns (bool) {
        if (!canonicalCoverageVault[vault]) return false;
        address reg = curatorRegistry;
        if (reg == address(0) || reg.code.length == 0) return false;
        try ICuratorContainment(reg).isListed(vault) returns (bool listed) {
            if (!listed) return false;
        } catch {
            return false;
        }
        try ICuratorContainment(reg).redemptionExposed(vault) returns (bool exposed) {
            return exposed;
        } catch {
            return false;
        }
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

        // [STEP 1: deploy the proxy + initialize. Owner = the creator;
        //          transmuter wired only for USDC vaults.]
        DeploymentVaultBase.CoreParams memory p = DeploymentVaultBase.CoreParams({
            owner: msg.sender,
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

        // [STEP 3: registry.]
        vaultFor[impl][venueKey] = vault;
        isFactoryVault[vault] = true;
        // CS-1: stamp the (implId, venueData) target key so `canonicalVenue`
        // resolves LIVE against `canonicalTarget` — a target registered later
        // canonicalizes this instance retroactively.
        vaultTargetKey[vault] = keccak256(abi.encode(implId, venueData));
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
