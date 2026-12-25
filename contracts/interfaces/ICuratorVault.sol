// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICuratorVault
/// @notice The curator layer's vault surface (honey-pot memo; MetaMorpho-
///         shaped per docs/CURATOR-LAYER-MAPPING.md — reimplemented, not
///         forked; no GPL code). An ERC-4626 vault whose "markets" are
///         protocol venue wrappers (existing DeploymentVault instances),
///         keyed by venue ADDRESS. PORT-ONLY.
///
///         Adopted shapes (mapping memo): owner/curator/allocator/guardian
///         role square with pending-value timelocks (guardian = revoke-only);
///         supplyQueue (routing preference) vs withdrawQueue (canonical
///         position set, totalAssets sums over it); net-zero reallocate;
///         per-venue timelocked caps; split-direction rounding; virtual-
///         shares inflation defense.
///
///         Design anchors:
///         - HP-11: buffer held as CDT (instance parameter; serves RepayCdp
///           intents, CDT exits, redemption settlements).
///         - HP-30/34: standardized profit tracker — yield recognized only on
///           REALIZED, withdrawable share-price gains vs the last settlement
///           snapshot (zeroFloorSub shape: no charge on loss, losses still
///           liquidate). Tracking is on-chain and template-standardized;
///           offchain venues are disallowed (HP-34).
///         - HP-38c: settleProtocolPayment is PERMISSIONLESSLY callable —
///           rival curators can checkpoint and settle laggards.
///         - HP-3: redemption = in-place swap. The redemption engine delivers
///           lender CDT and takes venue USDC; the vault's position is NOT
///           closed — received CDT tops up the buffer and re-converts to
///           venue USDC when transmuter inventory recovers (vault-permitted
///           direction).
interface ICuratorVault {
    /* is IERC4626 */
    // ---------------- protocol payment (HP-30/34/38c) ----------------

    /// @notice Checkpoint the vault's time-segmented APR allowance, realize
    ///         gains since the last settlement snapshot, and transfer the
    ///         payable protocol leg in CDT to the RevenueDistributor before
    ///         registry.recordPayment. The recognized leg is
    ///         `min(checkpointed allowance, gain)`; unused allowance carries,
    ///         while any liquidity shortfall becomes arrears after being
    ///         consumed once. Permissionless. A zero-gain call may still settle
    ///         arrears without consuming allowance.
    function settleProtocolPayment() external returns (uint256 paidCdt);

    // `pendingProtocolPayment()` retired to VaultLens
    // (docs/LENS-MIGRATION-MAP.md, wave 1) — display-only, no on-chain
    // consumer; never used for ranking (HP-38b withdrawn).

    // ---------------- redemption hook (HP-3, engine-only) ----------------

    /// @notice In-place swap executed by the redemption engine. The request and
    ///         return use native paired-token units; `cdtIn` is the matching
    ///         canonical 18-decimal allocation. A partial fill pulls only its
    ///         proportional canonical CDT. Under-service leaves CDT for refund;
    ///         exact child-venue failures use the vault's venue-keyed retry.
    ///         `usdcMissed` is what the vault reached and could not deliver.
    ///         It leaves out money in venues the call had no gas to reach.
    ///         Auth: engine only.
    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address settlementReceiver)
        external
        returns (uint256 usdcServed, uint256 usdcMissed);

    /// @notice Instantly-serveable USDC (buffer-adjacent + venue instant
    ///         liquidity) — the declared instant-liquidity fraction made
    ///         queryable (HP-39); feeds the system withdrawal-capacity UI.
    function instantLiquidity() external view returns (uint256);

    /// @notice Earliest timestamp at which redemption may retry `venue` after
    ///         that exact child venue reverted or returned malformed data.
    ///         Zero, or a timestamp at/before `block.timestamp`, means the
    ///         venue is not currently skipped. The state is CuratorVault-local
    ///         and never excludes the outer vault from the redemption ladder.
    function venueRedemptionRetryAt(address venue) external view returns (uint64);

    // ---------------- buffer (HP-11) ----------------

    /// @notice CDT buffer balance and target fraction (instance parameter,
    ///         priced by deposit competition).
    function bufferBalance() external view returns (uint256);
    function bufferTargetWad() external view returns (uint256);

    /// @notice Re-convert buffer CDT above target into venue USDC via the
    ///         vault-permitted transmuter direction, budgeted by the draw
    ///         tracker (HP-23). Permissionless crank.
    function rebalanceBuffer() external;

    // ---------------- venue management (MetaMorpho shapes) ----------------

    function supplyQueue(uint256 i) external view returns (address venue);
    function withdrawQueue(uint256 i) external view returns (address venue);

    /// @notice `.length` companions for the index-only queue auto-getters —
    ///         the lens layer's enumeration handle (docs/LENS-MIGRATION-MAP.md).
    function supplyQueueLength() external view returns (uint256);
    function withdrawQueueLength() external view returns (uint256);

    function venueCap(address venue) external view returns (uint256);
}
