// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "./Math.sol";
import {MembraneConstants} from "./Constants.sol";
import {CdpFixedRate} from "./CdpFixedRate.sol";

/// @title  CdpInternal
/// @notice Helper library for `Cdp.sol`. Carries the pure / structural helpers
///         from `specs/quint/organs/cdp.qnt` (`merge_fund`, `find_casset_cfg`,
///         `replace_position`, `update_position_for_increase`, `insolvent`, …)
///         out of the main contract so the parser stack stays comfortable
///         while `via_ir = true` is on.
/// @dev    Every helper here is `internal pure` (or `internal view`) — the
///         library is intended to be `using CdpInternal for ...` from
///         `Cdp.sol` and inlined.
///
///         Quint line references in NatSpec point at
///         `specs/quint/organs/cdp.qnt`. Cross-organ references that use
///         BAD_DEBT_WATERFALL.md notation cite the section number explicitly.
///
///         PORT REMEDIATION (May 2026):
///         - All price-taking helpers (`insolvent`, `collateralValue`,
///           `avgMaxLTV`) accept a `prices[]` array that mirrors the
///           in-order `collateral_assets[i]` denoms. The CDP contract owns
///           the oracle and pre-resolves the prices via `_resolvePrices`
///           BEFORE calling these helpers (audit Class B). The previous
///           caller-supplied `(bytes32[], uint256[])` form was removed
///           because it let attackers feed arbitrary prices into
///           `liquidate()` / `increaseDebt()` / `withdraw()`.
library CdpInternal {
    // -----------------------------------------------------------------
    // Types — mirror of the Quint shapes (cdp.qnt:45-156). The Solidity
    // port keeps the storage layout in `Cdp.sol`; these are reusable
    // value structs the helper library threads in / out.
    // -----------------------------------------------------------------

    /// @notice Mirrors `CAsset` from cdp.qnt:45-54.
    struct CAsset {
        bytes32 asset_denom;
        uint256 asset_amount;
        uint256 max_borrow_LTV;
        uint256 max_LTV;
        uint256 rate_index;
        uint256 peg_rate_index;
        uint256 max_threshold_to_delay;
    }

    /// @notice Mirrors `RateSegment` from cdp.qnt:63-66.
    /// @dev    `rate` is the snapshot of the per-position borrow rate at
    ///         segment-creation time (DECIMAL_FRACTIONAL units per year).
    ///         Used by `Rates` accrual to compute the interest added to
    ///         `pending_interest`.
    ///
    ///         `fixedRate.end.endTime == 0` is the variable-segment
    ///         sentinel (matches Rust `Option<FixedRate>` ⇒ `None`). When
    ///         the segment is fixed, `fixedRate.rate` overrides the
    ///         variable-path `rate` field during accrual (rates.rs:856-879).
    struct RateSegment {
        uint256 amount;
        uint256 rate;
        CdpFixedRate.FixedRate fixedRate;
    }

    /// @notice Mirrors `Position` from cdp.qnt:73-82. `deployed_to` and
    ///         `vol_window_initial_debt` are tracked in `Cdp.sol` via
    ///         shadow maps (gas-optimal Solidity layout).
    struct Position {
        uint256 position_id;
        CAsset[] collateral_assets;
        RateSegment[] rate_segments;
        RateSegment[] peg_rate_segments;
        uint256 pending_interest;
        uint256 total_interest_accrued;
    }

    /// @notice Mirrors `(denom, amount)` tuple used by deposit/withdraw funds.
    struct Fund {
        bytes32 denom;
        uint256 amount;
    }

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error PositionNotFound(uint256 positionId);
    error AssetNotInBasket(bytes32 denom);

    // -----------------------------------------------------------------
    // Saturating subtraction (matches Quint `sat_sub`)
    // -----------------------------------------------------------------

    /// @notice Saturating subtract — returns `max(a - b, 0)`. Mirrors Quint
    ///         `sat_sub` from `lib/money.qnt`. Used by `subtract_fund` and
    ///         `update_position_for_repay`.
    function satSub(uint256 a, uint256 b) internal pure returns (uint256) {
        unchecked {
            return a > b ? a - b : 0;
        }
    }

    // -----------------------------------------------------------------
    // find_casset_idx — cdp.qnt:270-277
    // -----------------------------------------------------------------

    /// @notice Index of `denom` in `coll`, or `type(uint256).max` if absent.
    function findCassetIdx(CAsset[] memory coll, bytes32 denom) internal pure returns (uint256) {
        uint256 n = coll.length;
        for (uint256 i = 0; i < n; ++i) {
            if (coll[i].asset_denom == denom) return i;
        }
        return type(uint256).max;
    }

    // -----------------------------------------------------------------
    // merge_fund — cdp.qnt:291-317
    // -----------------------------------------------------------------

    /// @notice Merge `(denom, amount)` into `coll`. If `denom` is already
    ///         present, increment its amount; otherwise append a fresh entry
    ///         using `cfg` (looked up by caller via `findCassetCfg`).
    /// @dev    `cfg` carries the registered max_LTV / max_borrow_LTV; these
    ///         travel with the position because Quint stores them per
    ///         position (CAsset is the per-position record).
    function mergeFund(CAsset[] memory coll, Fund memory fund, CAsset memory cfg)
        internal
        pure
        returns (CAsset[] memory next)
    {
        uint256 idx = findCassetIdx(coll, fund.denom);
        if (idx != type(uint256).max) {
            // In-place increment; copy and overwrite the matching slot.
            next = new CAsset[](coll.length);
            for (uint256 i = 0; i < coll.length; ++i) {
                next[i] = coll[i];
                if (i == idx) next[i].asset_amount = coll[i].asset_amount + fund.amount;
            }
            return next;
        }
        // Append.
        next = new CAsset[](coll.length + 1);
        for (uint256 i = 0; i < coll.length; ++i) {
            next[i] = coll[i];
        }
        CAsset memory entry = cfg;
        entry.asset_denom = fund.denom;
        entry.asset_amount = fund.amount;
        next[coll.length] = entry;
    }

    /// @notice Apply `mergeFund` to a list of funds in order.
    ///         Mirrors `merge_all_funds` from cdp.qnt:319-322.
    function mergeAllFunds(CAsset[] memory coll, Fund[] memory funds, CAsset[] memory basketAssets)
        internal
        pure
        returns (CAsset[] memory)
    {
        CAsset[] memory acc = coll;
        for (uint256 i = 0; i < funds.length; ++i) {
            CAsset memory cfg = findCassetCfg(basketAssets, funds[i].denom);
            acc = mergeFund(acc, funds[i], cfg);
        }
        return acc;
    }

    // -----------------------------------------------------------------
    // find_casset_cfg — cdp.qnt:263-268
    // -----------------------------------------------------------------

    /// @notice Look up the registered cAsset config for `denom`. Reverts if
    ///         the asset is not in the basket — Quint returns `None` and the
    ///         caller defaults to a fresh empty record; the Solidity port
    ///         tightens this to a hard revert because every callsite checks
    ///         `assetExists` first.
    function findCassetCfg(CAsset[] memory basketAssets, bytes32 denom)
        internal
        pure
        returns (CAsset memory cfg)
    {
        for (uint256 i = 0; i < basketAssets.length; ++i) {
            if (basketAssets[i].asset_denom == denom) {
                return basketAssets[i];
            }
        }
        revert AssetNotInBasket(denom);
    }

    // -----------------------------------------------------------------
    // subtract_fund — cdp.qnt:328-340
    // -----------------------------------------------------------------

    /// @notice Saturating subtract `(denom, amount)` from the matching slot
    ///         in `coll`. If the asset is absent, returns `coll` unchanged
    ///         (matches Quint's no-op-on-missing semantic; callers gate this
    ///         with `fundsAvailable` for the strict check).
    function subtractFund(CAsset[] memory coll, Fund memory fund) internal pure returns (CAsset[] memory next) {
        uint256 idx = findCassetIdx(coll, fund.denom);
        if (idx == type(uint256).max) {
            return coll;
        }
        next = new CAsset[](coll.length);
        for (uint256 i = 0; i < coll.length; ++i) {
            next[i] = coll[i];
            if (i == idx) {
                next[i].asset_amount = satSub(coll[i].asset_amount, fund.amount);
            }
        }
    }

    /// @notice Apply `subtractFund` for each entry in `funds`.
    function subtractAllFunds(CAsset[] memory coll, Fund[] memory funds) internal pure returns (CAsset[] memory) {
        CAsset[] memory acc = coll;
        for (uint256 i = 0; i < funds.length; ++i) {
            acc = subtractFund(acc, funds[i]);
        }
        return acc;
    }

    // -----------------------------------------------------------------
    // funds_available — cdp.qnt:347-352
    // -----------------------------------------------------------------

    /// @notice True iff every requested withdraw amount fits the position.
    ///         Caller asserts this BEFORE calling `subtractAllFunds` — the
    ///         Quint spec uses saturating subtraction inside subtraction
    ///         and a separate `funds_available` precondition; we preserve
    ///         that contract.
    function fundsAvailable(CAsset[] memory coll, Fund[] memory funds) internal pure returns (bool) {
        for (uint256 i = 0; i < funds.length; ++i) {
            uint256 idx = findCassetIdx(coll, funds[i].denom);
            if (idx == type(uint256).max) return false;
            if (coll[idx].asset_amount < funds[i].amount) return false;
        }
        return true;
    }

    // -----------------------------------------------------------------
    // total_position_debt — cdp.qnt:385-388
    // -----------------------------------------------------------------

    /// @notice Sum of (rate_segments + peg_rate_segments + pending_interest).
    function totalPositionDebt(Position memory p) internal pure returns (uint256 total) {
        for (uint256 i = 0; i < p.rate_segments.length; ++i) {
            total += p.rate_segments[i].amount;
        }
        for (uint256 i = 0; i < p.peg_rate_segments.length; ++i) {
            total += p.peg_rate_segments[i].amount;
        }
        total += p.pending_interest;
    }

    // -----------------------------------------------------------------
    // duplicate_asset_check — Rust contract.rs:176 (parity M-5 remediation)
    // -----------------------------------------------------------------

    /// @notice Reverts if `funds` contains the same denom twice. Mirrors
    ///         Rust `duplicate_asset_check(assets)?` in `contract.rs:176`
    ///         (deposit) and `contract.rs:176` (withdraw). Without this,
    ///         a withdraw of `[(WBTC, 5), (WBTC, 5)]` could double-debit
    ///         the rate-assurance map without surfacing as an error.
    function assertNoDuplicateFunds(Fund[] memory funds) internal pure {
        for (uint256 i = 0; i < funds.length; ++i) {
            for (uint256 j = i + 1; j < funds.length; ++j) {
                if (funds[i].denom == funds[j].denom) {
                    revert AssetNotInBasket(funds[i].denom);
                }
            }
        }
    }

    // -----------------------------------------------------------------
    // collateral_value — cdp.qnt:390-395
    //
    // PORT NOTE: prices are now pre-resolved by the CDP contract via its
    // oracle (`Oracle.getPrice`). The previous `(bytes32[], uint256[])`
    // form was removed (audit Class B). The `prices[]` array is now
    // parallel to `p.collateral_assets` — i.e. `prices[i]` is the price
    // for `p.collateral_assets[i].asset_denom` in DECIMAL_FRACTIONAL.
    // -----------------------------------------------------------------

    /// @notice Sum of `price * amount` across the position's collateral
    ///         entries. `prices[i]` is in DECIMAL_FRACTIONAL units
    ///         (1e18 == $1) and must be in `collateral_assets[i]` order.
    function collateralValue(Position memory p, uint256[] memory prices)
        internal
        pure
        returns (uint256 total)
    {
        // PORT NOTE: prices[] is index-parallel to collateral_assets[],
        // resolved up-front by Cdp._resolvePrices(p) using the trusted Oracle.
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            uint256 px = i < prices.length ? prices[i] : 0;
            total += MembraneMath.mulRatio(px, p.collateral_assets[i].asset_amount, MembraneConstants.DECIMAL_FRACTIONAL);
        }
    }

    // -----------------------------------------------------------------
    // avg_max_ltv — cdp.qnt:397-405
    // -----------------------------------------------------------------

    /// @notice Value-weighted average of per-asset max_LTV across the
    ///         position's collateral. Returns 0 if collateral_value == 0
    ///         (matches Quint's `if cv == 0 then 0 else …`).
    function avgMaxLTV(Position memory p, uint256[] memory prices)
        internal
        pure
        returns (uint256)
    {
        uint256 cv = collateralValue(p, prices);
        if (cv == 0) return 0;
        uint256 weighted = 0;
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            uint256 px = i < prices.length ? prices[i] : 0;
            uint256 assetV =
                MembraneMath.mulRatio(px, p.collateral_assets[i].asset_amount, MembraneConstants.DECIMAL_FRACTIONAL);
            weighted += MembraneMath.mulRatio(p.collateral_assets[i].max_LTV, assetV, cv);
        }
        return weighted;
    }

    // -----------------------------------------------------------------
    // insolvent — cdp.qnt:407-412
    // -----------------------------------------------------------------

    /// @notice True iff `debt / collateral_value > avg_max_ltv`. Mirrors
    ///         Quint `insolvent`. Used as the post-condition of `IncreaseDebt`
    ///         (`!insolvent`) and the pre-condition of `Liquidate` (`insolvent`).
    function insolvent(Position memory p, uint256[] memory prices) internal pure returns (bool) {
        uint256 cv = collateralValue(p, prices);
        uint256 debt = totalPositionDebt(p);
        if (cv == 0) return debt > 0;
        // ratio = debt / cv (DECIMAL_FRACTIONAL units)
        uint256 ratio = MembraneMath.mulRatio(debt, MembraneConstants.DECIMAL_FRACTIONAL, cv);
        return ratio > avgMaxLTV(p, prices);
    }

    // -----------------------------------------------------------------
    // capped_caller_fee — cdp.qnt:418-421 + Math.liqFeeCap
    // -----------------------------------------------------------------

    /// @notice Returns the post-cap caller fee per `Math.liqFeeCap` (Lean
    ///         theorem `LiqFeeCap.liq_fee_cap_safe`). Wrapping ensures CDP
    ///         imports this single helper rather than duplicating the call.
    function cappedCallerFee(uint256 callerFee, uint256 protoFee, uint256 repayValue, uint256 collateralValue_)
        internal
        pure
        returns (uint256)
    {
        (uint256 capped,) = MembraneMath.liqFeeCap(callerFee, protoFee, repayValue, collateralValue_);
        return capped;
    }

    // =================================================================
    // ===                Rate engine — Class D port                  ==
    // =================================================================
    //
    // Port of /Users/EBmic/membrane-core/contracts/cdp/src/rates.rs.
    //
    // REMEDIATION (Major-C-1) — the per-asset destination-rate path is
    // LIVE: `insuranceRatio` + `lendingPoolComparativeRate` +
    // `discoComparativeRate` + `averageInducedRate` compose the
    // §4 averaged induction model from
    // `specs/AUTONOMOUS_COLLATERAL.md`. The CPC controller
    // (`applyCreditPriceController`) ports the credit-price-rate
    // delta from `rates.rs:765-843`. Exponential smoothing toward the
    // destination is implemented by `adaptiveSmoothRate` (below; Rust
    // `rates.rs:60-109`). Cdp.sol's `_refreshAdaptiveRate(denom)` is
    // the storage-bound caller and reads the CDT price through
    // `_creditPriceForController` (oracle with governance fallback).

    /// @notice Mirrors Rust `Rates.fixed_rate_caps` aggregate (rates.rs:888).
    ///         The Solidity port packs the three duration buckets into a
    ///         compact struct so a `Rates` storage struct holds one record.
    struct FixedRateCaps {
        uint256 oneMonth;
        uint256 threeMonth;
        uint256 sixMonth;
    }

    /// @notice Mirrors Rust `Rates` struct from `state.rs:36-43`.
    ///         Fields kept: `base_interest_rate`, `current_adaptive_rate`,
    ///         `acquisition_bump_rate`, `rates_last_accrued`,
    ///         `credit_last_accrued`, `negative_rates` toggle,
    ///         `cpc_margin_of_error`. Per-asset arrays
    ///         (`current_adaptive_rate[i]`) are flattened into the
    ///         on-chain SupplyCap entries in Cdp.sol.
    struct RatesConfig {
        uint256 baseInterestRate; // DECIMAL_FRACTIONAL/yr (rates.rs base_interest_rate)
        uint256 maxAdaptiveRate; // DECIMAL_FRACTIONAL/yr cap on adaptive curve
        uint256 minAdaptiveRate; // DECIMAL_FRACTIONAL/yr floor on adaptive curve
        uint256 cpcMultiplier;   // credit-price-rate multiplier (cpc_multiplier, contract.rs:67)
        uint256 cpcMarginOfError; // tolerance band before CPC kicks in (rates.rs:1081)
        uint256 acquisitionBumpRate; // rates.rs:417 acquisition bump
        uint256 adjustmentSpeed; // DECIMAL_FRACTIONAL/yr — `adaptive_smooth_rate`
                                 // exponential decay coefficient. Rust
                                 // `IRMConfig.adjustment_speed` (rates.rs:60-109).
                                 // Higher = converges faster to destination.
    }

    /// @notice Computes the per-position EFFECTIVE borrow rate for a new
    ///         rate-segment minting. Mirrors the Rust
    ///         `update_rate_indices` → `effective_rates[i]` formula
    ///         (rates.rs:415-424) for the simplified variable-rate-only
    ///         port — the position pays the basket-weighted current
    ///         adaptive rate plus the acquisition bump.
    ///
    /// @dev   STEP-BY-STEP (rates.rs:413-424):
    ///        - smoothed_rate ← variable adaptive rate (here we read the
    ///          basket's current_adaptive_rate snapshot; Cdp.sol stores
    ///          a per-asset map and computes the value-weighted average
    ///          before calling).
    ///        - For each asset: effective_rate = smoothed_rate
    ///                                          + acquisition_bump_rate * (1 / max_LTV)
    ///        - Apply per-user discount via SystemDiscounts at accrual time
    ///          (NOT here — discount is applied in `applyDiscount` when
    ///          `accrue()` runs).
    ///
    ///        REMEDIATION (Major-C-1 / smoothing): the destination-rate
    ///        loop is live in Cdp.sol's `_refreshAdaptiveRate(denom)`,
    ///        which averages the §4(a) Disco lender-tally rate and
    ///        §4(b) TVL-standardized insurance-ratio rate (helpers
    ///        below) and exponentially smooths toward the destination
    ///        via `adaptiveSmoothRate` (Rust `rates.rs:60-109`).
    function computeBorrowRate(
        uint256 weightedAdaptiveRate,
        uint256 weightedInvLtv,
        RatesConfig memory cfg
    ) internal pure returns (uint256 rate) {
        // [STEP 1: smoothed_rate base]
        // Per rates.rs:415, the per-asset effective rate starts as the
        // smoothed adaptive rate. We feed the caller-computed weighted
        // adaptive rate (Cdp.sol computes weighted average of the
        // per-asset adaptive_rate map by the position's collateral
        // ratios — see `Cdp._weightedAdaptiveRate`).
        rate = weightedAdaptiveRate == 0 ? cfg.baseInterestRate : weightedAdaptiveRate;
        // [/STEP 1]

        // [STEP 2: acquisition bump]
        // rates.rs:417-423 — adds `acquisition_bump_rate * (1 / max_LTV)`,
        // applied PER ASSET then value-weighted (rates.rs weights the
        // per-asset peg_rate_index, not the LTV). The caller therefore
        // passes `weightedInvLtv = Σ weight_i * (1 / max_LTV_i)` so this
        // multiply reproduces `weighted_avg(1/LTV)` exactly — avoiding the
        // Jensen gap of `1 / weighted_avg(LTV)`.
        // The bump scales INVERSELY with LTV: riskier (low-LTV) collateral
        // pays a larger bump, matching the base destination rate which is
        // also `base_interest_rate * (1 / max_LTV)` (rates.rs:555).
        // Fixed-point: bump = bumpRate * weightedInvLtv / 1e18.
        if (cfg.acquisitionBumpRate > 0 && weightedInvLtv > 0) {
            uint256 bump = MembraneMath.mulRatio(
                cfg.acquisitionBumpRate, weightedInvLtv, MembraneConstants.DECIMAL_FRACTIONAL
            );
            rate += bump;
        }
        // [/STEP 2]

        // [STEP 3: clamp to [min, max]]
        if (rate < cfg.minAdaptiveRate) rate = cfg.minAdaptiveRate;
        if (rate > cfg.maxAdaptiveRate) rate = cfg.maxAdaptiveRate;
        // [/STEP 3]
    }

    /// @notice Interest accrued by one rate segment over `elapsed` seconds.
    /// @dev    Per Rust `accumulate_interest_dec` (rates.rs:326-337):
    ///         `interest = amount * rate * elapsed / (1e18 * SECONDS_PER_YEAR)`.
    ///         Wraps `MembraneMath.accrueInterest` for clarity and the
    ///         Lean theorem `InterestAccrual.accrued_additive`.
    function segmentInterest(uint256 segmentAmount, uint256 segmentRate, uint256 elapsed)
        internal
        pure
        returns (uint256)
    {
        return MembraneMath.accrueInterest(segmentAmount, segmentRate, elapsed);
    }

    /// @notice Applies the SystemDiscounts discount to gross interest.
    ///         Mirrors Rust `get_discounted_interest` (rates.rs:1358-1380):
    ///         `discounted = gross * (1 - discount)`. `discount` is in
    ///         DECIMAL_FRACTIONAL units (1e18 == 100%).
    function applyDiscount(uint256 gross, uint256 discount) internal pure returns (uint256) {
        if (discount == 0) return gross;
        if (discount >= MembraneConstants.DECIMAL_FRACTIONAL) return 0;
        // discounted = gross * (1e18 - discount) / 1e18
        uint256 remainingShare;
        unchecked {
            remainingShare = MembraneConstants.DECIMAL_FRACTIONAL - discount;
        }
        return MembraneMath.mulRatio(gross, remainingShare, MembraneConstants.DECIMAL_FRACTIONAL);
    }

    // =================================================================
    // === AdaptiveCurveIRM — REMEDIATION (Major-C-1) port shell      ==
    // =================================================================
    //
    // Port targets in `/Users/EBmic/membrane-core/contracts/cdp/src/rates.rs`:
    //   - `get_interest_rates`           (rates.rs:470-721)
    //     ↳ insurance_ratio + comparative destination rate
    //   - `adaptive_smooth_rate`         (rates.rs:60-109)
    //     ↳ exp-smoothing toward destination rate (deferred)
    //   - `get_credit_rate_of_change`    (rates.rs:765-843)
    //     ↳ credit-price-rate controller hook
    //
    // Per `specs/AUTONOMOUS_COLLATERAL.md` §4 the on-chain rate-induction
    // model is the AVERAGE of:
    //   (a) Disco's comparative-supply ratio for the asset, AND
    //   (b) the lending pool's comparative ratio for the asset.
    // Both are bounded; the cap is enforced AFTER the average.
    //
    // The helpers below are `internal pure` so the CDP contract supplies
    // the chain reads (Disco totals, supply-cap TVL, basket aggregates)
    // and the library does the math.

    /// @notice TVL-standardized insurance ratio for one asset.
    /// @dev    Mirrors Rust `get_interest_rates` insurance_ratio computation
    ///         (`rates.rs:530-543`):
    ///         `insurance_ratio = deposit_ratio / tvl_ratio`.
    ///         If `tvl_ratio` is zero we return zero (caller should treat
    ///         it as "no signal — fall back to base rate"). If
    ///         `deposit_ratio` is zero the ratio is zero too (asset has
    ///         no Disco backing => higher comparative rate, handled
    ///         downstream by inverting the ratio).
    ///
    /// @param assetDeposit Raw Disco deposit total for this asset
    ///                     (`ILtvDiscoRateView.comparativeSupply(asset)`).
    /// @param totalDeposit Sum of Disco deposits across the basket.
    /// @param assetTvl     This asset's TVL (price × amount).
    /// @param totalTvl     Basket TVL across all collateral assets.
    /// @return ratio       DECIMAL_FRACTIONAL units; 1e18 == perfectly
    ///                     insured relative to TVL share.
    function insuranceRatio(
        uint256 assetDeposit,
        uint256 totalDeposit,
        uint256 assetTvl,
        uint256 totalTvl
    ) internal pure returns (uint256 ratio) {
        if (totalDeposit == 0 || totalTvl == 0 || assetTvl == 0) return 0;
        // deposit_ratio = assetDeposit * 1e18 / totalDeposit  (DECIMAL_FRACTIONAL)
        uint256 depositRatio = MembraneMath.mulRatio(
            assetDeposit, MembraneConstants.DECIMAL_FRACTIONAL, totalDeposit
        );
        // tvl_ratio = assetTvl * 1e18 / totalTvl
        uint256 tvlRatio = MembraneMath.mulRatio(
            assetTvl, MembraneConstants.DECIMAL_FRACTIONAL, totalTvl
        );
        if (tvlRatio == 0) return 0;
        // ratio = depositRatio / tvlRatio (still DECIMAL_FRACTIONAL units
        // because mulRatio applies the 1e18 scale).
        return MembraneMath.mulRatio(depositRatio, MembraneConstants.DECIMAL_FRACTIONAL, tvlRatio);
    }

    /// @notice Per-asset destination rate from the lending pool comparative
    ///         ratio (the §4(b) input to the averaged induction).
    /// @dev    Mirrors Rust `get_interest_rates` (rates.rs:553-585):
    ///         the most-insured asset earns `base * (1 / max_LTV)`; less
    ///         insured assets are penalized by `base * (highest_insurance
    ///         / asset_insurance)`. In the Solidity per-position refresh
    ///         we only have the position's own ratio in scope, so we
    ///         collapse the multi-asset comparison to:
    ///
    ///           lendingPoolRate = base * (1e18 / max(insuranceRatio, 1))
    ///
    ///         which preserves the inverted-ratio penalty: assets that
    ///         are under-insured relative to their TVL share get a higher
    ///         rate. The hard cap `MAX_INTEREST_RATE_BPS` is applied by
    ///         the caller after averaging with the Disco input.
    function lendingPoolComparativeRate(
        uint256 baseInterestRate,
        uint256 insurance
    ) internal pure returns (uint256) {
        if (insurance == 0) {
            // No deposit signal — treat as max-pressure (asset is unbacked
            // relative to TVL share). Cap at MAX_INTEREST_RATE_BPS later.
            return MembraneConstants.MAX_INTEREST_RATE_BPS;
        }
        if (insurance >= MembraneConstants.DECIMAL_FRACTIONAL) {
            // Well-insured (≥ pro-rata share). Rate stays at base.
            return baseInterestRate;
        }
        // Under-insured: scale base UP by the inverse ratio.
        //   rate = base * 1e18 / insurance
        return MembraneMath.mulRatio(baseInterestRate, MembraneConstants.DECIMAL_FRACTIONAL, insurance);
    }

    /// @notice Per-asset destination rate from Disco's lender-tally feed
    ///         (the §4(a) input to the averaged induction).
    /// @dev    `queryAverageLTV(asset)` returns the Disco post-slash
    ///         effective ratio in DECIMAL_FRACTIONAL units (1e18 == full
    ///         backing, 0 == nothing left). When that drops, the asset
    ///         needs a HIGHER rate to compensate. Inversion mirrors the
    ///         §4 Disco-side input.
    ///
    ///         When Disco returns 0 we treat it as "no signal" (returns
    ///         base) so a bootstrap fixture with no MBRN does not
    ///         immediately peg the rate to 100%.
    function discoComparativeRate(
        uint256 baseInterestRate,
        uint256 discoLtv
    ) internal pure returns (uint256) {
        if (discoLtv == 0) return baseInterestRate;
        if (discoLtv >= MembraneConstants.DECIMAL_FRACTIONAL) return baseInterestRate;
        // rate = base * 1e18 / discoLtv. Lower coverage ⇒ higher rate.
        return MembraneMath.mulRatio(baseInterestRate, MembraneConstants.DECIMAL_FRACTIONAL, discoLtv);
    }

    /// @notice Spec §4 averaging primitive + global hard cap.
    /// @dev    `induced = (a + b) / 2`, then cap at MAX_INTEREST_RATE_BPS.
    ///         Saturating at the cap matches `rates.rs:574-576`
    ///         (`if comparative_rate > config.irm_config.max_adaptive_rate`).
    function averageInducedRate(uint256 a, uint256 b, uint256 maxAdaptiveRate)
        internal
        pure
        returns (uint256 rate)
    {
        rate = (a + b) >> 1;
        uint256 cap = MembraneConstants.MAX_INTEREST_RATE_BPS;
        if (maxAdaptiveRate != 0 && maxAdaptiveRate < cap) cap = maxAdaptiveRate;
        if (rate > cap) rate = cap;
    }

    /// @notice Credit-price-rate controller delta.
    /// @dev    Mirrors Rust `get_credit_rate_of_change` (rates.rs:765-843)
    ///         + the embedded controller block in `rates.rs:1057-1112`.
    ///         If the CDT price strays beyond the `margin` band from the
    ///         peg (1e18), the borrow rate is bumped by `multiplier *
    ///         |delta|`. Bumps UP when price < peg (encourage repayment
    ///         to reduce supply), DOWN when price > peg.
    ///
    ///         All inputs in DECIMAL_FRACTIONAL. Returns the bumped rate.
    ///
    ///         When `multiplier == 0` (governance disables CPC) or the
    ///         price is within `[1-margin, 1+margin]`, the input rate is
    ///         returned unchanged. Bootstrap-safe: callers that have not
    ///         wired a credit-price oracle pass `creditPrice = 1e18` and
    ///         the function is a no-op.
    function applyCreditPriceController(
        uint256 inputRate,
        uint256 creditPrice,
        uint256 targetPrice,
        uint256 margin,
        uint256 multiplier
    ) internal pure returns (uint256) {
        if (multiplier == 0 || targetPrice == 0) return inputRate;
        // Compute |delta / target| in DECIMAL_FRACTIONAL units.
        uint256 absDelta;
        bool below;
        if (creditPrice >= targetPrice) {
            unchecked { absDelta = creditPrice - targetPrice; }
            below = false;
        } else {
            unchecked { absDelta = targetPrice - creditPrice; }
            below = true;
        }
        if (absDelta <= margin) return inputRate;
        // bump = multiplier * (absDelta - margin) / target  (DECIMAL_FRACTIONAL)
        uint256 excess;
        unchecked { excess = absDelta - margin; }
        uint256 bump = MembraneMath.mulRatio(multiplier, excess, targetPrice);
        if (below) {
            uint256 bumped = inputRate + bump;
            if (bumped > MembraneConstants.MAX_INTEREST_RATE_BPS) {
                bumped = MembraneConstants.MAX_INTEREST_RATE_BPS;
            }
            return bumped;
        }
        if (bump >= inputRate) return 0;
        unchecked { return inputRate - bump; }
    }

    // =================================================================
    // === Exponential smoothing — REMEDIATION (CDP-rates-smoothing) ===
    // =================================================================
    //
    // Port targets in `/Users/EBmic/membrane-core/contracts/cdp/src/rates.rs`:
    //   - `taylor_exp`           (rates.rs:32-43)
    //   - `signed_taylor_exp`    (rates.rs:46-52)
    //   - `adaptive_smooth_rate` (rates.rs:60-109)
    //
    // The exponential converges `currentAdaptiveRate` toward
    // `destinationRate` over time via `current * exp(speed * err * dt)`.
    // WHY: without smoothing, a single Disco supply shock would flip the
    // borrow rate to its extreme in one block, which (a) breaks user UX
    // and (b) is exploitable by anyone who can transiently spike Disco.
    // Smoothing dampens the response so borrow rates change continuously.

    /// @notice Taylor-series approximation of exp(x) for small x.
    /// @dev    `exp(x) ≈ 1 + x + x²/2 + x³/6`. Inputs and outputs in
    ///         DECIMAL_FRACTIONAL units (1e18 = 1.0). The caller of
    ///         `adaptiveSmoothRate` caps `x` at 1e18 to keep the
    ///         truncation error under ~2% (Rust comment, rates.rs:88).
    ///         Mirrors Rust `taylor_exp` (rates.rs:32-43).
    function taylorExp(uint256 x) internal pure returns (uint256) {
        uint256 one = MembraneConstants.DECIMAL_FRACTIONAL;
        // [STEP 1: x² in DECIMAL_FRACTIONAL.]
        uint256 x2 = MembraneMath.mulRatio(x, x, one);
        // [STEP 2: x³ = x² * x.]
        uint256 x3 = MembraneMath.mulRatio(x2, x, one);
        // [STEP 3: assemble the series.]
        return one + x + (x2 / 2) + (x3 / 6);
    }

    /// @notice Signed Taylor exp: returns `exp(x)` or `1/exp(|x|)` per the
    ///         `isNegative` flag.
    /// @dev    Mirrors Rust `signed_taylor_exp` (rates.rs:46-52). The
    ///         reciprocal path uses one extra mulRatio because Solidity
    ///         has no Decimal division primitive.
    function signedTaylorExp(uint256 absX, bool isNegative) internal pure returns (uint256) {
        uint256 expVal = taylorExp(absX);
        if (!isNegative) return expVal;
        if (expVal == 0) return 0;
        uint256 one = MembraneConstants.DECIMAL_FRACTIONAL;
        // 1 / expVal in DECIMAL_FRACTIONAL units = 1e18 * 1e18 / expVal.
        return MembraneMath.mulRatio(one, one, expVal);
    }

    /// @notice Exponentially smooth `currentAdaptiveRate` toward
    ///         `destinationRate` over `timeElapsed` seconds.
    /// @dev    Formula (rates.rs:60-66):
    ///           new_rate = current_adaptive_rate * exp(speed * err * dt)
    ///           where err = (destination - current) / current
    ///           and   dt  = time_elapsed / SECONDS_PER_YEAR.
    ///         Clamped to [minAdaptiveRate, maxAdaptiveRate].
    ///         Does not overshoot the destination (rates.rs:97-104).
    ///         Bootstrap: when `currentAdaptiveRate == 0`, jumps to
    ///         destination (rates.rs:71-75).
    /// @param  currentAdaptiveRate_  prior rate (DECIMAL_FRACTIONAL/yr).
    /// @param  destinationRate       target rate (DECIMAL_FRACTIONAL/yr).
    /// @param  timeElapsed           seconds since the last refresh.
    /// @param  minAdaptiveRate       floor clamp (DECIMAL_FRACTIONAL/yr).
    /// @param  maxAdaptiveRate       ceiling clamp (DECIMAL_FRACTIONAL/yr).
    /// @param  adjustmentSpeed       decay coefficient (DECIMAL_FRACTIONAL).
    function adaptiveSmoothRate(
        uint256 currentAdaptiveRate_,
        uint256 destinationRate,
        uint256 timeElapsed,
        uint256 minAdaptiveRate,
        uint256 maxAdaptiveRate,
        uint256 adjustmentSpeed
    ) internal pure returns (uint256 newRate) {
        uint256 one = MembraneConstants.DECIMAL_FRACTIONAL;

        // [STEP 1: bootstrap path — no prior rate, jump to destination.
        //          Rust rates.rs:71-75.]
        if (currentAdaptiveRate_ == 0) {
            newRate = destinationRate;
            if (newRate < minAdaptiveRate) newRate = minAdaptiveRate;
            if (newRate > maxAdaptiveRate) newRate = maxAdaptiveRate;
            return newRate;
        }
        // [/STEP 1]

        // [STEP 2: if no time has elapsed OR speed disabled, no movement.
        //          Caller should NOT call us with timeElapsed == 0, but we
        //          defend in depth (idempotent refresh).]
        if (timeElapsed == 0 || adjustmentSpeed == 0) {
            newRate = currentAdaptiveRate_;
            if (newRate < minAdaptiveRate) newRate = minAdaptiveRate;
            if (newRate > maxAdaptiveRate) newRate = maxAdaptiveRate;
            return newRate;
        }
        // [/STEP 2]

        // [STEP 3: normalized error |dest - current| / current. Rust
        //          rates.rs:78-86. The `errNegative` flag tells the
        //          Taylor exp which direction to integrate.]
        uint256 errAbs;
        bool errNegative;
        if (destinationRate >= currentAdaptiveRate_) {
            uint256 diff;
            unchecked { diff = destinationRate - currentAdaptiveRate_; }
            errAbs = MembraneMath.mulRatio(diff, one, currentAdaptiveRate_);
            errNegative = false;
        } else {
            uint256 diff;
            unchecked { diff = currentAdaptiveRate_ - destinationRate; }
            errAbs = MembraneMath.mulRatio(diff, one, currentAdaptiveRate_);
            errNegative = true;
        }
        // [/STEP 3]

        // [STEP 4: dt = timeElapsed / SECONDS_PER_YEAR in DECIMAL_FRACTIONAL.]
        uint256 dt = MembraneMath.mulRatio(timeElapsed, one, MembraneMath.SECONDS_PER_YEAR);
        // [/STEP 4]

        // [STEP 5: exponent = speed * errAbs * dt, capped at 1.0 so the
        //          4-term Taylor expansion stays within ~2% error
        //          (rates.rs:87-90).]
        uint256 exponent = MembraneMath.mulRatio(adjustmentSpeed, errAbs, one);
        exponent = MembraneMath.mulRatio(exponent, dt, one);
        if (exponent > one) exponent = one;
        // [/STEP 5]

        // [STEP 6: multiplier = exp(±exponent). new = current * multiplier.]
        uint256 multiplier = signedTaylorExp(exponent, errNegative);
        newRate = MembraneMath.mulRatio(currentAdaptiveRate_, multiplier, one);
        // [/STEP 6]

        // [STEP 7: never overshoot destination (rates.rs:97-104).]
        if (!errNegative) {
            if (newRate > destinationRate) newRate = destinationRate;
        } else {
            if (newRate < destinationRate) newRate = destinationRate;
        }
        // [/STEP 7]

        // [STEP 8: clamp to global bounds (rates.rs:107).]
        if (newRate < minAdaptiveRate) newRate = minAdaptiveRate;
        if (newRate > maxAdaptiveRate) newRate = maxAdaptiveRate;
        // [/STEP 8]
    }
}
