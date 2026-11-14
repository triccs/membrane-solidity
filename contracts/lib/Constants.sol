// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  MembraneConstants
/// @notice Code-immutable hard caps and time-period floors used across the
///         Membrane protocol port. These mirror the `pure val` declarations
///         in `specs/quint/lib/access_control.qnt` (which the Quint random
///         fuzz, Apalache symbolic, and Halmos symbolic stacks all assume
///         to be code-level constants).
/// @dev    Source of truth: `quint/lib/access_control.qnt:51-80`.
///         Every dangerous admin action in `CAPITAL_LOSS_SURFACE.md`
///         tagged `Mit_HardCap` validates against ONE of these constants.
///         Values are in DECIMAL_FRACTIONAL units (1e18 = 100%) for
///         percentages, seconds for durations.
library MembraneConstants {
    // -----------------------------------------------------------------
    // Hard caps — admin can never push the corresponding param above
    // (or below) these. Validated at every config-write callsite.
    // -----------------------------------------------------------------

    /// @notice 90% — collateral max-LTV ceiling.
    /// @dev    `quint/lib/access_control.qnt:51` MAX_LTV_HARD_CAP.
    uint256 internal constant MAX_LTV_HARD_CAP = 9e17;

    /// @notice 3pp — fixed gap between an asset's max (liquidation) LTV and
    ///         its borrow LTV: `max_borrow_LTV = max_LTV - BORROW_LTV_GAP`.
    ///         The gap is the partial-liquidation restore hysteresis; sized by
    ///         the 2026-08-12 liquidation-parameter study (owner-ruled 3%).
    ///         PORT-ONLY: Rust keeps the two fields equal; no Rust analogue.
    uint256 internal constant BORROW_LTV_GAP = 3e16;

    /// @notice 5% — Transmuter usage-fee ceiling (per swap).
    /// @dev    `quint/lib/access_control.qnt:52` MAX_USAGE_FEE.
    uint256 internal constant MAX_USAGE_FEE = 5e16;

    /// @notice 50% — RevenueDistributor split-component ceiling
    ///         (no single recipient may take more than half of revenue).
    /// @dev    `quint/lib/access_control.qnt:53` MAX_REVDIST_PERCENTAGE.
    uint256 internal constant MAX_REVDIST_PERCENTAGE = 5e17;

    /// @notice 100% — management-fee ceiling (Quint baseline was 25%).
    /// @dev    Quint reference: `quint/lib/access_control.qnt:54`
    ///         MAX_MAX_MGT_FEE. Retained as the validation bound for the
    ///         now-INERT `maxManagementFee` / `max_management_fee` config
    ///         fields on LtvDisco / Transmuter: the per-user manager-fee
    ///         machinery those fields once capped is DELETED
    ///         (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 —
    ///         management moved to wrapper-vault families). The constant and
    ///         the config fields survive so the config schema and its
    ///         floor/ceiling validation stay stable.
    uint256 internal constant MAX_MAX_MGT_FEE = 1e18;

    /// @notice 10% — CDP liquidation-fee ceiling.
    /// @dev    `quint/lib/access_control.qnt:55` MAX_LIQ_FEE.
    uint256 internal constant MAX_LIQ_FEE = 1e17;

    /// @notice 100%/yr — CDP base interest rate ceiling.
    /// @dev    `quint/lib/access_control.qnt:66` MAX_INTEREST_RATE_BPS.
    ///         Amendment 5 (2026-04-30) raised the ceiling from prior versions.
    uint256 internal constant MAX_INTEREST_RATE_BPS = 1e18;

    /// @notice 100%/yr — comparative-rate ceiling for cross-asset spread accruals.
    /// @dev    `quint/lib/access_control.qnt:67` MAX_COMPARATIVE_RATE.
    uint256 internal constant MAX_COMPARATIVE_RATE = 1e18;

    /// @notice 5% — affiliate-fee ceiling.
    /// @dev    `quint/lib/access_control.qnt:69` MAX_AFFILIATE_FEE.
    uint256 internal constant MAX_AFFILIATE_FEE = 5e16;

    /// @notice 10% per oracle update — price-deviation ceiling.
    /// @dev    `quint/lib/access_control.qnt:74` MAX_PRICE_DEVIATION_PCT.
    uint256 internal constant MAX_PRICE_DEVIATION_PCT = 1e17;

    /// @notice 10%/day — static borrow flow limit (Amendment 5).
    /// @dev    `quint/lib/access_control.qnt:79` MAX_DAILY_BORROW_PCT.
    uint256 internal constant MAX_DAILY_BORROW_PCT = 1e17;

    /// @notice `type(uint128).max` (≈3.4e38) — OVERFLOW-SANITY bound on any CDP
    ///         supply cap written through the HP-41 `setVotedSupplyCap` seam.
    ///         PORT-ONLY (N4): no Rust analogue — deployment-vault honey-pot
    ///         redesign, docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41.
    ///
    ///         THIS IS NOT A RISK PARAMETER. It exists only to keep a garbage /
    ///         overflowing value out of the cap slot and to keep downstream cap
    ///         arithmetic inside 256 bits; it must NEVER bind economically.
    ///         Supply-cap RISK is bounded by two live mechanisms instead:
    ///         (1) the continuous SYMMETRIC glide on every cap move
    ///             (`DiscoCapVoting.MAX_CAP_MOVE_PER_PERIOD_WAD` per
    ///             `GLIDE_PERIOD_S`, in both directions — nothing can jump), and
    ///         (2) the deposit-weighted vote itself — the voters ARE the
    ///             loss-bearers (LtvDisco backing capital eats the losses).
    ///
    ///         OWNER RULING 2026-07-25 ("drop the ceiling"): the previous value
    ///         1e30 was an economic ceiling — only ≈1e12 whole units of an
    ///         18-decimal asset — and this system has NO governance, so an
    ///         immutable ceiling is a wall nobody can ever move. A protocol that
    ///         outgrew 1e30 would have been permanently capped by a constant.
    ///         The bound was therefore raised to a place that can only ever be
    ///         hit by a bug: `type(uint128).max`.
    uint256 internal constant SUPPLY_CAP_SANITY_BOUND = type(uint128).max;

    // -----------------------------------------------------------------
    // Time-period floors — config fields validate `>= MIN_*`.
    // -----------------------------------------------------------------

    /// @notice 7 days — switching-period floor (Transmuter, Disco).
    /// @dev    `quint/lib/access_control.qnt:70` MIN_SWITCHING_PERIOD_S.
    uint256 internal constant MIN_SWITCHING_PERIOD_S = 7 days;

    /// @notice 7 days — Disco unstaking-cooldown floor.
    /// @dev    `quint/lib/access_control.qnt:71` MIN_UNSTAKING_PERIOD_S.
    uint256 internal constant MIN_UNSTAKING_PERIOD_S = 7 days;

    /// @notice 7 days — Staking unbonding-period floor.
    /// @dev    `quint/lib/access_control.qnt:72` MIN_UNBONDING_PERIOD_S.
    uint256 internal constant MIN_UNBONDING_PERIOD_S = 7 days;

    /// @notice 1 hour — oracle staleness ceiling (Chainlink + Uniswap V3 TWAP).
    /// @dev    `quint/lib/access_control.qnt:73` MAX_ORACLE_STALENESS_S.
    uint256 internal constant MAX_ORACLE_STALENESS_S = 1 hours;

    /// @notice 24 hours — daily-borrow window length.
    /// @dev    `quint/lib/access_control.qnt:80` DAILY_WINDOW_S.
    uint256 internal constant DAILY_WINDOW_S = 1 days;

    /// @notice 1 day — RevenueDistributor batched-distribution window.
    /// @dev    REMEDIATION (Phase O Stream 3.D — `setRevenueDispersalWindow`
    ///         deletion): the runtime setter let governance retune the
    ///         distribute() throttle out-of-band. Pinning the window as a
    ///         protocol constant removes the surface. 7 days amortises the
    ///         per-block fragmentation loss and batches revenue into weekly
    ///         distributions (also the cadence at which open bad-debt holes
    ///         are recapitalized — see BAD_DEBT_WATERFALL.md global recap).
    uint64 internal constant REVENUE_DISPERSAL_WINDOW_S = 7 days;

    // -----------------------------------------------------------------
    // Recommended defaults — used by AccessControl.sol's timelocked
    // ConfigChangeRequest builder. NOT hard caps; callers can choose
    // any value above the corresponding MIN_* floor.
    // -----------------------------------------------------------------

    /// @notice 14 days — recommended switching-period default per spec.
    /// @dev    `quint/organs/transmuter.qnt:104` switching_period default.
    uint256 internal constant DEFAULT_TIMELOCK_REQUEST_S = 14 days;

    /// @notice 2 days — recommended timelock execution-window default.
    /// @dev    `quint/organs/transmuter.qnt:105` switching_execution_window default.
    uint256 internal constant DEFAULT_TIMELOCK_EXECUTE_S = 2 days;

    // -----------------------------------------------------------------
    // Decimal scale (mirrored from MembraneMath for callers that pull
    // only Constants.sol; identical 1e18 fixed-point semantics).
    // -----------------------------------------------------------------

    /// @notice 1e18 — fixed-point scale matching DECIMAL_FRACTIONAL.
    uint256 internal constant DECIMAL_FRACTIONAL = 1e18;

    // -----------------------------------------------------------------
    // Stream 1 / Phase O — Permissionless V3-pool oracle onboarding
    // (REMEDIATION: see specs/AUTONOMOUS_COLLATERAL.md §7-8 +
    //  specs/quint/solidity_lift/onboarding_oracle_voting.qnt).
    // -----------------------------------------------------------------

    /// @notice 40% — cap on the Disco-derived starting LTV stamped on a
    ///         newly bootstrapped asset (`temp_ltv` in
    ///         AUTONOMOUS_COLLATERAL §7). The starting LTV is derived from
    ///         TVL × volInverse relative-to-peers; this hard cap ensures
    ///         no bootstrap LTV exceeds 40% irrespective of the relative
    ///         score, because the asset has no Disco coverage yet.
    /// @dev    Pinned per the Phase O directive. Cannot be raised by
    ///         governance — `_registerAsset` validates against this AND
    ///         the global `MAX_LTV_HARD_CAP`.
    uint256 internal constant MAX_STARTING_LTV = 4e17;

    /// @notice 1,000 MBRN (raw 18-dec) — the minimum trusted Disco backing
    ///         supply below which `LtvDisco.queryAverageLTV` returns 0 so
    ///         `Collateral.currentMaxLTV` falls back to the conservative
    ///         `temp_ltv` instead of believing an asset has real Disco
    ///         coverage. Kills the LTV-M-03 / LTVP-M-09 dust-saturation
    ///         attack: a fresh (unslashed) pool reports `assetTotalMbrn /
    ///         assetTotalVT == 1e18`, which the read caps at
    ///         `MAX_LTV_HARD_CAP` (90%), so a 1-wei MBRN deposit would
    ///         otherwise peg a post-window asset to 90% LTV.
    /// @dev    This is a HARD floor — `queryAverageLTV` uses
    ///         `max(assetLtvSupplyFloor[asset], MIN_DISCO_LTV_SUPPLY)`. It is
    ///         load-bearing precisely BECAUSE the per-asset
    ///         `assetLtvSupplyFloor` setter is `onlyOwner` and the owner
    ///         renounces post-launch: a config-only floor would rot to 0 and
    ///         be unfixable. A code constant cannot.
    ///         WHY 1,000: the deposited MBRN is itself first-loss slashable
    ///         backing for the asset's bad debt, so requiring a 1,000-MBRN
    ///         pool makes pegging an asset's LTV a real, non-dust capital
    ///         commitment (~21 orders of magnitude above the 1-wei attack)
    ///         rather than free griefing. Being below the floor only forces
    ///         the SAFE `temp_ltv` fallback, so over-setting is fail-safe;
    ///         per-asset `assetLtvSupplyFloor` can raise it further to
    ///         risk-match a high-supply-cap asset once MBRN price is known.
    uint256 internal constant MIN_DISCO_LTV_SUPPLY = 1000e18;

    // -----------------------------------------------------------------
    // Disco LTV slots (Q83 / defect R57 — port of the Rust slot ladder,
    // membrane-core `contracts/ltv_disco/src/execute.rs:211-287`).
    // Memo: docs/Q83-DISCO-LTV-SLOTS-DESIGN.md.
    // -----------------------------------------------------------------

    /// @notice 1 percentage point — the width of one Disco LTV slot. A
    ///         deposit's `slot` is its LTV vote in whole percent (Rust
    ///         `slot: u8`, `packages/membrane/src/ltv_disco.rs:516-521`), so
    ///         the slot's LTV in WAD is `slot * DISCO_SLOT_STEP`.
    uint256 internal constant DISCO_SLOT_STEP = 1e16;

    /// @notice Highest Disco LTV slot = `MAX_LTV_HARD_CAP / DISCO_SLOT_STEP`
    ///         (90). A slot is an index into a `uint256` bitmap, so this must
    ///         stay below 256.
    uint256 internal constant MAX_DISCO_SLOT = 90;

    /// @notice 5 percentage points (ABSOLUTE) — the most the Disco LTV reading
    ///         may move per `LTV_GLIDE_PERIOD_S`, in either direction.
    /// @dev    Same value and name as the owner-ruled Collateral LTV glide on
    ///         `master` (OWNER RULING 2026-09-22, "It should be a 5% change
    ///         cap"). That glide is NOT on this line, so the Disco reading
    ///         carries the bound itself; see the memo §7.
    uint256 internal constant MAX_LTV_MOVE_PER_PERIOD = 5e16;

    /// @notice 14 days — the period over which one `MAX_LTV_MOVE_PER_PERIOD`
    ///         is delivered, linearly (same value and name as on `master`).
    uint256 internal constant LTV_GLIDE_PERIOD_S = 14 days;

    // -----------------------------------------------------------------
    // Founder vest + revenue share (PORT-ONLY: no Rust analogue).
    // MBRN has no hard max supply (the debt auction may mint past the
    // soft cap), so the founder allocation is supply-PROPORTIONAL, not
    // a fixed amount. See `quint/organs/vesting.qnt` founder actions and
    // `specs/verbose/03-auxiliary-economic.md` §3.7.
    // -----------------------------------------------------------------

    /// @notice 9% — founder vest ratio. At full vest the founder may have
    ///         minted at most 9% of the NON-FOUNDER supply basis
    ///         (totalSupply − founderMinted), ≈ 8.26% of total supply at
    ///         the fixed point. Pinned as a protocol constant: governance
    ///         cannot retune the founder entitlement.
    uint256 internal constant FOUNDER_VEST_RATIO = 9e16;

    /// @notice 1% — founder revenue skim, taken off the top of each
    ///         RevenueDistributor distribution until `founderRevenueExpiry`.
    uint256 internal constant FOUNDER_REVENUE_RATIO = 1e16;

    /// @notice 4 years (4 × 365 days = 126_144_000 s) — founder vest
    ///         duration AND the lifetime of the revenue skim. Matches the
    ///         365-day year used by SECONDS_PER_YEAR conventions elsewhere.
    uint64 internal constant FOUNDER_VEST_DURATION_S = 1460 days;
}
