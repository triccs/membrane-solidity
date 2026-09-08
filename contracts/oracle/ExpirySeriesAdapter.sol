// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Adapter4626Base} from "./Adapter4626Base.sol";
import {IPPYLpOracle} from "../interfaces/pendle/IPPYLpOracle.sol";
import {IPMarketMinimal} from "../interfaces/pendle/IPMarketMinimal.sol";
import {IPPrincipalTokenMinimal} from "../interfaces/pendle/IPPrincipalTokenMinimal.sol";

/// @title  ExpirySeriesAdapter
/// @notice Prices ONE Pendle Principal Token (a single maturity) in USD as
///         `ptToAssetRate × oracle.getPrice(underlyingDenom)`. It is the
///         expiry-series member of the `Adapter4626Base` family: the underlying
///         leg (the asset the PT redeems into) is priced through the EXISTING
///         Oracle UV3/median path, and only the PT→asset conversion rate is read
///         from Pendle's `PendlePYLpOracle` TWAP. One adapter == one PT == one
///         market == one maturity; a new maturity is a new adapter.
///
/// @dev    RATE-BAND SAFETY MODEL (ESA-A1, `CAPITAL_LOSS_SURFACE.md §ESA`).
///
///         A PT trades below par by a time-decaying discount that pulls to par
///         at maturity. We bound the LIVE `ptToAssetRate` to a linear discount
///         band whose width shrinks with time-to-expiry `t`:
///
///            floorWad(t)   = ONE − maxImpliedRatePerSecWad·t
///            ceilingWad(t) = ONE − baselineRatePerSecWad·t     (baseline < max)
///
///         A read OUTSIDE `[floorWad, ceilingWad]` is NOT clamped-and-served —
///         it returns `ok=false` and the asset becomes UNPRICEABLE. Because the
///         PT is listed as an authoritative adapter source (no median
///         fall-through), that halts BOTH borrows AND liquidations against it —
///         the deliberate `Adapter4626Base` realizability idiom (fail closed,
///         never a silently-served clamp). The two band edges kill opposite
///         attack directions:
///           - the CEILING kills the TWAP-inflation / overvalued-PT direction
///             (Sherlock 2025-06 Notional-Exponent bad-debt finding): a
///             manipulated rate pushed ABOVE the shallow-discount ceiling can
///             never mint borrowing power against an inflated PT price;
///           - the FLOOR bounds the thin-pool implied-rate-crush direction
///             (Morpho PT-reUSD cascade 2026-08-25): a rate pushed BELOW the
///             deep-discount floor cannot trigger a spurious liquidation wave.
///         The band is a backstop; the PRIMARY defenses remain the ≥1h TWAP
///         window (`twapDuration ≥ MIN_TWAP_SECS`), the pool-depth listing cap,
///         and the borrow-vs-liquidation LTV gap.
///
///         Inside the band the base's UPWARD growth clamp (anchor +
///         `maxYieldPerSecondWad`) still applies: a legitimate fast re-pricing
///         upward (pull-to-par) is smoothed to the safe, downward-served
///         direction. We IDENTIFY `maxYieldPerSecondWad = maxImpliedRatePerSecWad`
///         — the widest per-second slope the price may legitimately move at is
///         exactly the deep-discount edge's pull-to-par slope, so the same
///         number bounds both the band width and the growth ceiling.
///
///         REDEEM-DIVERGENCE TOLERANCE is UNUSED by this family and set to 0:
///         realizability here is NOT a redeem-vs-convert probe (there are no
///         4626 shares to redeem) but (a) Pendle oracle-state readiness
///         (`getOracleState`) and (b) Pendle's OWN syIndex/pyIndex insolvency
///         adjustment baked into `getPtToAssetRate`. Post-expiry the Pendle call
///         IS redemption accounting (stored pyIndex, syIndex-adjusted); the band
///         is switched OFF so a degraded SY may price the PT below the t=0 floor
///         of ONE.
///
///         DEPLOY-ONLY CONSTRUCTION. The constructor is called ONLY by
///         `OracleTemplateFactory.deployExpirySeries`, which injects the
///         canonical Oracle and the curated band params (a permissionless
///         deployer can NEVER supply them — DFK-17). `market` and `pendleOracle`
///         are therefore deploy-verified trusted infrastructure; the per-read
///         calls to them are typed `try/catch` (a revert ⇒ `ok=false`), not the
///         hardened low-level discipline `isMember` uses on UNTRUSTED tokens.
contract ExpirySeriesAdapter is Adapter4626Base {
    // -----------------------------------------------------------------
    // Immutables — all set in the (factory-only) constructor
    // -----------------------------------------------------------------

    /// @notice The Pendle market whose PT this adapter prices.
    address public immutable market;

    /// @notice The Principal Token priced (resolved from `market.readTokens()`).
    address public immutable pt;

    /// @notice The market's Standardized Yield token (redemption target family;
    ///         also the curated binding key the registry passes to `isMember`).
    address public immutable sy;

    /// @notice Pendle `PendlePYLpOracle` — the TWAP rate source.
    address public immutable pendleOracle;

    /// @notice TWAP window, seconds. Deploy-validated `≥ MIN_TWAP_SECS` at the
    ///         factory (the ESA-A1 short-window manipulation guard).
    uint32 public immutable twapDuration;

    /// @notice PT maturity, cached from the PT at deploy — the `t` reference for
    ///         the discount band.
    uint256 public immutable ptExpiry;

    /// @notice Shallow-discount band edge: `ceilingWad = ONE − baselineRatePerSecWad·t`.
    ///         Per-second WAD. The price may NOT sit above this (would imply a
    ///         PT trading richer than its minimum plausible discount).
    uint256 public immutable baselineRatePerSecWad;

    /// @notice Deep-discount band edge: `floorWad = ONE − maxImpliedRatePerSecWad·t`.
    ///         Per-second WAD, strictly greater than `baselineRatePerSecWad`.
    ///         ALSO passed as the base's `maxYieldPerSecondWad` (the pull-to-par
    ///         growth-clamp slope — see the identification note in the header).
    uint256 public immutable maxImpliedRatePerSecWad;

    // -----------------------------------------------------------------
    // Pendle yield-contract factory allowlist — TEMPLATE-FIXED CODE
    // (R9-am deploy-verified tier; NEVER curated data). Verified against
    // pendle-core-v2-public deployments/1-core.json 2026-08-25.
    //
    // NOTE: these are the Pendle YIELD-CONTRACT factories (they mint PT/YT and
    // answer `isPT`). The Pendle MARKET-factory series is a DIFFERENT contract
    // family and is NOT in this list — do not conflate the two.
    // -----------------------------------------------------------------

    address private constant FACTORY_LEGACY = 0x70ee0A6DB4F5a2Dc4d9c0b57bE97B9987e75BAFD;
    address private constant FACTORY_V3 = 0xdF3601014686674e53d1Fa52F7602525483F9122;
    address private constant FACTORY_V4 = 0x273b4bFA3Bb30fe8F32c467b5f0046834557F072;
    address private constant FACTORY_V5 = 0x35A338522a435D46f77Be32C70E215B813D0e3aC;
    address private constant FACTORY_V6 = 0x3E6EBa46AbC5ab18ED95F6667d8B2fd4020E4637;

    /// @notice PT already past maturity at construction — an expired-at-birth
    ///         adapter is never deployable (the band/anchor semantics assume a
    ///         live series at deploy).
    error PtAlreadyExpired();

    /// @notice The series' time-to-expiry is so long that the deep band edge
    ///         underflows: `maxImpliedRatePerSecWad · t ≥ ONE` would put
    ///         `floorWad` at 0 for the adapter's early life, leaving the
    ///         implied-rate-crush direction (the Morpho PT-reUSD shape)
    ///         undefended until `t` decays. Bounding it at construction
    ///         guarantees BOTH band edges are non-degenerate for the entire
    ///         tenor (since `baseline < max`, the ceiling is bounded too). At
    ///         the factory cap (~50%/yr) this admits tenors up to ~2 years —
    ///         beyond every live Pendle maturity; a longer series needs a
    ///         shallower curated `max`, which is the correct trade.
    error TenorExceedsBandRange();

    constructor(
        address oracle_,
        bytes32 underlyingDenom_,
        address market_,
        address pendleOracle_,
        uint32 twapDuration_,
        uint256 baselineRatePerSecWad_,
        uint256 maxImpliedRatePerSecWad_
    ) Adapter4626Base(oracle_, underlyingDenom_, maxImpliedRatePerSecWad_, 0) {
        // Band must be ordered and non-degenerate; zero addresses rejected.
        if (
            market_ == address(0) || pendleOracle_ == address(0)
                || baselineRatePerSecWad_ >= maxImpliedRatePerSecWad_
        ) revert ZeroConfig();

        (address sy_, address pt_,) = IPMarketMinimal(market_).readTokens();
        if (sy_ == address(0) || pt_ == address(0)) revert ZeroConfig();

        uint256 expiry_ = IPPrincipalTokenMinimal(pt_).expiry();
        if (expiry_ <= block.timestamp) revert PtAlreadyExpired();
        // Non-degenerate band over the FULL tenor: floorDrop is maximal at
        // construction (t only shrinks), so bounding it here bounds it forever.
        if (maxImpliedRatePerSecWad_ * (expiry_ - block.timestamp) >= ONE) {
            revert TenorExceedsBandRange();
        }

        market = market_;
        pt = pt_;
        sy = sy_;
        pendleOracle = pendleOracle_;
        twapDuration = twapDuration_;
        ptExpiry = expiry_;
        baselineRatePerSecWad = baselineRatePerSecWad_;
        maxImpliedRatePerSecWad = maxImpliedRatePerSecWad_;

        // First-observation init — MUST be last (immutables above are now
        // readable by the virtual `_readRawRateWad`).
        _initAnchor();
    }

    // -----------------------------------------------------------------
    // Adapter4626Base venue hooks
    // -----------------------------------------------------------------

    /// @inheritdoc Adapter4626Base
    /// @dev The core rate read + discount-band gate.
    ///      - `getPtToAssetRate` is a typed try/catch on the deploy-verified
    ///        oracle immutable (trusted infra); any revert ⇒ `(0,false)`.
    ///      - POST-EXPIRY the rate is redemption accounting; served AS-IS with
    ///        the band OFF (a syIndex-degraded SY must be allowed below the t=0
    ///        floor of ONE).
    ///      - PRE-EXPIRY a read outside `[floorWad, ceilingWad]` FAILS CLOSED
    ///        (`(0,false)`), making the PT unpriceable — borrows AND
    ///        liquidations halt (ESA-A1). Underflowed edges collapse to 0:
    ///        a below-zero ceiling means "no meaningful ceiling for this absurd
    ///        `t`" and thus every positive rate fails; a below-zero floor means
    ///        no lower constraint.
    function _readRawRateWad() internal view override returns (uint256 rate, bool ok) {
        uint256 r;
        try IPPYLpOracle(pendleOracle).getPtToAssetRate(market, twapDuration) returns (uint256 got) {
            r = got;
        } catch {
            return (0, false);
        }
        if (r == 0) return (0, false);

        bool expired;
        try IPPrincipalTokenMinimal(pt).isExpired() returns (bool e) {
            expired = e;
        } catch {
            return (0, false);
        }
        if (expired) {
            // Redemption accounting — band does not apply.
            return (r, true);
        }

        // Pre-expiry: `!expired` ⇒ block.timestamp < ptExpiry ⇒ t > 0 (no underflow).
        uint256 t = ptExpiry - block.timestamp;

        uint256 ceilDrop = baselineRatePerSecWad * t;
        uint256 ceilingWad = ceilDrop >= ONE ? 0 : ONE - ceilDrop;
        uint256 floorDrop = maxImpliedRatePerSecWad * t;
        uint256 floorWad = floorDrop >= ONE ? 0 : ONE - floorDrop;

        if (r > ceilingWad || r < floorWad) return (0, false); // FAIL CLOSED — full stop.
        return (r, true);
    }

    /// @inheritdoc Adapter4626Base
    /// @dev Post-expiry: `true` (the redemption path needs no market
    ///      observability). Pre-expiry: require the Pendle TWAP buffer is ready
    ///      (`!increaseCardinalityRequired && oldestObservationSatisfied`) AND
    ///      the market still reports the same (sy, pt) — a cheap consistency
    ///      probe. Any call failure ⇒ `false` (fail closed).
    function _probeRealizable() internal view override returns (bool) {
        bool expired;
        try IPPrincipalTokenMinimal(pt).isExpired() returns (bool e) {
            expired = e;
        } catch {
            return false;
        }
        if (expired) return true;

        try IPPYLpOracle(pendleOracle).getOracleState(market, twapDuration) returns (
            bool increaseCardinalityRequired, uint16, bool oldestObservationSatisfied
        ) {
            if (increaseCardinalityRequired || !oldestObservationSatisfied) return false;
        } catch {
            return false;
        }

        try IPMarketMinimal(market).readTokens() returns (address sy_, address pt_, address) {
            if (sy_ != sy || pt_ != pt) return false;
        } catch {
            return false;
        }

        return true;
    }

    // -----------------------------------------------------------------
    // Family-membership machinery predicate (ESA-A2, R8/R10)
    // -----------------------------------------------------------------

    /// @notice Family-membership predicate for the curated-binding registry. The
    ///         registry (the DISCO family-keying registry — a core-workstream
    ///         contract, NOT shipped here) calls this passing the family's
    ///         CURATED SY (`boundSy`); it returns true iff `denom` is a genuine
    ///         Pendle PT that redeems into `boundSy` and was minted by an
    ///         allowlisted yield-contract factory.
    /// @dev    R10(iii) HARDENED DISCIPLINE. Every call on the untrusted `token`
    ///         (and on the factory address IT names) is a RAW `staticcall` with
    ///         an explicit `returndata.length == 32` check, decoded ONLY after
    ///         that check — NO typed interface calls, NO try/catch. A typed
    ///         `try/catch` would NOT catch a returndata-decode failure from a
    ///         malicious fallback (it only catches an outright revert), so it
    ///         gives false safety here; the length gate is the real guard. A
    ///         malformed 32-byte payload that fails `abi.decode` (dirty address
    ///         bits, a bool > 1) reverts the whole predicate — that is
    ///         fail-closed: the registry binding simply cannot complete.
    /// @param  denom   Oracle-keyed asset id of the candidate PT
    ///                 (`bytes32(uint256(uint160(token)))`).
    /// @param  boundSy the family's curated SY the PT must redeem into.
    /// @return true iff all three checks pass.
    function isMember(bytes32 denom, address boundSy) external view returns (bool) {
        address token = address(uint160(uint256(denom)));
        if (token == address(0) || boundSy == address(0)) return false;

        // (1) token.SY() must equal the curated boundSy.
        (address ptSy, bool ok1) = _staticAddr(token, abi.encodeWithSignature("SY()"));
        if (!ok1 || ptSy != boundSy) return false;

        // (2) token.factory() must be an allowlisted yield-contract factory.
        (address fac, bool ok2) = _staticAddr(token, abi.encodeWithSignature("factory()"));
        if (!ok2 || !_isAllowedFactory(fac)) return false;

        // (3) that factory must vouch for the token as a genuine PT.
        (bool member, bool ok3) = _staticBool(fac, abi.encodeWithSignature("isPT(address)", token));
        if (!ok3 || !member) return false;

        return true;
    }

    /// @dev Raw staticcall returning an address, length-gated. `ok=false` on
    ///      call failure OR any returndata length ≠ 32; decode happens only when
    ///      `ok`. See the R10(iii) note on `isMember` for why this is not
    ///      try/catch.
    function _staticAddr(address target, bytes memory cd) private view returns (address out, bool ok) {
        (bool success, bytes memory ret) = target.staticcall(cd);
        if (!success || ret.length != 32) return (address(0), false);
        return (abi.decode(ret, (address)), true);
    }

    /// @dev Raw staticcall returning a bool, length-gated (see `_staticAddr`).
    function _staticBool(address target, bytes memory cd) private view returns (bool out, bool ok) {
        (bool success, bytes memory ret) = target.staticcall(cd);
        if (!success || ret.length != 32) return (false, false);
        return (abi.decode(ret, (bool)), true);
    }

    /// @dev Membership of the template-fixed Pendle yield-contract factory
    ///      allowlist (R9-am deploy-verified tier).
    function _isAllowedFactory(address fac) private pure returns (bool) {
        return fac == FACTORY_LEGACY || fac == FACTORY_V3 || fac == FACTORY_V4 || fac == FACTORY_V5
            || fac == FACTORY_V6;
    }

    // -----------------------------------------------------------------
    // Family retirement read (DFK-11)
    // -----------------------------------------------------------------

    /// @notice Convenience expiry read for the core-side family-retirement logic
    ///         (DFK-11). Try/catch; a failure returns `true` — fail TOWARD
    ///         retired (a PT we can no longer query is treated as gone).
    function isExpired() external view returns (bool) {
        try IPPrincipalTokenMinimal(pt).isExpired() returns (bool e) {
            return e;
        } catch {
            return true;
        }
    }

    // -----------------------------------------------------------------
    // IOracleSource metadata
    // -----------------------------------------------------------------

    /// @inheritdoc Adapter4626Base
    /// @dev 4 = expiry-series discount (0=UniV3, 1=Chainlink, 2=Curve,
    ///      3=ERC-4626 share-unwrap).
    function sourceKind() external pure override returns (uint8) {
        return 4;
    }

    /// @inheritdoc Adapter4626Base
    /// @dev A PT adapter is authoritative for its asset (its underlying leg is
    ///      itself an LP-primary source).
    function canBePrimary() external pure override returns (bool) {
        return true;
    }
}
