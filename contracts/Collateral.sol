// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {V3PoolSelector} from "./lib/V3PoolSelector.sol";
import {IPositionCustody} from "./lib/PositionCustody.sol";

/// @title  IDiscoOracle
/// @notice The Disco-driven LTV/rate oracle interface. Implementation lands in
///         Phase D when LtvDisco.sol is built. Until then, Collateral can be
///         deployed with `address(0)` for the oracle and falls back to
///         `temp_ltv` for `currentMaxLTV`.
interface IDiscoOracle {
    /// @notice Disco's LTV reading for `asset`. Returns 0 if unavailable.
    /// @dev    Q83 / R57: this is the STAKE-WEIGHTED mean of the LTV slots
    ///         Disco stakers chose for the asset (each MBRN votes for the
    ///         slot it sits in and is first-loss ahead of every lower slot),
    ///         rate-limited inside LtvDisco to 5 pp per 14 days. Before Q83
    ///         it was `MBRN / VT` capped at the hard cap — i.e. the hard cap
    ///         for every asset that had never been slashed.
    function queryAverageLTV(bytes32 asset) external view returns (uint256);
}

/// @title  Collateral
/// @notice Per-asset collateral parameters (cAssets). Solidity port of
///         `specs/quint/organs/collateral.qnt`, extended with the autonomous-
///         onboarding rules from `AUTONOMOUS_COLLATERAL.md` enhancements
///         #1 (LTV from Disco), #2/#3 (90-day hard no-withdraw lock), #4
///         (borrow cap during onboarding).
/// @dev    Two onboarding paths:
///         (1) `addAssetAtInstantiate` — owner-only, callable while no
///             window is active for the asset. Sets `onboarding_window_end = 0`
///             so the asset behaves as fully-onboarded from day one.
///         (2) REMEDIATION (Stream 1 / Phase O): `maybeOnboard` — Disco-only.
///             Called once from `LtvDisco._bootstrapAsset` when a previously
///             unknown asset's first capital-at-risk deposit lands (Transmuter
///             tranche or Disco slot). Stamps `onboarding_window_end =
///             block.timestamp + 90 days`, sets `temp_ltv` from a 40%-capped
///             Disco-derived starting LTV. NO owner / governance step exists
///             on this path. Mirrors `RegisterAsset` in
///             quint/solidity_lift/onboarding_oracle_voting.qnt.
///         Withdrawal-bearing organs (CDP, Transmuter, LtvDisco) consult
///         `requireWithdrawAllowed` before processing exits during the window.
///         The CDP consults `requireBorrowAllowed` for borrow-cap enforcement.
contract Collateral is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // Asset record
    // -----------------------------------------------------------------

    struct AssetParams {
        bytes32 denom;
        uint256 temp_ltv; // bootstrap LTV; ≤ MAX_LTV_HARD_CAP
        uint256 max_threshold_to_delay; // CDP threshold for liquidation delay
        address oracle_source; // per-asset price oracle
        // DISPLAY-ONLY (ruling 2026-09-06; KNOWN-BY-DESIGN "Collateral.enabled").
        // NOT a delisting lever: no protocol path branches on it — its only
        // reader is FrontendLens._paramsFor. Risk gating lives in dynamic LTV,
        // voted supply caps and onboarding windows. Post-renounce it freezes
        // at `true` forever (updateAsset is owner-direct, not timelocked).
        bool enabled;
        uint64 onboarding_window_end; // 0 = genesis; T+90d = autonomous
        // PORT-ONLY (owner-ruled 2026-09-17/19; CAPITAL_LOSS_SURFACE SCI-A1).
        // The asset's LTV CAP — the ONE risk parameter of a listing, set at
        // CREATION and immutable ({updateAsset} reverts `LtvCapImmutable`).
        // `0` at registration means the default `MAX_LTV_HARD_CAP` (90%).
        // Everything else is DERIVED from it:
        //   - `currentMaxLTV` clamps the Disco-voted LTV to this cap;
        //   - cap > MAX_LTV_HARD_CAP  ⇒  NO liquidation-delay window
        //     (`max_threshold_to_delay` forced to 0 — at a 96% cap a 4% window
        //     would put the immediate threshold at 99.84% LTV, no keeper
        //     buffer, and a depeg gives no time to wait);
        //   - that same predicate is the position's collateral CLASS: the
        //     CDP never mixes delayed and no-delay collateral in one position
        //     ({requireSameCollateralClass}), so a no-delay position's window
        //     is exactly 0, never a value-weighted blend.
        // An asset "evolves" by listing a NEW segment (same token, new cap) —
        // never by moving this value under open positions.
        uint256 max_ltv_cap;
    }

    // -----------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------

    /// @notice 90 days in seconds. Hard-coded per AUTONOMOUS_COLLATERAL.md.
    uint256 public constant ONBOARDING_WINDOW_DURATION = 90 days;

    /// @notice Per-asset registry. Keyed by `denom`.
    mapping(bytes32 => AssetParams) public assets;

    /// @notice Tracks whether an asset has ever been registered. Lets us
    ///         distinguish "no record" from "record with zero values".
    mapping(bytes32 => bool) public assetExists;

    /// @notice Ordered list of every registered asset. Append-only — used by
    ///         `peersForOnboarding` to enumerate the eligible peer set
    ///         (onboarded AND out-of-window) for Phase O.1.A's
    ///         peer-ranked starting LTV.
    /// @dev    Bounded by the realistic asset count (≤ ~50 over protocol
    ///         lifetime). `peersForOnboarding` is view-only; the O(N) scan
    ///         is acceptable.
    bytes32[] internal _assetList;

    /// @notice Disco oracle. Set after Phase D's LtvDisco.sol is deployed.
    ///         When `address(0)`, `currentMaxLTV` falls back to `temp_ltv`.
    IDiscoOracle public discoOracle;

    /// @notice LtvDisco contract address — the sole caller permitted to
    ///         invoke `maybeOnboard`. Stream 1 / Phase O. Default
    ///         `address(0)` ⇒ no autonomous onboarding can occur until
    ///         governance wires Disco via `setLtvDiscoContract`.
    address public ltvDiscoContract;

    // -----------------------------------------------------------------
    // Per-position custody clone factory + free-list (net-new; Phase B)
    // -----------------------------------------------------------------
    // The clone factory lives HERE, not on the CDP: `Cdp` is already far over
    // EIP-170, and keeping `Clones.clone` + the recycler off it avoids growing
    // that overage while `Collateral` has ample headroom. Custody POLICY is
    // still a CDP concern (which position is isolated, when it promotes or
    // demotes) — this contract only mints and recycles the physical clones the
    // CDP asks for, and never inspects a position.

    /// @notice The CDP authorized to acquire/release custody clones. Set once
    ///         via {wireCustody}. `address(0)` ⇒ the factory is dormant and the
    ///         CDP falls back to minting clones itself (see `Cdp._custodyFor`).
    address public custodyCdp;

    /// @notice EIP-1167 implementation every custody clone delegatecalls into
    ///         (a `PositionCustody`). Set once via {wireCustody}.
    address public custodyImpl;

    /// @notice Drained, recyclable clones ready to be re-issued to a new
    ///         position. EIP-6780 (Cancun) makes SELFDESTRUCT unable to erase a
    ///         contract created in an earlier transaction, so drained clones are
    ///         RECYCLED here, never destroyed — otherwise every closed position
    ///         would leak a permanently un-reclaimable contract and clone count
    ///         would ratchet with cumulative positions instead of with the
    ///         high-water mark of concurrently-isolated ones. DETACHED clones
    ///         (handed to an auction winner) are NEVER pushed here.
    address[] private _custodyFreeList;

    /// @notice Max recycled candidates {acquireClone} will inspect before it
    ///         gives up and mints a fresh clone.
    /// @dev    DoS BOUND (2026-09-19, added with default-on custody). Each
    ///         candidate costs three external staticcalls, and `isEmpty()`
    ///         itself walks the clone's token list — so an unbounded scan lets
    ///         anyone who can get clones released (close a position) and then
    ///         donate 1 wei to them build a prefix of never-acceptable entries
    ///         that runs `acquireClone` out of gas. The pops would then roll
    ///         back with the reverting tx, making the prefix PERMANENT and
    ///         bricking every promote — i.e. every deposit into an
    ///         above-floor position.
    ///         Unreachable before default-on custody: nothing was custodied, so
    ///         no clone was ever minted or released and this list was provably
    ///         always empty. Default-on makes clones ordinary, so this bound is
    ///         part of that change rather than a pre-existing issue we inherited.
    ///         Bounded scanning still POPS what it inspects, so a poisoned
    ///         prefix drains a few entries per call instead of blocking forever.
    uint256 internal constant MAX_FREE_LIST_SCAN = 5;

    // NOTE ON PLACEMENT: this block is declared LAST, after every
    // pre-existing state variable, so adding it moved NO existing
    // storage slot. `Collateral` is deployed with a direct `new`
    // (no proxy), so layout is not upgrade-critical — but
    // `test/gas-audit/MembraneLiquidateGas.t.sol` pokes
    // `discoOracle` through a HARD-CODED slot index with `vm.store`,
    // and inserting these two slots next to the asset registry (where
    // they logically belong) silently broke that fixture's setUp.
    // Append here; keep the reading order by following the section
    // comments, not the declaration order.
    // -----------------------------------------------------------------
    // LTV CHANGE CAP — the per-asset max-LTV glide
    // OWNER RULING 2026-09-22. PORT-ONLY (N4): matches neither the Quint
    // per-deposit switching intent nor any committed Rust — see
    // audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md and
    // docs/LTV-CHANGE-PARITY-AUDIT.md §7.
    // -----------------------------------------------------------------

    /// @notice Per-asset glide state. `targetMaxLTV` is where the asset's LTV
    ///         WANTS to be (onboarding window / Disco / cap clamp);
    ///         `currentMaxLTV` is where it is ALLOWED to be right now.
    /// @dev    Packs into two slots: {applied, committed} then
    ///         {windowStart, seeded}.
    struct LtvGlide {
        /// @dev The settled LTV at the start of the open window (WAD).
        ///      Bounded by the asset's `max_ltv_cap`, so uint128 is ample.
        uint128 applied;
        /// @dev The SIGNED WAD offset committed for this window.
        ///      `|committed| <= MAX_LTV_MOVE_PER_PERIOD` at every write.
        ///      Positive = the line is gliding up, negative = down, zero =
        ///      no move in flight.
        int128 committed;
        /// @dev When the open window started. The window ends at
        ///      `windowStart + LTV_GLIDE_PERIOD_S`.
        uint64 windowStart;
        /// @dev False only for an asset registered before this mechanism
        ///      existed (none on any live deployment — `_registerAsset`
        ///      seeds every path). `currentMaxLTV` degrades to
        ///      `targetMaxLTV` when false, so the fallback is the old
        ///      behaviour rather than a revert or a zero LTV.
        bool seeded;
    }

    /// @notice asset ⇒ glide state. Read through {ltvGlideOf}.
    mapping(bytes32 => LtvGlide) internal _ltvGlide;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error AssetAlreadyRegistered(bytes32 denom);
    error AssetNotRegistered(bytes32 denom);
    error LtvAboveHardCap(uint256 attempted, uint256 cap);
    error AssetInOnboardingWindow(bytes32 denom, uint64 windowEnd);
    error BorrowExceedsTrancheCap(bytes32 denom, uint256 totalAfter, uint256 lent);
    error WindowEndImmutable(uint64 attempted, uint64 existing);
    error TempLtvImmutable(uint256 attempted, uint256 existing);
    // LTV-cap listing model (owner-ruled 2026-09-17/19):
    error LtvCapImmutable(bytes32 denom, uint256 attempted, uint256 existing);
    error LtvCapOutOfRange(bytes32 denom, uint256 attempted, uint256 max);
    error NoDelayAssetHasWindow(bytes32 denom, uint256 attempted);
    error MixedDelayClassCollateral(bytes32 existing, bytes32 added);
    error InvalidParams();
    error UnknownConfigField(bytes32 fieldId);
    // REMEDIATION (Stream 1 / Phase O):
    error NotLtvDisco();
    error StartingLtvAboveCap(uint256 attempted, uint256 cap);
    error WindowEndMismatch(uint64 attempted, uint64 expected);
    // Phase B — custody clone factory:
    error CustodyAlreadyWired();
    error CustodyNotWired();
    error NotCustodyCdp();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event AssetAddedAtInstantiate(bytes32 indexed denom, uint256 tempLtv);
    /// @notice Emitted by `maybeOnboard` for Stream-1 autonomous adds.
    event AssetMaybeOnboarded(bytes32 indexed denom, uint256 startingLtv, uint64 windowEnd);
    event AssetUpdated(bytes32 indexed denom);
    /// @notice Emitted once, at registration, with the asset's immutable LTV
    ///         cap and the delay class it derives (owner-ruled 2026-09-19).
    event AssetLtvCapSet(bytes32 indexed denom, uint256 cap, bool noDelay);
    /// @notice Emitted on EVERY write to an asset's glide state — seeding at
    ///         registration, a window close/open, a fresh window, and an
    ///         in-window pull-back. A poke that changes nothing emits
    ///         nothing, so the event stream is the exact history of the
    ///         asset's liquidation line (owner ruling 2026-09-22).
    event LtvGlideUpdated(bytes32 indexed denom, uint128 applied, int128 committed, uint64 windowStart);
    event DiscoOracleUpdated(address previous, address current);
    event LtvDiscoContractUpdated(address previous, address current);
    // Phase B — custody clone factory:
    event CustodyWired(address indexed cdp, address indexed impl);
    event CustodyCloneAcquired(uint256 indexed positionId, address indexed clone, bool recycled);
    event CustodyCloneReleased(uint256 indexed positionId, address indexed clone);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @param genesisAssets List of assets to register at instantiate time.
    ///                      Each gets `onboarding_window_end = 0`.
    constructor(address owner_, address governance_, AssetParams[] memory genesisAssets) {
        _initAccessControl(owner_, governance_);
        for (uint256 i = 0; i < genesisAssets.length; ++i) {
            AssetParams memory p = genesisAssets[i];
            if (p.onboarding_window_end != 0) revert InvalidParams();
            _registerAsset(p);
            emit AssetAddedAtInstantiate(p.denom, p.temp_ltv);
        }
    }

    // -----------------------------------------------------------------
    // Add / update
    // -----------------------------------------------------------------

    /// @notice Owner-callable runtime add for a genesis-style asset (no
    ///         onboarding window). Useful when governance wants to onboard
    ///         a pre-vetted asset without the 90-day cooling period.
    function addAssetAtInstantiate(AssetParams calldata params) external onlyOwner nonReentrant {
        if (params.onboarding_window_end != 0) revert InvalidParams();
        _registerAsset(params);
        emit AssetAddedAtInstantiate(params.denom, params.temp_ltv);
    }

    /// @notice REMEDIATION (Stream 1 / Phase O): autonomous onboarding entry.
    ///         Disco-only. Replaces the previous `addAssetAutonomous` which
    ///         was owner-or-governance-gated (capped at the legacy 90% LTV).
    ///         This path stamps a 90-day window and locks a Disco-derived
    ///         `temp_ltv` capped at `MAX_STARTING_LTV` (40%).
    /// @param  asset        the asset's `bytes32` denom (= address cast).
    /// @param  route        the bootstrap route chosen by Disco at register
    ///                      time (currently emitted via Oracle.setRouteOracle;
    ///                      we accept it here for traceability + so future
    ///                      param-record additions can audit the choice).
    /// @param  startingLtv  Disco-derived starting LTV (≤ MAX_STARTING_LTV).
    /// @param  windowEnd    MUST equal `block.timestamp + 90 days`. Disco
    ///                      computes the value; we re-verify here so a
    ///                      compromised Disco cannot stamp a longer window.
    /// @dev    Mirrors quint/solidity_lift/onboarding_oracle_voting.qnt
    ///         action `RegisterAsset` + AUTONOMOUS_COLLATERAL §7 ("oracle
    ///         auto-selected from V3 pools").
    ///
    ///         REENTRANCY: intra-protocol callback gated by onlyDisco —
    ///         no nonReentrant. Disco may call this synchronously from
    ///         inside its own `nonReentrant` paths (`submitDeposit` ⇒
    ///         `_bootstrapAsset` ⇒ `maybeOnboard`).
    function maybeOnboard(
        bytes32 asset,
        V3PoolSelector.Route calldata route,
        uint256 startingLtv,
        uint64 windowEnd
    ) external {
        // [STEP MO-1: auth.]
        if (msg.sender != ltvDiscoContract) revert NotLtvDisco();
        // [/STEP MO-1]

        // [STEP MO-2: idempotency — silently no-op on second call so the
        //              Disco bootstrap path can be defensive against
        //              re-entry from a follow-on deposit.]
        // WHY: the spec says "subsequent deposits no-op" (MaybeOnboard.t.sol);
        // we model that by returning early when the asset is already
        // registered. We do NOT revert because Disco's `submitDeposit` will
        // call this on EVERY deposit (it gates internally) and we want a
        // cheap no-op rather than a hard-revert on the hot path.
        if (assetExists[asset]) return;
        // [/STEP MO-2]

        // [STEP MO-3: starting-LTV cap.]
        if (startingLtv > MembraneConstants.MAX_STARTING_LTV) {
            revert StartingLtvAboveCap(startingLtv, MembraneConstants.MAX_STARTING_LTV);
        }
        // [/STEP MO-3]

        // [STEP MO-4: window-end re-verification.]
        // WHY: even though Disco computes this, we recompute and compare —
        // ensures a compromised Disco cannot stamp a longer window (a
        // 365-day window would freeze deposits indefinitely under §2).
        uint64 expectedEnd = uint64(block.timestamp + ONBOARDING_WINDOW_DURATION);
        if (windowEnd != expectedEnd) {
            revert WindowEndMismatch(windowEnd, expectedEnd);
        }
        // [/STEP MO-4]

        // [STEP MO-5: build the asset record + register.]
        AssetParams memory stamped;
        stamped.denom = asset;
        stamped.temp_ltv = startingLtv;
        stamped.max_threshold_to_delay = 95e16; // conservative default
        stamped.oracle_source = address(0); // Disco-routed via Oracle.setRouteOracle
        stamped.enabled = true;
        stamped.onboarding_window_end = windowEnd;
        // SCI-A1: this path has NO owner/governance step, so it lists at the
        // DEFAULT cap (90%, delayed class) — a higher cap needs a Disco vote
        // at bootstrap (owner 2026-09-19: "it has to be an LTVDisco vote on
        // bootstrap … if they mess up the liquidation labeling it's on
        // them"), which this path does not carry yet. Immutable afterwards;
        // a higher-cap SEGMENT can be listed later under a new denom.
        stamped.max_ltv_cap = 0;
        _registerAsset(stamped);
        // [/STEP MO-5]

        emit AssetMaybeOnboarded(asset, startingLtv, windowEnd);
        // Silences the unused-param lint while preserving the route on the
        // calldata for off-chain indexers / future param-record additions.
        route;
    }

    /// @notice Owner-only mutator for fields OTHER than `onboarding_window_end`,
    ///         `temp_ltv` and `max_ltv_cap` — all immutable post-registration.
    function updateAsset(AssetParams calldata params) external onlyOwner nonReentrant {
        if (!assetExists[params.denom]) revert AssetNotRegistered(params.denom);
        AssetParams storage existing = assets[params.denom];
        if (params.onboarding_window_end != existing.onboarding_window_end) {
            revert WindowEndImmutable(params.onboarding_window_end, existing.onboarding_window_end);
        }
        if (params.temp_ltv != existing.temp_ltv) {
            revert TempLtvImmutable(params.temp_ltv, existing.temp_ltv);
        }
        // SCI-A1: the cap never moves on a live asset (open positions'
        // liquidation regime and class must not change underneath them; list
        // a new segment instead). `0` = "unchanged". A no-delay asset can
        // never be handed a window.
        if (params.max_ltv_cap != 0 && params.max_ltv_cap != existing.max_ltv_cap) {
            revert LtvCapImmutable(params.denom, params.max_ltv_cap, existing.max_ltv_cap);
        }
        _requireNoWindowIfNoDelay(params.denom, existing.max_ltv_cap, params.max_threshold_to_delay);
        existing.max_threshold_to_delay = params.max_threshold_to_delay;
        existing.oracle_source = params.oracle_source;
        existing.enabled = params.enabled;
        emit AssetUpdated(params.denom);
    }

    function _registerAsset(AssetParams memory p) internal {
        // The Transmuter's global-senior tranche key can never be a listing
        // (docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md §2).
        if (p.denom == bytes32(0) || p.denom == MembraneConstants.GLOBAL_SENIOR_KEY) revert InvalidParams();
        if (assetExists[p.denom]) revert AssetAlreadyRegistered(p.denom);
        // LTV cap: 0 ⇒ default; otherwise bounded by the absolute ceiling.
        if (p.max_ltv_cap == 0) p.max_ltv_cap = MembraneConstants.MAX_LTV_HARD_CAP;
        if (p.max_ltv_cap > MembraneConstants.NO_DELAY_LTV_HARD_CAP) {
            revert LtvCapOutOfRange(p.denom, p.max_ltv_cap, MembraneConstants.NO_DELAY_LTV_HARD_CAP);
        }
        if (p.temp_ltv > p.max_ltv_cap) {
            revert LtvAboveHardCap(p.temp_ltv, p.max_ltv_cap);
        }
        _requireNoWindowIfNoDelay(p.denom, p.max_ltv_cap, p.max_threshold_to_delay);
        assets[p.denom] = p;
        assetExists[p.denom] = true;
        emit AssetLtvCapSet(p.denom, p.max_ltv_cap, _noDelay(p.max_ltv_cap));
        // OWNER RULING 2026-09-22: seed the glide on EVERY registration path
        // (genesis constructor, `addAssetAtInstantiate`, autonomous
        // `maybeOnboard`) so the asset's line starts at `temp_ltv` and every
        // subsequent move — day-90 onboarding expiry, the 1000-MBRN Disco
        // floor cliff in BOTH directions, an auction slash — has to ramp at
        // ≤ MAX_LTV_MOVE_PER_PERIOD per LTV_GLIDE_PERIOD_S.
        _seedGlide(p.denom, p.temp_ltv);
        // REMEDIATION (Phase O.1.A): index the asset so the peer-ranked
        // starting-LTV view can enumerate the eligible peer set.
        _assetList.push(p.denom);
    }

    /// @dev The delay class is DERIVED from the cap: above the default hard cap
    ///      there is no window.
    function _noDelay(uint256 cap) private pure returns (bool) {
        return cap > MembraneConstants.MAX_LTV_HARD_CAP;
    }

    /// @dev SCI-A1: `noDelay ⇒ max_threshold_to_delay == 0`, enforced on every
    ///      write so stored state can never contradict the derived class.
    function _requireNoWindowIfNoDelay(bytes32 denom, uint256 cap, uint256 window) private pure {
        if (_noDelay(cap) && window != 0) revert NoDelayAssetHasWindow(denom, window);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (Phase O.1.A) — peer enumeration for projectedStartingLtv
    // -----------------------------------------------------------------

    /// @notice Public view: every asset that has been onboarded AND is out
    ///         of its onboarding window, excluding `newAsset`. Consumed by
    ///         `LtvDisco.projectedStartingLtv` to rank a candidate's score
    ///         against the live peer set.
    /// @dev    Bounded by the realistic asset count (≤ ~50 over the
    ///         protocol's lifetime). `newAsset` is excluded so the caller
    ///         can pass the to-be-bootstrapped asset and get a clean peer
    ///         set in one query.
    function peersForOnboarding(bytes32 newAsset) external view returns (bytes32[] memory peers) {
        // [STEP PFO-1: count eligible peers so we can size the array.]
        uint256 count = 0;
        uint256 n = _assetList.length;
        for (uint256 i = 0; i < n; i++) {
            bytes32 denom = _assetList[i];
            if (denom == newAsset) continue;
            AssetParams memory p = assets[denom];
            // Eligible iff onboarded (assetExists) AND out-of-window
            // (`block.timestamp >= onboarding_window_end`). Genesis assets
            // have `onboarding_window_end == 0`, so they always qualify.
            if (uint256(p.onboarding_window_end) <= block.timestamp) {
                count++;
            }
        }
        // [/STEP PFO-1]

        // [STEP PFO-2: fill.]
        peers = new bytes32[](count);
        uint256 j = 0;
        for (uint256 i = 0; i < n; i++) {
            bytes32 denom = _assetList[i];
            if (denom == newAsset) continue;
            AssetParams memory p = assets[denom];
            if (uint256(p.onboarding_window_end) <= block.timestamp) {
                peers[j++] = denom;
            }
        }
        // [/STEP PFO-2]
    }

    // -----------------------------------------------------------------
    // PORT-ONLY — frontend enumeration views over `_assetList`
    // -----------------------------------------------------------------

    /// @notice Number of registered assets. Lets a periphery lens size its
    ///         result array in one read before pulling per-asset params.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Exposes the length of the append-only
    ///         `_assetList` (which is `internal`).
    function assetCount() external view returns (uint256) {
        return _assetList.length;
    }

    /// @notice The `denom` of the asset at index `i` in registration order.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Reverts (array OOB) if `i >= assetCount()`.
    function assetAt(uint256 i) external view returns (bytes32) {
        return _assetList[i];
    }

    /// @notice The full ordered list of registered asset denoms. Consumed by
    ///         FrontendLens to enumerate the collateral basket in one call.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Copies `_assetList` (the `internal`
    ///         append-only index) to memory. Bounded by the realistic asset
    ///         count (≤ ~50 over the protocol's lifetime) — same bound as
    ///         `peersForOnboarding`.
    function assetList() external view returns (bytes32[] memory) {
        return _assetList;
    }

    // -----------------------------------------------------------------
    // §1 — Dynamic LTV (Disco-driven outside onboarding window)
    // -----------------------------------------------------------------

    /// @notice Where `asset`'s max LTV WANTS to be, ignoring the change cap.
    ///         During the onboarding window returns `temp_ltv`; afterward the
    ///         Disco reading (or `temp_ltv` as a fallback when the oracle is
    ///         unset or Disco reports 0), clamped to the asset's immutable cap.
    /// @dev    This is verbatim the pre-2026-09-22 `currentMaxLTV` body,
    ///         renamed. It is the GOAL the glide walks toward; NOTHING in the
    ///         protocol should gate solvency on it — use {currentMaxLTV}.
    ///         Exposed because the glide is only legible next to its target
    ///         (lens/app show "90% → gliding to 75%"), and because
    ///         {pokeLtv} needs it.
    ///         Q83 / R57 (PR #40): the Disco reading is the STAKE-WEIGHTED mean
    ///         of the LTV slots its stakers voted, and it is ALREADY rate
    ///         limited inside LtvDisco to 5 pp per 14 days.
    ///         ⚠ Q89 merge, FLAGGED, NOT RESOLVED: that makes TWO rate limits
    ///         in series — the one inside LtvDisco (PR #40) and this
    ///         contract's glide (`master`, owner ruling 2026-09-22). The owner
    ///         ruled on 2026-11-15 "keep one LTV rate limit, not two"; the
    ///         change to PR #40 is a queued follow-up. Both are kept here.
    ///         LtvDisco also calls {currentMaxLTV} (a view) once per asset to
    ///         seed its reading (`LtvDisco._ltvReseat`); that view must stay a
    ///         pure read for the seeding to be re-entrancy-free.
    function targetMaxLTV(bytes32 asset) public view returns (uint256 ltv) {
        if (!assetExists[asset]) revert AssetNotRegistered(asset);
        AssetParams memory p = assets[asset];
        if (block.timestamp < p.onboarding_window_end) {
            return p.temp_ltv;
        }
        if (address(discoOracle) == address(0)) {
            return p.temp_ltv;
        }
        ltv = discoOracle.queryAverageLTV(asset);
        if (ltv == 0) {
            ltv = p.temp_ltv;
        }
        // Clamp to THIS asset's cap (owner-ruled 2026-09-19): a 96% segment
        // may be voted up to 96; a default listing stays at the 90% hard cap.
        if (ltv > p.max_ltv_cap) {
            ltv = p.max_ltv_cap;
        }
    }

    /// @notice Current max-LTV for `asset` — the value EVERY solvency,
    ///         liquidation and borrow path must read. Signature unchanged
    ///         across the 2026-09-22 ruling: callers keep working, they just
    ///         stop seeing instant jumps.
    /// @dev    `applied + committed × min(1, elapsed/LTV_GLIDE_PERIOD_S)`,
    ///         clamped to [0, max_ltv_cap]. Pure view — it never advances the
    ///         window; {pokeLtv} does that, and every protocol path that gates
    ///         on this value pokes first (`Cdp._refreshLtvFromCollateral`).
    ///
    ///         An UN-POKED asset therefore holds its last glided value: an
    ///         elapsed window does not auto-commit the next move. That is
    ///         deliberate — un-cranked time is not conviction, and banking it
    ///         would reintroduce exactly the jump this mechanism prevents.
    function currentMaxLTV(bytes32 asset) public view returns (uint256) {
        LtvGlide memory g = _ltvGlide[asset];
        // Un-seeded ⇒ either unregistered (targetMaxLTV reverts
        // `AssetNotRegistered`, preserving the old revert) or a pre-glide
        // asset, which degrades to the old behaviour rather than to 0.
        if (!g.seeded) return targetMaxLTV(asset);
        return _glidedValue(assets[asset].max_ltv_cap, g);
    }

    /// @dev The view formula. `committed × elapsed / P` truncates TOWARD ZERO
    ///      (Solidity signed division), so a partial move is always delivered
    ///      slightly short of schedule in both directions — an increase
    ///      arrives no faster than linear, and a decrease bites no harder.
    ///      The ≤1-wei asymmetry is immaterial against a 5e16 step.
    function _glidedValue(uint256 cap, LtvGlide memory g) private view returns (uint256) {
        uint256 elapsed = block.timestamp - uint256(g.windowStart);
        uint256 period = MembraneConstants.LTV_GLIDE_PERIOD_S;
        int256 moved = int256(g.committed);
        if (elapsed < period) {
            moved = (moved * int256(elapsed)) / int256(period);
        }
        int256 v = int256(uint256(g.applied)) + moved;
        // Both clamps are belt-and-braces: `applied` is proven to stay in
        // [0, cap] and `applied + committed` never leaves it either (see
        // {pokeLtv}). They cost 2 comparisons and make the invariant local.
        if (v <= 0) return 0;
        uint256 u = uint256(v);
        return u > cap ? cap : u;
    }

    /// @notice PERMISSIONLESS. Advance `asset`'s glide. Exactly TWO things can
    ///         happen: an ELAPSED window is settled and the next move armed
    ///         (PL-3), or an in-flight move inside an OPEN window is pulled
    ///         back toward zero (PL-5). Nothing else — in particular a new
    ///         move can NEVER be armed mid-window, so windows are strictly
    ///         non-overlapping and at least `LTV_GLIDE_PERIOD_S` apart.
    ///         Idempotent, and writes ONLY when state actually changes — it
    ///         sits on the liquidation hot path via
    ///         `Cdp._refreshLtvFromCollateral`, where a no-op must stay cold.
    ///
    /// @dev    OWNER RULING 2026-09-22, in-window direction lock, verbatim:
    ///         "the LTV can move within the update window but it can't move
    ///         lower if it's moving down and it can't move higher if it's
    ///         moving up; it can pull back but it can't push harder in either
    ///         direction."
    ///
    ///         Permissionless because the alternative is worse: if only the
    ///         CDP could crank, an asset with no position activity would
    ///         freeze its line indefinitely and then move in one step the
    ///         moment someone touched it. Anyone may poke; nobody can steer.
    ///         The only thing a poke can do is move `currentMaxLTV` closer to
    ///         `targetMaxLTV`, at a rate the caller does not control.
    function pokeLtv(bytes32 asset) public {
        // [STEP PL-1: read the goal. Reverts `AssetNotRegistered` for an
        //              unknown asset, so a poke can never seed garbage.]
        uint256 target = targetMaxLTV(asset);
        LtvGlide storage g = _ltvGlide[asset];
        // [/STEP PL-1]

        // [STEP PL-2: seed. Only reachable for an asset registered before
        //              this mechanism existed — `_registerAsset` seeds.]
        if (!g.seeded) {
            _writeGlide(asset, g, uint128(target), int128(0), uint64(block.timestamp));
            g.seeded = true;
            return;
        }
        // [/STEP PL-2]

        // [STEP PL-3: window elapsed ⇒ SETTLE the committed move into
        //              `applied`, then open the next window. This is the only
        //              place `applied` ever moves, which is what bounds the
        //              durable line to 5 pp per period.]
        if (block.timestamp >= uint256(g.windowStart) + MembraneConstants.LTV_GLIDE_PERIOD_S) {
            uint128 settled = uint128(uint256(int256(uint256(g.applied)) + int256(g.committed)));
            _writeGlide(asset, g, settled, _clampMove(target, settled), uint64(block.timestamp));
            return;
        }
        // [/STEP PL-3]

        int128 cur = g.committed;

        // [STEP PL-4: window open, nothing in flight ⇒ NOTHING HAPPENS.
        //              A new move can only ever be armed by PL-3, i.e. once
        //              the open window has actually elapsed.
        //
        //              This branch used to open a FRESH window here and reset
        //              `windowStart` to now. That was a deviation from the
        //              ruling, found by the refuter: after a direction flip
        //              PL-5 sets `committed = 0`, so the very next poke landed
        //              here and armed the REVERSE move one second later —
        //              defeating exactly the "wait for the next window" the
        //              flip rule exists to impose. Removing the branch is what
        //              makes windows strictly non-overlapping and at least
        //              LTV_GLIDE_PERIOD_S apart, which in turn is what lets
        //              `applied` carry the 5 pp-per-period guarantee.
        //
        //              Two consequences, both accepted and tested: a freshly
        //              registered asset's FIRST move cannot arm until P after
        //              registration, and a stable asset whose target moves
        //              waits out the remainder of its current window (≤ P)
        //              before the move arms. Neither loses ground — the target
        //              is re-read at every poke, so the wait costs latency,
        //              never accuracy.]
        if (cur == 0) return;
        // [/STEP PL-4]

        // [STEP PL-5: window open with a move in flight ⇒ REVISE TOWARD ZERO
        //              ONLY. `committed` may shrink (a pull-back, which the
        //              view applies immediately) or hit 0 on a direction flip;
        //              it may never grow in magnitude, and the reverse move
        //              waits for the next window — PL-4 above is what makes
        //              that wait real. `windowStart` is NOT reset: a pull-back
        //              must not buy the asset a longer runway.]
        int128 desired = _clampMove(target, g.applied);
        int128 next;
        if (cur > 0) {
            next = desired < cur ? desired : cur; // min
            if (next < 0) next = 0; // flip ⇒ stop, do not reverse
        } else {
            next = desired > cur ? desired : cur; // max
            if (next > 0) next = 0; // flip ⇒ stop, do not reverse
        }
        if (next == cur) return; // idempotent: no storage write
        g.committed = next;
        emit LtvGlideUpdated(asset, g.applied, next, g.windowStart);
        // [/STEP PL-5]
    }

    /// @dev Single write point for the glide triple, so every mutation emits.
    function _writeGlide(bytes32 asset, LtvGlide storage g, uint128 applied_, int128 committed_, uint64 start_)
        private
    {
        g.applied = applied_;
        g.committed = committed_;
        g.windowStart = start_;
        emit LtvGlideUpdated(asset, applied_, committed_, start_);
    }

    /// @dev `clamp(target - applied, ±MAX_LTV_MOVE_PER_PERIOD)`. Both inputs
    ///      are ≤ `NO_DELAY_LTV_HARD_CAP` (96e16), so the subtraction and the
    ///      int128 narrowing are far inside range.
    function _clampMove(uint256 target, uint128 applied_) private pure returns (int128) {
        int256 gap = int256(target) - int256(uint256(applied_));
        int256 step = int256(MembraneConstants.MAX_LTV_MOVE_PER_PERIOD);
        if (gap > step) return int128(step);
        if (gap < -step) return int128(-step);
        return int128(gap);
    }

    /// @dev Seed the glide at registration so the asset's FIRST reading is its
    ///      `temp_ltv` and every later move — including the day-90 onboarding
    ///      expiry, the 1000-MBRN Disco floor cliff in either direction, and
    ///      an auction slash — has to ramp. Without this, `seeded == false`
    ///      would let the first poke adopt whatever the target had already
    ///      jumped to, which is the jump we are removing.
    function _seedGlide(bytes32 denom, uint256 tempLtv) private {
        LtvGlide storage g = _ltvGlide[denom];
        g.seeded = true;
        _writeGlide(denom, g, uint128(tempLtv), int128(0), uint64(block.timestamp));
    }

    // -----------------------------------------------------------------
    // Glide read surface (PORT-ONLY — lens / app)
    // -----------------------------------------------------------------

    /// @notice The raw glide state for `asset`.
    /// @dev    PORT-ONLY frontend/lens read surface — no Rust counterpart.
    function ltvGlideOf(bytes32 asset) external view returns (LtvGlide memory) {
        return _ltvGlide[asset];
    }

    /// @notice What `committed` WOULD become if {pokeLtv} were called now —
    ///         i.e. how much of a move the next crank can put in flight.
    ///         Zero means a poke would change nothing about the offset.
    /// @dev    PORT-ONLY read surface. Mirrors {pokeLtv}'s branch structure
    ///         exactly; if one changes, change both.
    function pendingLtvMove(bytes32 asset) external view returns (int128) {
        uint256 target = targetMaxLTV(asset);
        LtvGlide memory g = _ltvGlide[asset];
        if (!g.seeded) return int128(0);
        if (block.timestamp >= uint256(g.windowStart) + MembraneConstants.LTV_GLIDE_PERIOD_S) {
            uint128 settled = uint128(uint256(int256(uint256(g.applied)) + int256(g.committed)));
            return _clampMove(target, settled);
        }
        int128 cur = g.committed;
        // Mirrors PL-4: inside an open window with nothing in flight a poke
        // does nothing at all — the next move waits for the window to elapse.
        if (cur == 0) return int128(0);
        int128 desired = _clampMove(target, g.applied);
        if (cur > 0) {
            int128 next = desired < cur ? desired : cur;
            return next < 0 ? int128(0) : next;
        }
        int128 n = desired > cur ? desired : cur;
        return n > 0 ? int128(0) : n;
    }

    /// @notice The asset's liquidation-delay threshold band (fraction above
    ///         max LTV that still starts the 8h timer instead of liquidating
    ///         immediately). Governed per-asset in `AssetParams`.
    /// @dev    D1 fix (sensory run 2026-08-14): `Cdp` previously hardcoded
    ///         this to 0 in every position CAsset, leaving the registry value
    ///         inert and the entire timer subsystem unreachable. Positions
    ///         now inherit it here, alongside `currentMaxLTV`.
    function currentThresholdToDelay(bytes32 asset) public view returns (uint256) {
        if (!assetExists[asset]) revert AssetNotRegistered(asset);
        return assets[asset].max_threshold_to_delay;
    }

    /// @notice The asset's immutable LTV cap (the listing's risk parameter).
    function ltvCap(bytes32 asset) public view returns (uint256) {
        if (!assetExists[asset]) revert AssetNotRegistered(asset);
        return assets[asset].max_ltv_cap;
    }

    /// @notice Whether `asset` liquidates with NO delay window — derived: its
    ///         cap is above the default hard cap. Also the asset's position
    ///         class (see {requireSameCollateralClass}).
    function noDelay(bytes32 asset) public view returns (bool) {
        return _noDelay(ltvCap(asset));
    }

    /// @notice PORT-ONLY (owner-ruled 2026-09-17/19; SCI-A2). Reverts unless
    ///         `existing` and `added` share a delay class (both delayed or
    ///         both no-delay). Called by the CDP at the single site where a
    ///         NEW denom enters a position: a position holds delayed
    ///         collateral OR no-delay collateral, never both, so a no-delay
    ///         position's zero window is exact — "if you cancel delay it has
    ///         to be for the full position".
    /// @dev    The revert lives here (like {requireWithdrawAllowed}) to keep
    ///         the check off the over-EIP-170 CDP's bytecode. Caps are
    ///         immutable, so comparing against ANY one existing entry of the
    ///         position is sufficient by induction.
    function requireSameCollateralClass(bytes32 existing, bytes32 added) external view {
        if (noDelay(existing) != noDelay(added)) {
            revert MixedDelayClassCollateral(existing, added);
        }
    }

    // -----------------------------------------------------------------
    // §2 / §3 — Hard no-withdraw lock during onboarding window
    // -----------------------------------------------------------------

    function isAssetInOnboarding(bytes32 asset) public view returns (bool) {
        if (!assetExists[asset]) return false;
        return block.timestamp < assets[asset].onboarding_window_end;
    }

    // -----------------------------------------------------------------
    // REMEDIATION (P-20): expose a public view for whether `asset` is a
    // registered collateral. Consumed by Transmuter._requireValidCollateralAsset
    // so callers cannot mint ghost tranches or siphon revenue against
    // unknown asset IDs.
    //
    // Rust ref: contracts/transmuter/src/contract.rs:1652-1673
    //   `validate_collateral_denoms` queries the Collateral basket and
    //   ensures every (denom, junior) pair belongs to a registered asset.
    //   The Solidity port collapses the basket query into a direct
    //   `assetExists` read (Translation Rule 3 — `query_wasm_smart` →
    //   IPhaseD interface call).
    // -----------------------------------------------------------------
    function isValidCollateral(bytes32 asset) external view returns (bool) {
        // WHY: trivially `assetExists[asset]`. Zero-denom is never registered
        // (`_registerAsset` rejects `bytes32(0)`), so the natural zero-init
        // case returns false without an explicit guard.
        return assetExists[asset];
    }

    /// @notice Reverts if `asset` is in its onboarding window. Withdrawal-
    ///         bearing organs call this before processing exits.
    function requireWithdrawAllowed(bytes32 asset) external view {
        if (!assetExists[asset]) revert AssetNotRegistered(asset);
        AssetParams memory p = assets[asset];
        if (block.timestamp < p.onboarding_window_end) {
            revert AssetInOnboardingWindow(asset, p.onboarding_window_end);
        }
    }

    // -----------------------------------------------------------------
    // §4 — Borrow cap during onboarding window
    // -----------------------------------------------------------------

    /// @notice Reverts if borrowing `requestedAmount` against `asset` would
    ///         exceed `lentIntoTranche` while `asset` is in its onboarding
    ///         window. Outside the window the cap is lifted.
    function requireBorrowAllowed(
        bytes32 asset,
        uint256 totalBorrowedSoFar,
        uint256 requestedAmount,
        uint256 lentIntoTranche
    ) external view {
        if (!assetExists[asset]) revert AssetNotRegistered(asset);
        AssetParams memory p = assets[asset];
        if (block.timestamp >= p.onboarding_window_end) return; // no cap post-window
        uint256 totalAfter = totalBorrowedSoFar + requestedAmount;
        if (totalAfter > lentIntoTranche) {
            revert BorrowExceedsTrancheCap(asset, totalAfter, lentIntoTranche);
        }
    }

    // -----------------------------------------------------------------
    // Per-position custody clone factory + free-list (Phase B)
    // -----------------------------------------------------------------

    /// @notice Attached-mode gate: only the wired CDP may acquire/release clones.
    modifier onlyCustodyCdp() {
        if (msg.sender != custodyCdp) revert NotCustodyCdp();
        _;
    }

    /// @notice One-shot genesis wiring of the custody clone factory. Records the
    ///         CDP allowed to acquire/release clones and the EIP-1167
    ///         implementation to mint.
    /// @dev    CREATE-ONCE: reverts `CustodyAlreadyWired` if either slot is
    ///         already set, mirroring the set-once discipline used elsewhere in
    ///         the system — the CDP and the clone implementation can never be
    ///         silently repointed. Repointing would be a live-funds hazard: the
    ///         free-list holds clones initialized to the OLD CDP, and
    ///         {acquireClone}'s `cdp()` check would silently discard all of them
    ///         while a hostile new `custodyCdp` could call {releaseClone}.
    ///
    ///         Owner-only, and necessarily POST-DEPLOY: the CDP does not exist
    ///         yet at Collateral construction (the CDP takes Collateral's
    ///         address as a constructor arg), so this cannot fold into the
    ///         constructor.
    function wireCustody(address cdp_, address impl_) external onlyOwner {
        if (custodyCdp != address(0) || custodyImpl != address(0)) revert CustodyAlreadyWired();
        if (cdp_ == address(0) || impl_ == address(0)) revert InvalidParams();
        custodyCdp = cdp_;
        custodyImpl = impl_;
        emit CustodyWired(cdp_, impl_);
    }

    /// @notice Hand the CDP a custody clone for `positionId`. Pops a recyclable
    ///         clone off the free-list when one is available AND passes every
    ///         safety check; otherwise deploys a fresh EIP-1167 clone.
    /// @dev    A failed check on a popped clone SKIPS it and tries the next
    ///         (ultimately falling through to a fresh deploy) rather than
    ///         reverting — a single poisoned free-list entry must never be able
    ///         to brick every user's deposit. The popped candidate is discarded
    ///         either way, so a bad entry cannot be retried forever.
    ///
    ///         The four checks and the failure each one prevents:
    ///           - non-zero: a zero entry would hand back address(0), which the
    ///             CDP would record as "not isolated" while believing it is;
    ///           - `!detached()`: a detached clone's funds belong to an auction
    ///             winner — re-issuing it would give a new position an address
    ///             someone else can drain, and the CDP could no longer move it;
    ///           - `cdp() == custodyCdp`: a clone initialized to a different CDP
    ///             would reject every `onlyCdp` call, bricking the position;
    ///           - `isEmpty()`: residual dust would become the next position's
    ///             phantom collateral — a cross-position fund leak.
    ///
    ///         `onlyCustodyCdp`.
    function acquireClone(uint256 positionId) external onlyCustodyCdp returns (address clone) {
        if (custodyImpl == address(0)) revert CustodyNotWired();
        uint256 scanned = 0;
        while (_custodyFreeList.length > 0 && scanned < MAX_FREE_LIST_SCAN) {
            ++scanned;
            address candidate = _custodyFreeList[_custodyFreeList.length - 1];
            _custodyFreeList.pop();
            if (candidate == address(0)) continue;
            if (IPositionCustody(candidate).detached()) continue;
            if (IPositionCustody(candidate).cdp() != custodyCdp) continue;
            if (!IPositionCustody(candidate).isEmpty()) continue;
            emit CustodyCloneAcquired(positionId, candidate, true);
            return candidate;
        }
        clone = Clones.clone(custodyImpl);
        IPositionCustody(clone).initialize(custodyCdp);
        emit CustodyCloneAcquired(positionId, clone, false);
    }

    /// @notice Return a drained clone to the recyclable free-list. The CDP calls
    ///         this after a position closes or demotes below the custody floor.
    /// @dev    A DETACHED clone (handed to an auction winner) is NEVER released
    ///         here — the CDP's blacklist paths `detach()` + `delete custodyOf`
    ///         instead. {acquireClone}'s `detached()` re-check enforces that
    ///         defensively in case a future caller gets it wrong.
    ///
    ///         Deliberately does NOT verify emptiness: the CDP drains via
    ///         `PositionCustody.sweepTo`, which already asserts the clone is
    ///         physically empty, and re-checking here would only move the revert
    ///         earlier at the cost of duplicating the loop. Emptiness IS
    ///         re-checked at acquire time, which is the moment it matters.
    ///         `onlyCustodyCdp`.
    function releaseClone(uint256 positionId, address clone) external onlyCustodyCdp {
        if (clone == address(0)) revert InvalidParams();
        _custodyFreeList.push(clone);
        emit CustodyCloneReleased(positionId, clone);
    }

    /// @notice Number of drained, recyclable clones currently on the free-list.
    function custodyFreeListLength() external view returns (uint256) {
        return _custodyFreeList.length;
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setDiscoOracle` /
    ///         `setLtvDiscoContract` setters.
    /// @dev    Args alphabetical. Both OPTIONAL — `address(0)` disables
    ///         the corresponding integration (autonomous onboarding skipped
    ///         when LtvDisco is zero; discount oracle skipped when oracle
    ///         is zero).
    function initialize(address discoOracle_, address ltvDiscoContract_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        address prevOracle = address(discoOracle);
        discoOracle = IDiscoOracle(discoOracle_);
        emit DiscoOracleUpdated(prevOracle, discoOracle_);

        emit LtvDiscoContractUpdated(ltvDiscoContract, ltvDiscoContract_);
        ltvDiscoContract = ltvDiscoContract_;

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory) internal pure override {
        // No timelocked config fields on Collateral — onboarding_window_end
        // and temp_ltv are immutable; oracle/enabled change via direct admin.
        revert UnknownConfigField(fieldId);
    }
}
