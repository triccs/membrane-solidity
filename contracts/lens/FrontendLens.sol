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
            uint64 onboarding_window_end
        );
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

/// @title  ILtvDiscoSkinViews
/// @notice Minimal read slice of `contracts/LtvDisco.sol` for the HP-40
///         skin-in-the-game metric (W5). `backingDeposits` is the auto-generated
///         getter for the public `mapping(bytes32 => BackingDeposit)`
///         (LtvDisco.sol:294); tuple order mirrors the struct at
///         LtvDisco.sol:161-170. Reading via public getters keeps the
///         size-constrained LtvDisco (EIP-170 trio) from carrying extra bytecode.
interface ILtvDiscoSkinViews {
    function managedDepositKeysLength(address manager) external view returns (uint256);
    function managedDepositKeysAt(address manager, uint256 i) external view returns (bytes32);
    function depositBalanceOf(bytes32 depositKey) external view returns (uint256);
    function backingDeposits(bytes32 key)
        external
        view
        returns (
            address user,
            address manager,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
}

/// @title  ILtvDiscoClaimViews
/// @notice Minimal read slice of `contracts/LtvDisco.sol` needed to mirror
///         `_claimRevenueInternal` STEP 1-4.5 (LtvDisco.sol:1343-1521) as a
///         pure view. Every member is a public getter on the real LtvDisco
///         (line refs inline); reading them keeps the size-constrained
///         LtvDisco (EIP-170 trio) from carrying a bespoke preview entrypoint.
interface ILtvDiscoClaimViews {
    function assetTotalVT(bytes32 asset) external view returns (uint256); // LtvDisco.sol:349
    function revenuePoolOf(bytes32 asset) external view returns (uint256); // :341
    function revenueClaimedOf(address user, bytes32 asset) external view returns (uint256); // :345
    function managerFee(address manager) external view returns (uint256); // :306
    function pointsSystemContract() external view returns (address); // :402
    function userDepositKeysLength(address user, bytes32 asset) external view returns (uint256); // :1871
    function userDepositKeysAt(address user, bytes32 asset, uint256 i) external view returns (bytes32); // :1867
    /// @dev auto-getter for `mapping(bytes32 => BackingDeposit)` (:294); tuple
    ///      order mirrors the struct at LtvDisco.sol:161-170.
    function backingDeposits(bytes32 key)
        external
        view
        returns (
            address user,
            address manager,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
    function affiliateCountOf(address user) external view returns (uint256); // :2281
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

/// @title  ICuratorVaultNetViews
/// @notice Minimal read slice of `contracts/vaults/CuratorVault.sol` needed to
///         mirror `settleProtocolPayment` (:509-643) as a pure view. All public
///         getters; line refs inline.
interface ICuratorVaultNetViews {
    function previewRedeem(uint256 shares) external view returns (uint256); // OZ ERC4626
    function totalSupply() external view returns (uint256); // OZ ERC20
    function totalAssets() external view returns (uint256); // CuratorVault.sol:355
    function lastSettledAssets() external view returns (uint256); // :166
    function curator() external view returns (address); // :122
    function curatorFeeWad() external view returns (uint256); // :177
    function registry() external view returns (address); // :101 (ICuratorRegistry, ABI address)
}

/// @title  ICuratorRegistryDeclaredRateLens
/// @notice The registry's declared protocol-rate seam, exactly as CuratorVault
///         reads it (CuratorVault.sol:26-27, :515).
interface ICuratorRegistryDeclaredRateLens {
    function declaredRate(address vault) external view returns (uint256 rateWad);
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
    ///         this port has no borrow-LTV distinct from `currentMaxLTV` — the
    ///         CDP gates borrowing directly on `Collateral.currentMaxLTV`
    ///         (Cdp.sol:1047). `currentMaxLTV` therefore IS the max borrow LTV;
    ///         `tempLtv` is the bootstrap/fallback floor used in-window or when
    ///         the Disco oracle is unset. `maxThresholdToDelay` is the
    ///         liquidation-delay threshold (Collateral.AssetParams, not a
    ///         borrow gate).
    struct CollateralParams {
        bytes32 denom;
        address token; // Cdp.assetToken(denom); address(0) if unregistered
        uint256 currentMaxLTV; // live borrow-gating LTV
        uint256 tempLtv; // bootstrap / fallback LTV floor
        uint256 maxThresholdToDelay; // liquidation-delay threshold
        bool enabled; // governance enable flag
        bool isInOnboarding; // in the 90-day autonomous-onboarding window
        uint64 onboardingWindowEnd; // 0 = genesis; else window end timestamp
        bool supplyCapRegistered; // whether a supply-cap row exists on the CDP
        uint256 supplyCap; // cap ceiling (0 when unregistered)
        uint256 currentSupply; // live deposited amount (0 when unregistered)
    }

    /// @notice A live fee auction (exists == true on the Auction).
    struct LiveAuction {
        bytes32 denom;
        uint256 amount;
        uint64 startTime;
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

        (, uint256 tempLtv, uint256 maxThreshold,, bool enabled, uint64 windowEnd) = collateral.assets(denom);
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
    ///         NO on-chain reverse (address→denom) mapping exists — the CDP
    ///         stores only the forward `assetToken` map. This view reconstructs
    ///         the reverse by scanning `Collateral.assetList()` and matching
    ///         each denom's `Cdp.assetToken`. O(N) over the bounded asset set;
    ///         returns the FIRST match (denom→token is expected 1:1). A
    ///         `token == address(0)` query returns `bytes32(0)` without a scan
    ///         since unregistered denoms would spuriously match.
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

    /// @notice HP-40 skin-in-the-game metric (W5, pure visibility — no mechanism
    ///         change). A Disco manager's OWN capital in the tranches it manages
    ///         (deposits where `user == manager`), its total managed TVL, and the
    ///         ratio (WAD). "The same capital that eats collateral losses should
    ///         be visible" to the depositors trusting its LTV — and, per HP-41,
    ///         its cap votes. Iterates the manager's bounded managed-deposit set
    ///         (capped per LTV-Mn, so this stays O(bounded)). Values are
    ///         post-slash effective MBRN via `depositBalanceOf`.
    /// @return ownCapital   effective MBRN the manager beneficially owns.
    /// @return managedTvl   effective MBRN across all deposits it manages.
    /// @return skinRatioWad ownCapital / managedTvl in 1e18 WAD (0 if TVL == 0).
    function managerSkin(address disco, address manager)
        external
        view
        returns (uint256 ownCapital, uint256 managedTvl, uint256 skinRatioWad)
    {
        ILtvDiscoSkinViews d = ILtvDiscoSkinViews(disco);
        uint256 n = d.managedDepositKeysLength(manager);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 key = d.managedDepositKeysAt(manager, i);
            (address user,,,,,,, bool exists) = d.backingDeposits(key);
            if (!exists) continue;
            uint256 val = d.depositBalanceOf(key);
            managedTvl += val;
            if (user == manager) ownCapital += val;
        }
        // Floor division ⇒ understatement-safe (never over-reports skin).
        skinRatioWad = managedTvl == 0 ? 0 : (ownCapital * 1e18) / managedTvl;
    }

    // -----------------------------------------------------------------
    // LtvDisco claim preview (total APR incl. the fee-sacrifice boost)
    // -----------------------------------------------------------------

    /// @notice Exact dry-run of `LtvDisco.claimRevenueForUser(user, asset)`:
    ///         what `user` would receive right now, split into the manager,
    ///         affiliate, and depositor legs, plus the total fee sacrificed
    ///         back into the asset's revenue pool (the "give up fees to boost
    ///         others' yield" leg — the boost half of the frontend APR).
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. This is a byte-faithful mirror of
    ///         `_claimRevenueInternal` STEP 1-4.5 (LtvDisco.sol:1343-1521) with
    ///         `maxClaim` unbounded (the public claim path passes no top-up
    ///         bound). Same math primitive (`MembraneMath.mulRatio`, floor),
    ///         same order of operations, same DECIMAL_FRACTIONAL scale.
    ///
    ///         EXACTNESS NOTES:
    ///           - `userVt` is the RAW `Σ backingDeposits[key].vaultTokens` over
    ///             the user's deposit keys — this equals `_userVtFor`
    ///             (LtvDisco.sol:1908, the raw `_userVtTotal` aggregate) in every
    ///             consistent state, and is deliberately NOT the slash-adjusted
    ///             `depositBalanceOf`/`userBalanceOf` (:1850-1861) which layer
    ///             `_effectiveBalance` on top. The mutating claim uses the raw
    ///             value, so this preview does too.
    ///           - fee-sacrifice per leg reads `sacrificeRatioWad(actor, class)`
    ///             from `pointsSystemContract` exactly like `_sacrificeOf`
    ///             (:1330-1338); 0 when points is unwired.
    /// @return grossShare      claimable pool slice = pool·userVt/totalVT − claimed.
    /// @return managerFees     Σ manager PAYOUTS (post-RiskManager-sacrifice).
    /// @return affiliateFees   Σ affiliate PAYOUTS (post-Lender-sacrifice).
    /// @return userPayout      depositor residual PAYOUT (post-Lender-sacrifice).
    /// @return sacrificedTotal Σ forgone across all three legs (folded into
    ///                         `revenuePoolOf[asset]` by the real claim's STEP 4.5).
    ///                         Invariant: grossShare == managerFees + affiliateFees
    ///                         + userPayout + sacrificedTotal.
    function previewClaimRevenue(address disco, address user, bytes32 asset)
        external
        view
        returns (
            uint256 grossShare,
            uint256 managerFees,
            uint256 affiliateFees,
            uint256 userPayout,
            uint256 sacrificedTotal
        )
    {
        ILtvDiscoClaimViews d = ILtvDiscoClaimViews(disco);

        // [STEP 1] user share (LtvDisco.sol:1347-1366; maxClaim unbounded).
        uint256 totalVt = d.assetTotalVT(asset);
        if (totalVt == 0) return (0, 0, 0, 0, 0);

        uint256 nKeys = d.userDepositKeysLength(user, asset);
        uint256 userVt;
        for (uint256 i = 0; i < nKeys; ++i) {
            (,,,, uint256 vt,,,) = d.backingDeposits(d.userDepositKeysAt(user, asset, i));
            userVt += vt;
        }
        if (userVt == 0) return (0, 0, 0, 0, 0);

        uint256 claimed;
        {
            uint256 share = MembraneMath.mulRatio(d.revenuePoolOf(asset), userVt, totalVt);
            uint256 already = d.revenueClaimedOf(user, asset);
            if (share <= already) return (0, 0, 0, 0, 0);
            claimed = share - already; // maxClaim unbounded ⇒ no cap
        }
        grossShare = claimed;

        address ps = d.pointsSystemContract();

        // [STEP 2] per-deposit manager fee; payout reduced by RiskManager sacrifice.
        uint256 managerTaken;
        for (uint256 i = 0; i < nKeys; ++i) {
            (, address mgr,,, uint256 vt,,,) = d.backingDeposits(d.userDepositKeysAt(user, asset, i));
            if (mgr == address(0)) continue;
            uint256 feeBps = d.managerFee(mgr);
            if (feeBps == 0) continue;
            uint256 perDepShare = MembraneMath.mulRatio(claimed, vt, userVt);
            uint256 fee = MembraneMath.mulRatio(perDepShare, feeBps, MembraneConstants.DECIMAL_FRACTIONAL);
            if (fee == 0) continue;
            managerTaken += fee;
            uint256 payout = fee
                - MembraneMath.mulRatio(
                    fee, _discoSacrifice(ps, mgr, PointsSystem.Class.RiskManager), MembraneConstants.DECIMAL_FRACTIONAL
                );
            managerFees += payout;
            sacrificedTotal += fee - payout;
        }

        // [STEP 3] affiliate equal-split; per-affiliate Lender sacrifice.
        uint256 affiliateTaken;
        {
            uint256 m = d.affiliateCountOf(user);
            (,,,,,,, uint256 affiliateFee,) = d.config();
            if (m > 0 && affiliateFee > 0) {
                uint256 affPool = MembraneMath.mulRatio(claimed, affiliateFee, MembraneConstants.DECIMAL_FRACTIONAL);
                if (affPool > 0) {
                    uint256 each = affPool / m;
                    for (uint256 i = 0; i < m; ++i) {
                        if (each == 0) break;
                        (address aff,,,) = d.affiliateAt(user, i);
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

        // [STEP 4] residual to user; reduced by the user's Lender sacrifice.
        uint256 userAmount =
            claimed > managerTaken + affiliateTaken ? claimed - managerTaken - affiliateTaken : 0;
        userPayout = userAmount
            - MembraneMath.mulRatio(
                userAmount, _discoSacrifice(ps, user, PointsSystem.Class.Lender), MembraneConstants.DECIMAL_FRACTIONAL
            );
        sacrificedTotal += userAmount - userPayout;
        // [STEP 4.5] the real claim folds `sacrificedTotal` into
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
    // CuratorVault net-of-pending redeem preview (withdrawable amount)
    // -----------------------------------------------------------------

    /// @notice `previewRedeem(shares)` net of the protocol+curator fee legs that
    ///         the next permissionless `settleProtocolPayment` will strip out of
    ///         `totalAssets`. A raw `previewRedeem` OVERSTATES the withdrawable
    ///         amount because the unsettled realized gain still backs the share
    ///         price at settle time; this nets both unsettled legs.
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
    ///         from parity audits. `pendingProtocolCut` mirrors the cut math in
    ///         `settleProtocolPayment` (CuratorVault.sol:511-523) EXACTLY —
    ///         `gain = zeroFloorSub(totalAssets, lastSettledAssets)`,
    ///         `protocolPay = gain·declaredRate/WAD`,
    ///         `curatorPay = curator==0 ? 0 : gain·curatorFeeWad/WAD` capped at
    ///         `gain − protocolPay` — then takes the shares' pro-rata floor slice
    ///         `(protocolPay+curatorPay)·shares/totalSupply`. Same floor
    ///         primitive (`MembraneMath.mulRatio` == OZ `mulDiv`).
    ///
    ///         The name `pendingProtocolCut` is retained for the frontend, but it
    ///         INCLUDES the curator leg: both are unsettled `curatorFeeWad`/
    ///         `declaredRate` shares of the SAME realized gain, and both leave
    ///         `totalAssets` on settle, so a "withdrawable now" figure must net
    ///         both. `netAssets = grossAssets − pendingProtocolCut` (zero-floored).
    ///
    ///         DELIBERATE, DOCUMENTED DIVERGENCES (the view is conservative — it
    ///         never OVER-states the withdrawable amount — except case 1):
    ///           1. Reads the currently-stored `curatorFeeWad`; it does NOT
    ///              simulate `_applyPendingCuratorFee` (:692-699). If a curator-
    ///              fee INCREASE has matured but not been applied, the real settle
    ///              charges the higher fee, so this view under-states the cut
    ///              (over-states `netAssets`) until someone calls `applyCuratorFee`.
    ///           2. Does NOT model the fee-sacrifice retention on the curator/
    ///              affiliate legs (:577-608): with a nonzero `sacrificeRatioWad`
    ///              part of the curator leg stays in the vault, so the real settle
    ///              removes LESS than `pendingProtocolCut` ⇒ this view under-states
    ///              `netAssets` (conservative).
    ///           3. Does NOT model a partial-liquidity settle (:530-537): if
    ///              instant liquidity is short the settle defers part of the cut ⇒
    ///              again removes less now ⇒ conservative.
    ///           4. Uses a first-order pro-rata slice `cut·shares/totalSupply`
    ///              (floor). Because ERC4626 `previewRedeem` divides by
    ///              `totalSupply + 10**_decimalsOffset` (virtual shares) rather
    ///              than `totalSupply`, `netAssets` is not bit-identical to a
    ///              post-settle `previewRedeem`; it under-states it by a bounded
    ///              rounding amount (a few wei at realistic supply). Conservative.
    /// @return grossAssets       `vault.previewRedeem(shares)` (pre-settle).
    /// @return pendingProtocolCut shares' pro-rata slice of the unsettled
    ///                            protocol+curator legs (floor).
    /// @return netAssets         `grossAssets − pendingProtocolCut` (zero-floored).
    function curatorVaultNetRedeem(address vault, uint256 shares)
        external
        view
        returns (uint256 grossAssets, uint256 pendingProtocolCut, uint256 netAssets)
    {
        ICuratorVaultNetViews v = ICuratorVaultNetViews(vault);
        grossAssets = v.previewRedeem(shares);

        uint256 ts = v.totalSupply();
        if (ts == 0) return (grossAssets, 0, grossAssets);

        // Mirror settleProtocolPayment's cut math (CuratorVault.sol:511-523).
        uint256 totalCut;
        {
            uint256 ta = v.totalAssets();
            uint256 last = v.lastSettledAssets();
            if (ta > last) {
                uint256 gain = ta - last; // _zeroFloorSub
                uint256 rate = ICuratorRegistryDeclaredRateLens(v.registry()).declaredRate(vault);
                uint256 protocolPay = MembraneMath.mulRatio(gain, rate, MembraneConstants.DECIMAL_FRACTIONAL);
                uint256 curatorPay = v.curator() == address(0)
                    ? 0
                    : MembraneMath.mulRatio(gain, v.curatorFeeWad(), MembraneConstants.DECIMAL_FRACTIONAL);
                uint256 cap = gain - protocolPay;
                if (curatorPay > cap) curatorPay = cap;
                totalCut = protocolPay + curatorPay;
            }
        }

        // Pro-rata floor slice: (protocolPay + curatorPay)·shares/totalSupply.
        pendingProtocolCut = MembraneMath.mulRatio(totalCut, shares, ts);
        netAssets = grossAssets > pendingProtocolCut ? grossAssets - pendingProtocolCut : 0;
    }

    /// @dev Linear membership test over a small bounded array.
    function _contains(bytes32[] memory arr, bytes32 v) internal pure returns (bool) {
        for (uint256 i = 0; i < arr.length; i++) {
            if (arr[i] == v) return true;
        }
        return false;
    }
}
