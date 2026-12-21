// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "../lib/Math.sol";
import {MembraneConstants} from "../lib/Constants.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";

/// @title  ICollateralViews
/// @notice Minimal read slice of `contracts/Collateral.sol`. Only the public
///         views the lens aggregates are declared. `assets(...)` is the
///         auto-generated getter for the public `mapping(bytes32 => AssetParams)`
///         (Collateral.sol:62); the tuple order mirrors the struct fields at
///         Collateral.sol:45-52.
interface ICollateralViews {
    function assetList() external view returns (bytes32[] memory);
    function assetCount() external view returns (uint256);
    function assets(bytes32 denom)
        external
        view
        returns (
            bytes32 denom_,
            uint256 temp_ltv,
            uint256 max_threshold_to_delay,
            address oracle_source,
            bool enabled,
            uint64 onboarding_window_end,
            uint256 max_ltv_cap
        );
    function noDelay(bytes32 asset) external view returns (bool);
    function currentMaxLTV(bytes32 asset) external view returns (uint256);
    function isAssetInOnboarding(bytes32 asset) external view returns (bool);
}

/// @title  ICdpViews
/// @notice Minimal read slice of `contracts/Cdp.sol`. The CDP is the sole
///         owner of the denom→ERC20 registry and the per-denom supply-cap
///         bookkeeping (Cdp.sol:387, 214-219, 282-283). Declared as `address`
///         where Cdp returns `IERC20` — ABI-identical (both 20-byte words).
interface ICdpViews {
    /// @notice Cdp.assetToken (Cdp.sol:387). `address(0)` ⇒ denom has no ERC20
    ///         registered yet (deposits revert with `UnregisteredCollateral`).
    function assetToken(bytes32 denom) external view returns (address);

    /// @notice Cdp.supplyCapIndex (Cdp.sol:283). 1-based index into
    ///         `supplyCaps`; `0` ⇒ no cap registered for `denom`.
    function supplyCapIndex(bytes32 denom) external view returns (uint256);

    /// @notice Cdp.supplyCaps public array getter (Cdp.sol:282, struct at
    ///         Cdp.sol:214-219). `current` is the live deposited amount for
    ///         the denom; `cap` is the ceiling.
    function supplyCaps(uint256 index)
        external
        view
        returns (bytes32 asset_denom, uint256 cap, uint256 current, uint256 debt_total);
}

/// @title  IAuctionViews
/// @notice Minimal read slice of `contracts/Auction.sol`. `feeAuctions` is the
///         public `mapping(bytes32 => FeeAuction)` (Auction.sol:215); tuple
///         order mirrors the struct at Auction.sol:154-159.
interface IAuctionViews {
    function feeAuctions(bytes32 denom)
        external
        view
        returns (bytes32 auctionAssetDenom, uint256 auctionAssetAmount, uint64 auctionStartTime, bool exists);
}

/// @title  ICuratorRegistryViews
/// @notice Minimal read slice of `contracts/CuratorRegistry.sol`. `allVaults`
///         is the auto-generated getter for the public `address[]`
///         (CuratorRegistry.sol:226) that `list()` appends to
///         (CuratorRegistry.sol:364); `allVaultsLength`
///         (CuratorRegistry.sol:650-652) is its length view. There is NO
///         de-list path in the registry, so the pair is the canonical
///         enumeration of every vault ever listed.
interface ICuratorRegistryViews {
    function allVaults(uint256 index) external view returns (address);
    function allVaultsLength() external view returns (uint256);
}

/// @title  ICuratorVaultViews
/// @notice Minimal read slice of `contracts/vaults/CuratorVault.sol` for the
///         lender withdrawal-capacity panel. `totalAssets`
///         (CuratorVault.sol:317, ERC-4626) is the full claim base;
///         `instantLiquidity` (CuratorVault.sol:580) is idle + CDT buffer +
///         Σ `_venueMaxWithdraw(venue)` over the withdraw queue
///         (CuratorVault.sol:880-888) — i.e. what a lender can pull THIS
///         block; `bufferBalance` (CuratorVault.sol:588) is the CDT buffer
///         component alone.
interface ICuratorVaultViews {
    function totalAssets() external view returns (uint256);
    function instantLiquidity() external view returns (uint256);
    function bufferBalance() external view returns (uint256);
}

/// @title  ILtvDiscoClaimViews
/// @notice Minimal read slice of `contracts/LtvDisco.sol` needed to mirror
///         `_claimRevenueInternal` STEP 1-4.5 (LtvDisco.sol:1343-1521) as a
///         pure view. Every member is a public getter on the real LtvDisco
///         (line refs inline); reading them keeps the size-constrained
///         LtvDisco (EIP-170 trio) from carrying a bespoke preview entrypoint.
interface ILtvDiscoClaimViews {
    /// @dev Q83: gross CDT `user` can claim under `asset` right now — Σ over
    ///      the user's deposits of `vt × (slot.revPerVt − snapshot)`. Revenue
    ///      is split per LTV slot, so the old `pool·userVt/totalVT − claimed`
    ///      read from three getters cannot reproduce it.
    function pendingRevenueOf(address user, bytes32 asset) external view returns (uint256);
    function pointsSystemContract() external view returns (address);
    function userDepositKeysLength(address user, bytes32 asset) external view returns (uint256); // :1871
    function userDepositKeysAt(address user, bytes32 asset, uint256 i) external view returns (bytes32); // :1867
    /// @dev auto-getter for `mapping(bytes32 => BackingDeposit)` (:294); tuple
    ///      order mirrors the struct at LtvDisco.sol (the `manager` field is
    ///      DELETED per §6 RULED 2026-08-23).
    function backingDeposits(bytes32 key)
        external
        view
        returns (
            address user,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
    function affiliateCountOf(address user) external view returns (uint256); // :2281
    /// @dev R77: when `user`'s affiliates were last paid out of a claim on `asset`.
    function affiliatePaidAt(address user, bytes32 asset) external view returns (uint64);
    /// @dev `affiliateAt` (:2285) returns the `AffiliateData` struct (:175-181);
    ///      the flat tuple below is ABI-identical (value-type fields).
    function affiliateAt(address user, uint256 i)
        external
        view
        returns (address affiliateAddress, uint256 affiliateFee, uint256 timeAffiliated, bytes32 label);
    /// @dev auto-getter for the public `Config config` (:260); the 8th field
    ///      (`affiliateFee`) is the STEP 3 split rate. Struct at :248-257.
    function config()
        external
        view
        returns (
            uint256 minimumDeposit,
            uint256 unstakingPeriod,
            uint256 unstakeExecutionWindow,
            uint256 ltvSwitchingPeriod,
            uint256 ltvSwitchingExecutionWindow,
            uint256 managerFeeChangePeriod,
            uint256 managerFeeChangeExecutionWindow,
            uint256 affiliateFee,
            uint256 maxManagementFee
        );
}

/// @title  FrontendLens
/// @notice PORT-ONLY read-only aggregator. Gives the membrane-app EVM frontend
///         a one-call surface for (1) the full collateral basket + its live
///         params (resurrects the `getBasket` Mint/vault stub) and (2) the set
///         of live fee auctions (replaces `AuctionStarted` event reconstruction).
/// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded from
///         parity audits (same treatment as the founder vest). This contract:
///           - holds NO mutable state (only the three immutable addresses it
///             reads),
///           - makes NO privileged / state-mutating external calls (every hop
///             is a `view`),
///           - invents NO parallel registry — it reuses the canonical mappings
///             on Collateral / Cdp / Auction.
///
///         Data sourcing (contract:line):
///           - denom set ...... Collateral.assetList()            (Collateral.sol assetList view)
///           - token .......... Cdp.assetToken(denom)             (Cdp.sol:387)
///           - currentMaxLTV .. Collateral.currentMaxLTV(denom)   (Collateral.sol:301)
///           - tempLtv ........ Collateral.assets(denom).temp_ltv (Collateral.sol:47)
///           - supply cap/live  Cdp.supplyCaps[idx]               (Cdp.sol:214-219)
///           - onboarding ..... Collateral.isAssetInOnboarding    (Collateral.sol:323)
///           - fee auctions ... Auction.feeAuctions(denom)        (Auction.sol:215)
///           - borrowed ....... Cdp.supplyCaps[idx].debt_total    (Cdp.sol:214-219)
///           - vault set ...... CuratorRegistry.allVaults[]       (CuratorRegistry.sol:226, 650)
///           - vault liquidity  CuratorVault.instantLiquidity()   (CuratorVault.sol:580)
contract FrontendLens {
    // -----------------------------------------------------------------
    // Immutables — the contracts this lens reads
    // -----------------------------------------------------------------

    ICollateralViews public immutable collateral;
    ICdpViews public immutable cdp;
    IAuctionViews public immutable auction;

    /// @notice Extra denoms probed by `liveFeeAuctions` on top of the
    ///         collateral basket. Per the frontend `assetKey()` short-name
    ///         convention, CDT / MBRN fee auctions (e.g. protocol-revenue
    ///         buybacks) key off these literals. A CDT fee auction is in fact
    ///         forbidden on-chain (`Auction.CdtAuctionForbidden`), so probing
    ///         "CDT" simply returns `exists = false`; it is included for
    ///         completeness / symmetry with the frontend's probe set.
    bytes32 internal constant CDT_DENOM = bytes32("CDT");
    bytes32 internal constant MBRN_DENOM = bytes32("MBRN");

    // -----------------------------------------------------------------
    // Return types
    // -----------------------------------------------------------------

    /// @notice One row per registered collateral asset.
    /// @dev    `maxBorrowLTV` is intentionally NOT a separate stored field:
    ///         it is derived, `currentMaxLTV - MembraneConstants.BORROW_LTV_GAP`
    ///         (3pp). `currentMaxLTV` is the LIQUIDATION line; the CDP gates
    ///         `increaseDebt`/`withdraw` on the derived BORROW line (Q41-W1,
    ///         `CdpInternal.insolvent(p, prices, true)`), so a UI must subtract
    ///         the gap to show borrow capacity.
    ///         `tempLtv` is the bootstrap/fallback floor used in-window or when
    ///         the Disco oracle is unset. `maxThresholdToDelay` is the
    ///         liquidation-delay threshold (Collateral.AssetParams, not a
    ///         borrow gate).
    struct CollateralParams {
        bytes32 denom;
        address token; // Cdp.assetToken(denom); address(0) if unregistered
        uint256 currentMaxLTV; // live liquidation LTV (borrow line = this - BORROW_LTV_GAP)
        uint256 tempLtv; // bootstrap / fallback LTV floor
        uint256 maxThresholdToDelay; // liquidation-delay threshold
        bool enabled; // governance enable flag
        bool isInOnboarding; // in the 90-day autonomous-onboarding window
        uint64 onboardingWindowEnd; // 0 = genesis; else window end timestamp
        bool supplyCapRegistered; // whether a supply-cap row exists on the CDP
        uint256 supplyCap; // cap ceiling (0 when unregistered)
        uint256 currentSupply; // live deposited amount (0 when unregistered)
        // Immutable LTV cap (owner-ruled 2026-09-19) and the delay class it
        // derives: cap > 90% ⇒ NO liquidation-delay window. A position holds
        // delayed OR no-delay collateral, never both. UIs gate the deposit
        // picker on `noDelay` and show the cap as the listing's risk tier.
        uint256 maxLtvCap;
        bool noDelay;
    }

    /// @notice A live fee auction (exists == true on the Auction).
    struct LiveAuction {
        bytes32 denom;
        uint256 amount;
        uint64 startTime;
    }

    /// @notice Raw per-collateral borrow-utilization INPUTS. Additive companion
    ///         to `CollateralParams`, which surfaces `supplyCap`/`currentSupply`
    ///         but omits `debt_total` — the numerator the frontend needs.
    /// @dev    Deliberately NO ratio field: the repo convention (see
    ///         Transmuter.sol:3085, "Utilization is computed by the caller") is
    ///         to return numerator and denominator and let the client divide, so
    ///         no rounding mode is baked into the read surface. The two ratios
    ///         the frontend builds from this row are
    ///         `debtTotal / currentSupply` (borrow utilization of the deposited
    ///         base) and `currentSupply / supplyCap` (cap headroom).
    struct CollateralUtilization {
        bytes32 denom;
        uint256 currentSupply; // Cdp.supplyCaps[idx].current — deposited collateral
        uint256 debtTotal; // Cdp.supplyCaps[idx].debt_total — principal borrowed against it
        uint256 supplyCap; // Cdp.supplyCaps[idx].cap — the ceiling
        bool supplyCapRegistered; // false ⇒ the three amounts above are all 0 by absence
    }

    /// @notice Lender withdrawal capacity for one CuratorVault.
    /// @dev    `ok == false` ⇒ at least one of the three reads reverted and ALL
    ///         three amounts are left at 0. A single sick vault must not poison
    ///         the whole dashboard call, so the amounts are conservative-zero
    ///         rather than partial (never over-states serveable liquidity).
    struct VaultLiquidity {
        address vault;
        uint256 totalAssets; // ERC-4626 total claim base (CuratorVault.sol:317)
        uint256 instantLiquidity; // serveable THIS block (CuratorVault.sol:580)
        uint256 bufferBalance; // CDT buffer component (CuratorVault.sol:588)
        bool ok; // all three reads succeeded
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @param collateral_ Collateral contract (asset registry + LTV).
    /// @param cdp_        Cdp contract (denom→ERC20 + supply caps).
    /// @param auction_    Auction contract (fee-auction registry).
    /// @dev   CapController is intentionally NOT a dependency — it is a
    ///        CDT-LP allocation-cap controller for the Transmuter, not the
    ///        per-collateral supply-cap registry (that lives on the CDP).
    constructor(address collateral_, address cdp_, address auction_) {
        collateral = ICollateralViews(collateral_);
        cdp = ICdpViews(cdp_);
        auction = IAuctionViews(auction_);
    }

    // -----------------------------------------------------------------
    // Collateral params
    // -----------------------------------------------------------------

    /// @notice Full per-asset collateral params for every registered asset in
    ///         `Collateral.assetList()`. One call to rebuild the frontend Mint
    ///         tables / vault summaries.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits.
    ///
    ///         GAS: O(N) with ~5 external `view` hops per asset. `assetList`
    ///         is bounded to ≈50 assets over the protocol lifetime
    ///         (Collateral.sol:72-74), so a full read stays well within any
    ///         RPC `eth_call` budget. For paranoia at large N, use
    ///         `getCollateralParamsRange` to page.
    function getAllCollateralParams() external view returns (CollateralParams[] memory out) {
        bytes32[] memory denoms = collateral.assetList();
        out = new CollateralParams[](denoms.length);
        for (uint256 i = 0; i < denoms.length; i++) {
            out[i] = _paramsFor(denoms[i]);
        }
    }

    /// @notice Paginated variant of `getAllCollateralParams`. Reads
    ///         `[start, start + count)` clamped to `assetCount()`. A gas-bounded
    ///         fallback for hypothetically large asset counts.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits.
    function getCollateralParamsRange(uint256 start, uint256 count)
        external
        view
        returns (CollateralParams[] memory out)
    {
        bytes32[] memory denoms = collateral.assetList();
        uint256 n = denoms.length;
        if (start >= n) return new CollateralParams[](0);
        uint256 end = start + count;
        if (end > n) end = n;
        out = new CollateralParams[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = _paramsFor(denoms[i]);
        }
    }

    /// @dev Assemble the param row for one already-registered `denom`.
    ///      `currentMaxLTV` / `assets` never revert here because `denom` came
    ///      straight from `assetList()` (all such denoms exist).
    function _paramsFor(bytes32 denom) internal view returns (CollateralParams memory p) {
        p.denom = denom;
        p.token = cdp.assetToken(denom);
        p.currentMaxLTV = collateral.currentMaxLTV(denom);

        (, uint256 tempLtv, uint256 maxThreshold,, bool enabled, uint64 windowEnd, uint256 cap) =
            collateral.assets(denom);
        p.maxLtvCap = cap;
        p.noDelay = collateral.noDelay(denom);
        p.tempLtv = tempLtv;
        p.maxThresholdToDelay = maxThreshold;
        p.enabled = enabled;
        p.onboardingWindowEnd = windowEnd;
        p.isInOnboarding = collateral.isAssetInOnboarding(denom);

        // Supply cap: `supplyCapIndex` is 1-based (0 ⇒ unregistered).
        uint256 idx = cdp.supplyCapIndex(denom);
        if (idx != 0) {
            (, uint256 cap, uint256 current,) = cdp.supplyCaps(idx - 1);
            p.supplyCapRegistered = true;
            p.supplyCap = cap;
            p.currentSupply = current;
        }
    }

    // -----------------------------------------------------------------
    // Borrow utilization
    // -----------------------------------------------------------------

    /// @notice Raw borrow-utilization inputs for every registered asset in
    ///         `Collateral.assetList()`: deposited base, principal borrowed
    ///         against it, and the cap. One call to rebuild the frontend's
    ///         per-collateral utilization bars.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits.
    ///
    ///         ADDITIVE: `getAllCollateralParams` is unchanged. It surfaces
    ///         `supplyCap`/`currentSupply` but NOT `debt_total`, which is why
    ///         the app could not compute borrow utilization; this view adds the
    ///         missing numerator without touching the existing ABI.
    ///
    ///         Utilization is computed by the CALLER (Transmuter.sol:3085
    ///         convention) — nothing is divided on-chain.
    ///
    ///         GAS: O(N) with 2 external `view` hops per asset. `assetList` is
    ///         bounded to ≈50 assets (Collateral.sol:72-74); use
    ///         `getCollateralUtilizationRange` to page at large N.
    function getCollateralUtilization() external view returns (CollateralUtilization[] memory out) {
        bytes32[] memory denoms = collateral.assetList();
        out = new CollateralUtilization[](denoms.length);
        for (uint256 i = 0; i < denoms.length; i++) {
            out[i] = _utilizationFor(denoms[i]);
        }
    }

    /// @notice Paginated variant of `getCollateralUtilization`. Reads
    ///         `[start, start + count)` clamped to `assetList().length`.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Same pagination idiom as
    ///         `getCollateralParamsRange`: `start >= n` ⇒ empty array, an
    ///         overrunning `count` clamps to the end (never reverts).
    function getCollateralUtilizationRange(uint256 start, uint256 count)
        external
        view
        returns (CollateralUtilization[] memory out)
    {
        bytes32[] memory denoms = collateral.assetList();
        uint256 n = denoms.length;
        if (start >= n) return new CollateralUtilization[](0);
        uint256 end = start + count;
        if (end > n) end = n;
        out = new CollateralUtilization[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = _utilizationFor(denoms[i]);
        }
    }

    /// @dev Assemble the utilization row for one already-registered `denom`.
    ///      An unregistered supply cap (`supplyCapIndex == 0`) leaves all three
    ///      amounts at 0 with `supplyCapRegistered == false`, so the client can
    ///      tell "no cap row" from "cap row reading zero".
    function _utilizationFor(bytes32 denom) internal view returns (CollateralUtilization memory u) {
        u.denom = denom;

        // Supply cap: `supplyCapIndex` is 1-based (0 ⇒ unregistered).
        uint256 idx = cdp.supplyCapIndex(denom);
        if (idx != 0) {
            (, uint256 cap, uint256 current, uint256 debtTotal) = cdp.supplyCaps(idx - 1);
            u.supplyCapRegistered = true;
            u.currentSupply = current;
            u.debtTotal = debtTotal;
            u.supplyCap = cap;
        }
    }

    // -----------------------------------------------------------------
    // denom ↔ token mapping
    // -----------------------------------------------------------------

    /// @notice ERC20 token address for `denom`, or `address(0)` if the CDP has
    ///         no token registered for it.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Thin pass-through to `Cdp.assetToken`
    ///         (Cdp.sol:387) — the canonical forward mapping.
    function tokenOf(bytes32 denom) external view returns (address) {
        return cdp.assetToken(denom);
    }

    /// @notice The denom whose registered ERC20 equals `token`, or
    ///         `bytes32(0)` if none matches.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits.
    ///
    ///         Since 2026-09-17 the CDP keeps its own reverse map, keyed by
    ///         SEGMENT (`Cdp.denomOfSegment[segmentKey(token, ltvCap)]`,
    ///         enforced injective per (token, cap) by `setAssetToken`; owner
    ///         ruling 2026-09-19: an asset evolves by adding a segment at a
    ///         new cap). This view predates it and is kept for ABI stability:
    ///         it scans `Collateral.assetList()` and returns the FIRST denom
    ///         whose `Cdp.assetToken` matches — i.e. one of the token's
    ///         segments (the only one, until segments exist). O(N) over the
    ///         bounded asset set. A `token == address(0)` query returns
    ///         `bytes32(0)` without a scan since unregistered denoms would
    ///         spuriously match.
    function denomOf(address token) external view returns (bytes32) {
        if (token == address(0)) return bytes32(0);
        bytes32[] memory denoms = collateral.assetList();
        for (uint256 i = 0; i < denoms.length; i++) {
            if (cdp.assetToken(denoms[i]) == token) {
                return denoms[i];
            }
        }
        return bytes32(0);
    }

    // -----------------------------------------------------------------
    // Live fee auctions
    // -----------------------------------------------------------------

    /// @notice Every live fee auction (`exists == true`) across the collateral
    ///         basket plus the CDT / MBRN protocol denoms. Replaces the
    ///         frontend's `AuctionStarted` event reconstruction.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Probes `Auction.feeAuctions(denom)`
    ///         (Auction.sol:215) over `Collateral.assetList()` ∪ {CDT, MBRN}.
    ///         CDT/MBRN are skipped if they already appear in the basket to
    ///         avoid a duplicate row.
    function liveFeeAuctions() external view returns (LiveAuction[] memory out) {
        bytes32[] memory denoms = collateral.assetList();
        uint256 n = denoms.length;

        // Build the candidate probe set: basket + CDT + MBRN (deduped).
        bool includeCdt = !_contains(denoms, CDT_DENOM);
        bool includeMbrn = !_contains(denoms, MBRN_DENOM) && MBRN_DENOM != CDT_DENOM;
        uint256 extra = (includeCdt ? 1 : 0) + (includeMbrn ? 1 : 0);

        bytes32[] memory candidates = new bytes32[](n + extra);
        for (uint256 i = 0; i < n; i++) {
            candidates[i] = denoms[i];
        }
        uint256 k = n;
        if (includeCdt) candidates[k++] = CDT_DENOM;
        if (includeMbrn) candidates[k++] = MBRN_DENOM;

        // First pass: count live auctions to size the result array.
        uint256 liveCount = 0;
        for (uint256 i = 0; i < candidates.length; i++) {
            (,,, bool exists) = auction.feeAuctions(candidates[i]);
            if (exists) liveCount++;
        }

        // Second pass: fill.
        out = new LiveAuction[](liveCount);
        uint256 j = 0;
        for (uint256 i = 0; i < candidates.length; i++) {
            (, uint256 amount, uint64 startTime, bool exists) = auction.feeAuctions(candidates[i]);
            if (exists) {
                out[j++] = LiveAuction({denom: candidates[i], amount: amount, startTime: startTime});
            }
        }
    }

    // -----------------------------------------------------------------
    // LtvDisco claim preview (total APR incl. the fee-sacrifice boost)
    // -----------------------------------------------------------------

    /// @notice Exact dry-run of `LtvDisco.claimRevenueForUser(user, asset)`:
    ///         what `user` would receive right now, split into the affiliate
    ///         and depositor legs, plus the total fee sacrificed back into the
    ///         asset's revenue pool (the "give up fees to boost others' yield"
    ///         leg — the boost half of the frontend APR). The per-deposit
    ///         manager leg is DELETED (§6 RULED 2026-08-23).
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. This is a byte-faithful mirror of
    ///         `_claimRevenueInternal` STEP 1-4.5 (LtvDisco.sol:1343-1521) with
    ///         `maxClaim` unbounded (the public claim path passes no top-up
    ///         bound). Same math primitive (`MembraneMath.mulRatio`, floor),
    ///         same order of operations, same DECIMAL_FRACTIONAL scale.
    ///
    ///         EXACTNESS NOTES:
    ///           - STEP 1 (the gross share) is read from
    ///             `LtvDisco.pendingRevenueOf` — the SAME internal walk
    ///             (`_pendingRevenue` per deposit) the mutating claim settles
    ///             (Q83: revenue is split over the asset's LTV slots, each
    ///             deposit earns at its slot's accumulator).
    ///           - fee-sacrifice per leg reads `sacrificeRatioWad(actor, class)`
    ///             from `pointsSystemContract` exactly like `_sacrificeOf`
    ///             (:1330-1338); 0 when points is unwired.
    /// @return grossShare      claimable CDT = Σ deposits vt·(slot acc − snapshot).
    /// @return affiliateFees   Σ affiliate PAYOUTS (post-Lender-sacrifice).
    /// @return userPayout      depositor residual PAYOUT (post-Lender-sacrifice).
    /// @return sacrificedTotal Σ forgone across both legs (folded into
    ///                         `revenuePoolOf[asset]` by the real claim's STEP 3.5).
    ///                         Invariant: grossShare == affiliateFees
    ///                         + userPayout + sacrificedTotal.
    function previewClaimRevenue(address disco, address user, bytes32 asset)
        external
        view
        returns (
            uint256 grossShare,
            uint256 affiliateFees,
            uint256 userPayout,
            uint256 sacrificedTotal
        )
    {
        ILtvDiscoClaimViews d = ILtvDiscoClaimViews(disco);

        // [STEP 1] user share — settled per deposit against its LTV slot's
        // revenue accumulator (`LtvDisco._claimRevenueInternal` STEP 1).
        uint256 claimed = d.pendingRevenueOf(user, asset);
        if (claimed == 0) return (0, 0, 0, 0);
        grossShare = claimed;

        address ps = d.pointsSystemContract();

        // [STEP 2] affiliate split BY TIME AFFILIATED (R77), mirroring
        // `LtvDisco._claimRevenueInternal` STEP 2 line for line; per-affiliate
        // Lender sacrifice.
        uint256 affiliateTaken;
        {
            uint256 m = d.affiliateCountOf(user);
            (,,,,,,, uint256 affiliateFee,) = d.config();
            if (m > 0 && affiliateFee > 0) {
                uint256 affPool = MembraneMath.mulRatio(claimed, affiliateFee, MembraneConstants.DECIMAL_FRACTIONAL);
                if (affPool > 0) {
                    uint256 start = d.affiliatePaidAt(user, asset);
                    uint256 next;
                    (,, next,) = d.affiliateAt(user, 0);
                    if (next > start) start = next;
                    uint256 span = block.timestamp - start;
                    for (uint256 i = 0; i < m; ++i) {
                        address aff;
                        uint256 from = next;
                        (aff,,,) = d.affiliateAt(user, i);
                        uint256 each;
                        if (i + 1 < m) (,, next,) = d.affiliateAt(user, i + 1);
                        if (span == 0) {
                            if (i + 1 == m) each = affPool;
                        } else {
                            if (from < start) from = start;
                            uint256 to = block.timestamp;
                            if (i + 1 < m) to = next < start ? start : next;
                            if (to > from) each = MembraneMath.mulRatio(affPool, to - from, span);
                        }
                        if (each == 0) continue;
                        affiliateTaken += each;
                        uint256 affPayout = each
                            - MembraneMath.mulRatio(
                                each, _discoSacrifice(ps, aff, PointsSystem.Class.Lender), MembraneConstants.DECIMAL_FRACTIONAL
                            );
                        affiliateFees += affPayout;
                        sacrificedTotal += each - affPayout;
                    }
                }
            }
        }

        // [STEP 3] residual to user; reduced by the user's Lender sacrifice.
        uint256 userAmount =
            claimed > affiliateTaken ? claimed - affiliateTaken : 0;
        userPayout = userAmount
            - MembraneMath.mulRatio(
                userAmount, _discoSacrifice(ps, user, PointsSystem.Class.Lender), MembraneConstants.DECIMAL_FRACTIONAL
            );
        sacrificedTotal += userAmount - userPayout;
        // [STEP 3.5] the real claim folds `sacrificedTotal` into
        // `revenuePoolOf[asset]`; that mutation does not alter this split.
    }

    /// @dev Mirror of `LtvDisco._sacrificeOf` (LtvDisco.sol:1330-1338): the
    ///      fee-sacrifice election for (user, class), 0 when points is unwired.
    function _discoSacrifice(address ps, address user, PointsSystem.Class class_)
        private
        view
        returns (uint256)
    {
        if (ps == address(0)) return 0;
        return IPointsAwardable(ps).sacrificeRatioWad(user, class_);
    }

    // -----------------------------------------------------------------
    // Lender withdrawal capacity (CuratorVault)
    // -----------------------------------------------------------------

    /// @notice Withdrawal capacity for every vault the CuratorRegistry has
    ///         listed: total claim base, instantly-serveable liquidity, and the
    ///         CDT buffer inside it. One call to rebuild the frontend's lender
    ///         "can I exit?" panel.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits.
    ///
    ///         `registry` is passed per-call rather than wired as a fourth
    ///         immutable — same convention as the other explicit-target views
    ///         above. This keeps the 3-arg constructor (and therefore the
    ///         deployed ABI / `script/DeployFullSystem.s.sol:667`) untouched.
    ///
    ///         Enumeration source: `CuratorRegistry.allVaults` /
    ///         `allVaultsLength` (CuratorRegistry.sol:226, 650-652). `list()`
    ///         appends (CuratorRegistry.sol:364) and the registry has NO
    ///         de-list path, so the array is the complete listed set — entries
    ///         are never reordered or removed, which makes the pagination
    ///         indices below stable.
    ///
    ///         GAS: O(V) with 3 external `view` hops per vault, and
    ///         `totalAssets`/`instantLiquidity` each walk the vault's withdraw
    ///         queue. Use `getVaultLiquidityRange` to page.
    function getVaultLiquidity(address registry) external view returns (VaultLiquidity[] memory out) {
        ICuratorRegistryViews r = ICuratorRegistryViews(registry);
        uint256 n = r.allVaultsLength();
        out = new VaultLiquidity[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = _vaultLiquidityFor(r.allVaults(i));
        }
    }

    /// @notice Paginated variant of `getVaultLiquidity`. Reads
    ///         `[start, start + count)` clamped to `allVaultsLength()`.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. Same pagination idiom as
    ///         `getCollateralParamsRange`: `start >= n` ⇒ empty array, an
    ///         overrunning `count` clamps to the end (never reverts).
    function getVaultLiquidityRange(address registry, uint256 start, uint256 count)
        external
        view
        returns (VaultLiquidity[] memory out)
    {
        ICuratorRegistryViews r = ICuratorRegistryViews(registry);
        uint256 n = r.allVaultsLength();
        if (start >= n) return new VaultLiquidity[](0);
        uint256 end = start + count;
        if (end > n) end = n;
        out = new VaultLiquidity[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = _vaultLiquidityFor(r.allVaults(i));
        }
    }

    /// @notice Withdrawal capacity for an explicit vault set — for clients that
    ///         already know the addresses (or want a subset) and would rather
    ///         not pay for the registry walk.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. No registry membership check is performed:
    ///         a non-vault address simply comes back with `ok == false`.
    function getVaultLiquidityFor(address[] calldata vaults) external view returns (VaultLiquidity[] memory out) {
        out = new VaultLiquidity[](vaults.length);
        for (uint256 i = 0; i < vaults.length; i++) {
            out[i] = _vaultLiquidityFor(vaults[i]);
        }
    }

    /// @dev Read one vault's capacity triple, guarded. Follows the house
    ///      try/catch convention for foreign-contract view reads
    ///      (CuratorVault.sol:819-838, CuratorRegistry.sol:782-789): revert ⇒
    ///      conservative 0, never a bubbled failure. All three reads are
    ///      all-or-nothing so a partial row can never be mistaken for a real
    ///      one — `ok == false` means "unreadable", not "empty vault".
    ///
    ///      NOT gas-capped: unlike `DeploymentVaultBase.EXT_VIEW_GAS` (40k,
    ///      sized for a single wrapper read) these views walk the vault's
    ///      whole withdraw queue, so a cap would misreport healthy vaults as
    ///      `ok == false`. This is an off-chain `eth_call` surface — no
    ///      on-chain caller depends on it, so griefing has no target.
    ///
    ///      The code-length pre-check is NOT redundant with the try/catch: a
    ///      call to a code-less address succeeds with empty returndata, and the
    ///      ABI decode of that empty data reverts in THIS frame, outside the
    ///      catch. Registry-sourced addresses are always contracts, but
    ///      `getVaultLiquidityFor` takes caller-supplied ones.
    function _vaultLiquidityFor(address vault) internal view returns (VaultLiquidity memory v) {
        v.vault = vault;
        if (vault.code.length == 0) return v; // ok stays false
        ICuratorVaultViews cv = ICuratorVaultViews(vault);
        try cv.totalAssets() returns (uint256 ta) {
            try cv.instantLiquidity() returns (uint256 il) {
                try cv.bufferBalance() returns (uint256 bb) {
                    v.totalAssets = ta;
                    v.instantLiquidity = il;
                    v.bufferBalance = bb;
                    v.ok = true;
                } catch {}
            } catch {}
        } catch {}
    }

    /// @dev Linear membership test over a small bounded array.
    function _contains(bytes32[] memory arr, bytes32 v) internal pure returns (bool) {
        for (uint256 i = 0; i < arr.length; i++) {
            if (arr[i] == v) return true;
        }
        return false;
    }
}
