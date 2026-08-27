// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleTemplateFactory} from "../interfaces/IOracleTemplateFactory.sol";
import {Erc4626UnwrapAdapter} from "./Erc4626UnwrapAdapter.sol";
import {ExpirySeriesAdapter} from "./ExpirySeriesAdapter.sol";
import {IPMarketMinimal} from "../interfaces/pendle/IPMarketMinimal.sol";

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
    /// @notice Template families. `ExpirySeries` is the Pendle principal-token
    ///         expiry-series family (the linear-discount shape named
    ///         `ExpirySeriesAdapter` in docs/DFK-D1-DECISION-BRIEF.md); it is now
    ///         DEPLOYABLE via `deployExpirySeries`, gated by a per-SY curated
    ///         band config the owner sets pre-freeze (DFK-17).
    enum TemplateKind {
        Erc4626Unwrap, // 0 — ERC-4626 share × underlying-TWAP
        ExpirySeries // 1 — Pendle PT expiry-series discount (see ExpirySeriesAdapter)
    }

    /// @notice The canonical collateral Oracle injected into every adapter.
    address public immutable oracle;

    /// @notice Owner — may register/unregister template kinds. Not timelocked.
    address public immutable owner;

    /// @notice Which template kinds may currently be deployed.
    mapping(TemplateKind => bool) public templateEnabled;

    /// @notice Adapters this factory minted. THE gate `Oracle` consults.
    mapping(address => bool) public isAdapter;

    // -----------------------------------------------------------------
    // ExpirySeries (Pendle PT) template-fixed + curated config
    // -----------------------------------------------------------------

    /// @notice Pendle `PendlePYLpOracle`. TEMPLATE-FIXED CODE (not curated
    ///         data): Pendle deploys this at the SAME deterministic address on
    ///         every chain, so it is pinned as a constant and injected into every
    ///         `ExpirySeriesAdapter` — a permissionless deployer can never point
    ///         an adapter at a rogue rate oracle.
    /// @dev    Verified 2026-08-25 (pendle-core-v2-public deterministic deploy).
    address public constant PENDLE_PY_LP_ORACLE = 0x5542be50420E88dd7D5B4a3D488FA6ED82F6DAc2;

    /// @notice TWAP-window floor for a series band, seconds. Mirrors the
    ///         collateral `Oracle.MIN_TWAP_SECS` (3600 = 1h); kept as a local
    ///         constant to avoid importing the full Oracle here. The ESA-A1
    ///         short-window manipulation guard.
    uint32 public constant MIN_TWAP_SECS = 3600;

    /// @notice Hard sanity ceiling on `maxImpliedRatePerSecWad` — the widest
    ///         per-second pull-to-par slope a band edge may declare. Set to a
    ///         ~50%/yr implied rate expressed per-second WAD:
    ///           0.5e18 / (365 days) = 5e17 / 31_536_000
    ///                               = 15_854_895_991 (floor) ≈ 1.585e10.
    ///         (Literal-division would be a non-integer rational const, so the
    ///         floored value is inlined; the arithmetic is shown above.)
    ///         A curated band whose deep edge exceeds this is rejected — it would
    ///         collapse the price floor toward 0 far too fast (the PT-reUSD
    ///         thin-pool crush direction of ESA-A1).
    uint256 public constant MAX_IMPLIED_RATE_PER_SEC_WAD_CAP = 15_854_895_991;

    /// @notice Hard FLOOR on `baselineRatePerSecWad` — the shallowest discount a
    ///         band may declare. Set to a ~0.5%/yr implied rate per-second WAD:
    ///           0.005e18 / (365 days) = 5e15 / 31_536_000
    ///                                 = 158_548_959 (floor) ≈ 1.585e8.
    /// @dev    WHY THIS EXISTS (ESA-A1 completeness). The adapter's ceiling is
    ///         `ONE − baselineRatePerSecWad·t`. A curated `baseline == 0` sets
    ///         that ceiling to exactly ONE — par — so a PT manipulated all the
    ///         way UP to par would still pass the band, and the TWAP-inflation /
    ///         overvalued-PT direction (the Sherlock 2025-06 Notional-Exponent
    ///         bad-debt shape) would be entirely undefended. `baseline < max`
    ///         alone does NOT prevent that. Without this floor the CAPITAL_LOSS
    ///         row's claimed "hard min/max on band edges" mitigation is false.
    ///         TRADEOFF (accepted): a PT genuinely trading richer than ~0.5%/yr
    ///         implied prices UNSAFE and fails closed rather than being served —
    ///         the deliberate direction for this adapter family.
    ///
    ///         SCOPE — this floor is a DEGENERATE-VALUE BACKSTOP, not the real
    ///         inflation defense. At `baseline == MIN` a 10%/yr-implied PT can
    ///         still be inflated to ~0.5%/yr implied (≈4.7% of price at t=6mo)
    ///         inside the band. The real ceiling protection is the per-family
    ///         CURATED `baselineRatePerSecWad` being set near that family's
    ///         realistic minimum implied yield; the constant only guarantees the
    ///         ceiling cannot be switched off entirely.
    uint256 public constant MIN_BASELINE_RATE_PER_SEC_WAD = 158_548_959;

    /// @notice Curated per-family (per-SY) band + window params for the
    ///         ExpirySeries template. These are the ESA-A1 SAFETY parameters: a
    ///         permissionless `deployExpirySeries` caller can NEVER supply them
    ///         (DFK-17) — the owner seeds them pre-freeze and they ride the family
    ///         binding's onboarding window.
    struct SeriesBandConfig {
        bytes32 underlyingDenom; // Oracle-keyed denom of the PT's redemption asset
        uint32 twapDuration; // TWAP window, seconds (≥ MIN_TWAP_SECS)
        uint256 baselineRatePerSecWad; // shallow-discount edge slope
        uint256 maxImpliedRatePerSecWad; // deep-discount edge slope (> baseline, ≤ cap)
    }

    /// @notice SY ⇒ curated band config. Keyed by the market's SY so every PT in
    ///         one Pendle family (same SY, different maturities) shares one band.
    mapping(address => SeriesBandConfig) public seriesBandConfig;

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
    /// @notice `deployExpirySeries` for a market whose SY has no curated band
    ///         config — the ESA-A1 params are never caller-supplied (DFK-17).
    error NoBandConfig(address sy);
    /// @notice `setSeriesBandConfig` given a malformed band (zero SY/denom,
    ///         short window, mis-ordered/zero/over-cap edges).
    error BandConfigInvalid();
    /// @notice The freshly-deployed adapter's own machinery predicate rejected
    ///         the market's resolved PT (fake/non-allowlisted PT via a rogue market).
    error MachineryCheckFailed(address pt);

    event TemplateRegistered(TemplateKind indexed kind);
    event TemplateUnregistered(TemplateKind indexed kind);
    event AdapterDeployed(TemplateKind indexed kind, address indexed adapter, address indexed vault);
    /// @notice The one-way freeze latch closed — template set now immutable.
    event RegistrationFrozenEvent();
    /// @notice Owner seeded/updated a curated ExpirySeries band config for `sy`.
    event SeriesBandConfigSet(address indexed sy, bytes32 underlyingDenom, uint32 twapDuration);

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
    /// @dev    Both genesis families (`Erc4626Unwrap`, `ExpirySeries`) are now
    ///         deployable; there is no reserved slot to block.
    function registerTemplate(TemplateKind kind) external onlyOwner {
        if (registrationFrozen) revert RegistrationFrozenError();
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

    // -----------------------------------------------------------------
    // Owner: ExpirySeries curated band config (LAUNCH-WIRING ONLY)
    // -----------------------------------------------------------------

    /// @notice Seed/update the curated band config for a Pendle family (keyed by
    ///         its SY). LAUNCH WIRING under the SAME latch as `registerTemplate`:
    ///         reverts once `freezeRegistration()` has sealed the set. DFK-17:
    ///         these are the ESA-A1 curated SAFETY params — a permissionless
    ///         `deployExpirySeries` caller can NEVER supply them; they exist only
    ///         because the owner set them here pre-freeze.
    /// @dev    Validates: nonzero SY + underlyingDenom; `twapDuration ≥
    ///         MIN_TWAP_SECS`; `baseline < max`; `max` nonzero and
    ///         `≤ MAX_IMPLIED_RATE_PER_SEC_WAD_CAP`. Enforces the same
    ///         band ordering the adapter constructor re-checks (defence in depth).
    function setSeriesBandConfig(address sy, SeriesBandConfig calldata cfg) external onlyOwner {
        if (registrationFrozen) revert RegistrationFrozenError();
        if (
            sy == address(0) || cfg.underlyingDenom == bytes32(0) || cfg.twapDuration < MIN_TWAP_SECS
                || cfg.baselineRatePerSecWad < MIN_BASELINE_RATE_PER_SEC_WAD
                || cfg.baselineRatePerSecWad >= cfg.maxImpliedRatePerSecWad
                || cfg.maxImpliedRatePerSecWad == 0
                || cfg.maxImpliedRatePerSecWad > MAX_IMPLIED_RATE_PER_SEC_WAD_CAP
        ) revert BandConfigInvalid();
        seriesBandConfig[sy] = cfg;
        emit SeriesBandConfigSet(sy, cfg.underlyingDenom, cfg.twapDuration);
    }

    // -----------------------------------------------------------------
    // Permissionless: deploy an ExpirySeries (Pendle PT) adapter
    // -----------------------------------------------------------------

    /// @notice Deploy an `ExpirySeriesAdapter` for a Pendle `market`.
    ///         Permissionless once the `ExpirySeries` template is registered. The
    ///         caller supplies ONLY the market address; EVERYTHING else is
    ///         machinery-derived (the SY/PT resolved from the market, the
    ///         template-fixed `PENDLE_PY_LP_ORACLE`, the injected `oracle`) or
    ///         CURATED (the per-SY band config the owner seeded pre-freeze). No
    ///         safety parameter is caller-supplied — the ESA-A1/ESA-A2 / DFK-17
    ///         compliance surface.
    /// @dev    Reverts `NoBandConfig` if the market's SY has no curated band —
    ///         a family must be curated before any of its maturities can list.
    /// @return adapter the freshly deployed, registered adapter.
    function deployExpirySeries(address market) external returns (address adapter) {
        if (!templateEnabled[TemplateKind.ExpirySeries]) {
            revert TemplateNotEnabled(TemplateKind.ExpirySeries);
        }
        (address sy,,) = IPMarketMinimal(market).readTokens();
        SeriesBandConfig memory cfg = seriesBandConfig[sy];
        if (cfg.underlyingDenom == bytes32(0)) revert NoBandConfig(sy);

        adapter = address(
            new ExpirySeriesAdapter(
                oracle,
                cfg.underlyingDenom,
                market,
                PENDLE_PY_LP_ORACLE,
                cfg.twapDuration,
                cfg.baselineRatePerSecWad,
                cfg.maxImpliedRatePerSecWad
            )
        );

        // Machinery self-check (ESA-A2): the resolved PT must pass the adapter's
        // own R10(iii) predicate — Pendle-factory-allowlist minted, `isPT`-vouched,
        // and redeeming into the band-config SY. Kills a caller-supplied fake
        // market whose `readTokens()` names a fake PT. RESIDUAL (documented in
        // docs/EXPIRY-SERIES-ADAPTER-DESIGN.md): a fake market naming a REAL PT
        // still deploys — its rate reads are attacker-controlled within the band —
        // so wiring stays owner-reviewed (AAW-A2 WIN); permissionless wiring must
        // add a market-validity gate (marketFactory.isValidMarket) first.
        address pt_ = ExpirySeriesAdapter(adapter).pt();
        if (!ExpirySeriesAdapter(adapter).isMember(bytes32(uint256(uint160(pt_))), sy)) {
            revert MachineryCheckFailed(pt_);
        }

        isAdapter[adapter] = true;
        emit AdapterDeployed(TemplateKind.ExpirySeries, adapter, market);
    }
}
