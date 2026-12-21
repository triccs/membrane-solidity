// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "./Math.sol";
import {MembraneConstants} from "./Constants.sol";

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
    /// @dev    Q85 / R58 (owner 2026-11-13): a FLOATING segment carries no
    ///         rate. `fixedRate == 0` means floating — the Rust
    ///         `fixed_rate: None` (packages/membrane/src/types.rs:534-537);
    ///         its principal accrues from `Cdp.rateIndex`, the cumulative
    ///         index of the smoothed rate. The field used to be `rate`, the
    ///         borrow rate snapshotted at the draw and charged for the life
    ///         of the loan (defect R58); it was renamed so every stale reader
    ///         fails to compile. A non-zero value is a borrower rate fixed by
    ///         the fixed-rate hook (DECIMAL_FRACTIONAL per year). The
    ///         protocol-priced 1/3/6-month feature stays removed (2026-08-17).
    struct RateSegment {
        uint256 amount;
        uint256 fixedRate;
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
        return avgLTV(p, prices, false);
    }

    /// @notice Value-weighted average of per-asset `max_borrow_LTV`
    ///         (`maxBorrow = true`) or `max_LTV` (`maxBorrow = false`).
    ///         Mirrors Rust `calculate_avg_LTV` (`query.rs`, new-age-cdp),
    ///         which returns both averages from one pass.
    function avgLTV(Position memory p, uint256[] memory prices, bool maxBorrow)
        internal
        pure
        returns (uint256 weighted)
    {
        uint256 cv = collateralValue(p, prices);
        if (cv == 0) return 0;
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            uint256 px = i < prices.length ? prices[i] : 0;
            uint256 assetV =
                MembraneMath.mulRatio(px, p.collateral_assets[i].asset_amount, MembraneConstants.DECIMAL_FRACTIONAL);
            CAsset memory c = p.collateral_assets[i];
            weighted += MembraneMath.mulRatio(maxBorrow ? c.max_borrow_LTV : c.max_LTV, assetV, cv);
        }
    }

    // -----------------------------------------------------------------
    // insolvent — cdp.qnt:407-412
    // -----------------------------------------------------------------

    /// @notice True iff `debt / collateral_value > avg_max_ltv` — the
    ///         LIQUIDATION line. Pre-condition of `Liquidate` (`insolvent`).
    ///         Borrow-side actions use `insolvent(p, prices, true)`.
    function insolvent(Position memory p, uint256[] memory prices) internal pure returns (bool) {
        return insolvent(p, prices, false);
    }

    /// @notice Rust `insolvency_check_calc(..., max_borrow)` (`query.rs`,
    ///         new-age-cdp `:986-992`; main `:806-813`): `maxBorrow = true`
    ///         compares against the value-weighted `max_borrow_LTV` (the
    ///         BORROW line — Rust `increase_debt` `positions.rs:1700-1708` and
    ///         `withdraw` `:498-507` pass `true`); `false` compares against
    ///         `max_LTV` (the liquidation line — `liquidations.rs` passes
    ///         `false`). Q41-W1 / owner ruling 2026-09-20.
    function insolvent(Position memory p, uint256[] memory prices, bool maxBorrow) internal pure returns (bool) {
        uint256 cv = collateralValue(p, prices);
        uint256 debt = totalPositionDebt(p);
        if (cv == 0) return debt > 0;
        // ratio = debt / cv (DECIMAL_FRACTIONAL units)
        uint256 ratio = MembraneMath.mulRatio(debt, MembraneConstants.DECIMAL_FRACTIONAL, cv);
        return ratio > avgLTV(p, prices, maxBorrow);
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
    // DESTINATION SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b): the §4
    // Disco/lending-pool comparative-rate destination math (`insuranceRatio`,
    // `lendingPoolComparativeRate`, `discoComparativeRate`,
    // `averageInducedRate`) was DELETED. The destination is now the
    // avoidance-rate seam read in Cdp.sol's `_refreshAdaptiveRate`
    // (`IAvoidanceRateSource`, config fallback until W3 ships). Exponential
    // smoothing toward the destination is implemented by `adaptiveSmoothRate`
    // (below; Rust `rates.rs:60-109`). (The under-peg CPC rate-bump
    // controller was removed 2026-07-21 — peg defense is repay-remint
    // arbitrage, not a rate bump.)

    /// @notice Mirrors Rust `Rates` struct from `state.rs:36-43`.
    ///         Fields kept: `base_interest_rate`, `current_adaptive_rate`,
    ///         `rates_last_accrued`, `credit_last_accrued`, `negative_rates`
    ///         toggle. Per-asset arrays (`current_adaptive_rate[i]`) are
    ///         flattened into the on-chain SupplyCap entries in Cdp.sol.
    /// @dev    ACQUISITION BUMP RETIRED (W1 Stage 3, 2026-07-21 — HP-22):
    ///         `acquisitionBumpRate` was deleted. The acquisition model is
    ///         retired; peg and regular debt now quote the same weighted
    ///         adaptive rate.
    struct RatesConfig {
        uint256 baseInterestRate; // DECIMAL_FRACTIONAL/yr (rates.rs base_interest_rate)
        uint256 maxAdaptiveRate; // DECIMAL_FRACTIONAL/yr cap on adaptive curve
        uint256 minAdaptiveRate; // DECIMAL_FRACTIONAL/yr floor on adaptive curve
        uint256 adjustmentSpeed; // DECIMAL_FRACTIONAL/yr — `adaptive_smooth_rate`
                                 // exponential decay coefficient. Rust
                                 // `IRMConfig.adjustment_speed` (rates.rs:60-109).
                                 // Higher = converges faster to destination.
    }

    /// @notice Computes the per-position EFFECTIVE borrow rate for a new
    ///         rate-segment minting. The position pays the basket-weighted
    ///         current adaptive rate, clamped into [min, max].
    ///
    /// @dev   ACQUISITION BUMP RETIRED (W1 Stage 3, 2026-07-21 — HP-22):
    ///        the per-asset `acquisition_bump_rate * (1 / max_LTV)` term
    ///        (rates.rs:417-423) and its `weightedInvLtv` argument were
    ///        deleted. The rate is now the smoothed weighted adaptive rate
    ///        alone.
    ///        - smoothed_rate ← variable adaptive rate (Cdp.sol stores a
    ///          per-asset map and computes the value-weighted average
    ///          before calling).
    ///        - Per-user discount via SystemDiscounts is applied at accrual
    ///          time (NOT here — see `applyDiscount` when `accrue()` runs).
    ///        The destination-rate refresh is live in Cdp.sol's
    ///        `_refreshAdaptiveRate`, which reads the avoidance-rate
    ///        seam and exponentially smooths via `adaptiveSmoothRate`
    ///        (Rust `rates.rs:60-109`).
    ///
    ///        Q85 / R58 (2026-11-13): `Cdp.sol` NO LONGER CALLS this. A draw
    ///        does not compute or store a per-position rate; floating debt
    ///        accrues from the single `Cdp.rateIndex`, and the stored
    ///        `currentAdaptiveRate` is already clamped by `adaptiveSmoothRate`.
    ///        Kept as tested library code (it emits no bytecode unless
    ///        called); removal is a size-pass follow-up.
    function computeBorrowRate(
        uint256 weightedAdaptiveRate,
        RatesConfig memory cfg
    ) internal pure returns (uint256 rate) {
        // [STEP 1: smoothed_rate base]
        // Per rates.rs:415, the per-asset effective rate starts as the
        // smoothed adaptive rate. We feed the caller-computed weighted
        // adaptive rate (Cdp.sol computes weighted average of the
        // per-asset adaptive_rate map by the position's collateral
        // ratios).
        rate = weightedAdaptiveRate == 0 ? cfg.baseInterestRate : weightedAdaptiveRate;
        // [/STEP 1]

        // [STEP 2: clamp to [min, max]]
        if (rate < cfg.minAdaptiveRate) rate = cfg.minAdaptiveRate;
        if (rate > cfg.maxAdaptiveRate) rate = cfg.maxAdaptiveRate;
        // [/STEP 2]
    }

    /// @notice Interest accrued by one FIXED-rate segment over `elapsed`
    ///         seconds (Rust `calculate_fixed_rate_accrual`, rates.rs:856-878).
    ///         Floating principal does not use this: it accrues from the
    ///         cumulative index in `Cdp._accruePositionAt` (Q85 / R58).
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
    // === AdaptiveCurveIRM — smoothing + destination seam            ==
    // =================================================================
    //
    // Port target in `/Users/EBmic/membrane-core/contracts/cdp/src/rates.rs`:
    //   - `adaptive_smooth_rate`         (rates.rs:60-109)
    //     ↳ exp-smoothing toward the destination rate.
    //
    // DESTINATION SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b):
    //   `insuranceRatio`, `lendingPoolComparativeRate`, `discoComparativeRate`
    //   and `averageInducedRate` (the §4 Disco/lending-pool comparative-rate
    //   destination math) were DELETED. The destination is now the
    //   avoidance-rate seam read in Cdp.sol's `_refreshAdaptiveRate`
    //   (`IAvoidanceRateSource`, config fallback until W3 ships). The
    //   surviving library math is the exponential smoothing below.

    // NOTE (2026-07-21, Stage 2 removal): `applyCreditPriceController`
    // (the under-peg rate-bump controller) was removed. Peg defense is
    // repay-remint arbitrage + inventory bounds, not a rate bump. The
    // surviving interest machinery (adaptive smoothing, base/min/max
    // adaptive, fixed-rate segments) is untouched.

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
    ///         `adjustmentSpeed == 0` disables smoothing: the result is the
    ///         clamped destination (Q58-A; Rust freezes here, owner-ruled
    ///         divergence 2026-11-09).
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

        // [STEP 2a: speed disabled => NO SMOOTHING: jump to the clamped
        //           destination, as `Cdp` documents for adjustmentSpeed = 0.
        //           REMEDIATION (Q58-A, owner 2026-11-09): this branch used to
        //           FREEZE the rate at k = 0 (the opposite of the documented
        //           semantics). PORT divergence from Rust rates.rs, which also
        //           freezes; owner-ruled. Regression:
        //           `test_Q58_AdjustmentSpeedZero_JumpsToDestination`; class
        //           detector `testFuzz_Q58_AdaptiveSmoothRate_DocumentedBranches`.]
        if (adjustmentSpeed == 0) {
            newRate = destinationRate;
            if (newRate < minAdaptiveRate) newRate = minAdaptiveRate;
            if (newRate > maxAdaptiveRate) newRate = maxAdaptiveRate;
            return newRate;
        }
        // [/STEP 2a]

        // [STEP 2b: no time elapsed => no movement. Caller should NOT call
        //           us with timeElapsed == 0, but we defend in depth
        //           (idempotent refresh).]
        if (timeElapsed == 0) {
            newRate = currentAdaptiveRate_;
            if (newRate < minAdaptiveRate) newRate = minAdaptiveRate;
            if (newRate > maxAdaptiveRate) newRate = maxAdaptiveRate;
            return newRate;
        }
        // [/STEP 2b]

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
