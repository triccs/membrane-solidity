// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleTemplateFactory} from "../interfaces/IOracleTemplateFactory.sol";
import {Erc4626UnwrapAdapter} from "./Erc4626UnwrapAdapter.sol";

/// @title  OracleTemplateFactory
/// @notice Deploys oracle price-source adapters from a template set that is
///         FROZEN AT LAUNCH, with the registry (`isAdapter`) that
///         `Oracle.setAdapterSource` gates on. Split of authority:
///           - REGISTERING a template kind is LAUNCH-WIRING ONLY. The owner
///             enables the genesis template families, then calls
///             `freezeRegistration()` — a ONE-WAY latch that permanently closes
///             `registerTemplate`/`unregisterTemplate`. After the freeze the
///             template set is IMMUTABLE: adding a new adapter FAMILY is a
///             protocol event — deploy a NEW factory (a versioning event) and
///             re-point `Oracle.oracleFactory`. There is NO ongoing owner
///             control over which families exist; the owner role exists only to
///             seal the set and then dies.
///           - DEPLOYING through a registered template is PERMISSIONLESS and
///             takes only DATA params from the caller — the factory injects the
///             canonical `oracle` address itself, so an adapter can never be
///             pointed at a rogue oracle.
///         Every adapter it mints is recorded in `isAdapter`; nothing else can
///         make that map true, which is what makes the map a trustworthy gate.
/// @dev    AUTONOMY (owner ruling 2026-08-16 — "there shouldn't be anything
///         owner-gated outside of launch"): this is shape (2) — a
///         template-FROZEN factory where adding code = protocol redeploy. The
///         owner is a single immutable admin (no timelock) whose ONLY powers
///         (register/unregister/freeze) all live BEFORE the freeze latch; once
///         `freezeRegistration()` is called the factory has NO privileged
///         ongoing surface at all. The factory holds NO funds and no protocol
///         state.
contract OracleTemplateFactory is IOracleTemplateFactory {
    /// @notice Template families. `PtLinearDiscount` is a RESERVED SLOT — the
    ///         principal-token family is NOT in scope yet (family-keying design
    ///         pending); no deploy entry point exists for it. Adding it later is
    ///         a new `deployPt...` method + a `registerTemplate(PtLinearDiscount)`.
    enum TemplateKind {
        Erc4626Unwrap, // 0 — ERC-4626 share × underlying-TWAP
        PtLinearDiscount // 1 — RESERVED (not implemented; see docstring)
    }

    /// @notice The canonical collateral Oracle injected into every adapter.
    address public immutable oracle;

    /// @notice Owner — may register/unregister template kinds. Not timelocked.
    address public immutable owner;

    /// @notice Which template kinds may currently be deployed.
    mapping(TemplateKind => bool) public templateEnabled;

    /// @notice Adapters this factory minted. THE gate `Oracle` consults.
    mapping(address => bool) public isAdapter;

    /// @notice One-way launch latch. While false, the owner may register/
    ///         unregister template kinds (launch wiring). Once
    ///         `freezeRegistration()` sets it true it can NEVER be cleared —
    ///         the template set is permanently sealed and the only way to add a
    ///         new adapter family is to deploy a new factory (versioning event).
    bool public registrationFrozen;

    error NotOwner();
    error ZeroAddress();
    error TemplateNotEnabled(TemplateKind kind);
    error TemplateNotDeployable(TemplateKind kind);
    /// @notice `registerTemplate`/`unregisterTemplate` called after the
    ///         one-way `freezeRegistration()` latch closed the template set.
    error RegistrationFrozenError();

    event TemplateRegistered(TemplateKind indexed kind);
    event TemplateUnregistered(TemplateKind indexed kind);
    event AdapterDeployed(TemplateKind indexed kind, address indexed adapter, address indexed vault);
    /// @notice The one-way freeze latch closed — template set now immutable.
    event RegistrationFrozenEvent();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address oracle_, address owner_) {
        if (oracle_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        oracle = oracle_;
        owner = owner_;
    }

    // -----------------------------------------------------------------
    // Owner: template registry (LAUNCH-WIRING ONLY — dies at freeze)
    // -----------------------------------------------------------------

    /// @notice Enable a template kind for permissionless deployment. LAUNCH
    ///         WIRING: reverts once `freezeRegistration()` has sealed the set.
    /// @dev    Reverts on `PtLinearDiscount` — reserved, not deployable yet.
    function registerTemplate(TemplateKind kind) external onlyOwner {
        if (registrationFrozen) revert RegistrationFrozenError();
        if (kind == TemplateKind.PtLinearDiscount) revert TemplateNotDeployable(kind);
        templateEnabled[kind] = true;
        emit TemplateRegistered(kind);
    }

    /// @notice Disable a template kind (existing adapters keep working; new
    ///         deployments of the kind are blocked). LAUNCH WIRING: reverts once
    ///         `freezeRegistration()` has sealed the set.
    function unregisterTemplate(TemplateKind kind) external onlyOwner {
        if (registrationFrozen) revert RegistrationFrozenError();
        templateEnabled[kind] = false;
        emit TemplateUnregistered(kind);
    }

    /// @notice ONE-WAY latch: permanently close the template set. After this
    ///         call `registerTemplate`/`unregisterTemplate` always revert, so
    ///         which adapter families exist is frozen for the life of the
    ///         factory. Adding a family later = deploy a new factory + re-point
    ///         `Oracle.oracleFactory` (a protocol versioning event). This is the
    ///         step that makes the factory autonomous: after it, the owner has
    ///         NO ongoing power over the template set (owner ruling 2026-08-16).
    /// @dev    Idempotent-safe: a second call is a harmless no-op re-emit; the
    ///         latch can never be cleared.
    function freezeRegistration() external onlyOwner {
        registrationFrozen = true;
        emit RegistrationFrozenEvent();
    }

    // -----------------------------------------------------------------
    // Permissionless: deploy through a registered template
    // -----------------------------------------------------------------

    /// @notice Deploy an `Erc4626UnwrapAdapter` for `vault`. Permissionless once
    ///         the `Erc4626Unwrap` template is registered. Caller supplies DATA
    ///         only; the factory injects `oracle`.
    /// @return adapter the freshly deployed, registered adapter.
    function deployErc4626Unwrap(
        address vault,
        bytes32 underlyingDenom,
        uint256 maxYieldPerSecondWad,
        uint256 redeemDivergenceToleranceWad
    ) external returns (address adapter) {
        if (!templateEnabled[TemplateKind.Erc4626Unwrap]) {
            revert TemplateNotEnabled(TemplateKind.Erc4626Unwrap);
        }
        adapter = address(
            new Erc4626UnwrapAdapter(
                oracle, vault, underlyingDenom, maxYieldPerSecondWad, redeemDivergenceToleranceWad
            )
        );
        isAdapter[adapter] = true;
        emit AdapterDeployed(TemplateKind.Erc4626Unwrap, adapter, vault);
    }
}
