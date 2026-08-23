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
///           rival curators crank laggards; ranking reads settled only.
///         - HP-3: redemption = in-place swap. The redemption engine delivers
///           lender CDT and takes venue USDC; the vault's position is NOT
///           closed — received CDT tops up the buffer and re-converts to
///           venue USDC when transmuter inventory recovers (vault-permitted
///           direction).
interface ICuratorVault /* is IERC4626 */ {
    // ---------------- protocol payment (HP-30/34/38c) ----------------

    /// @notice Realize gains since the last settlement snapshot and transfer
    ///         declaredRate × realizedGain in CDT to the RevenueDistributor,
    ///         then registry.recordPayment. Permissionless. No-op (returns 0)
    ///         when realized gain is zero or negative.
    function settleProtocolPayment() external returns (uint256 paidCdt);

    /// @notice Pending (accrued-but-unsettled) payment — VIEW ONLY, for UIs.
    ///         NEVER used for ranking (HP-38b withdrawn: accrued is a claim,
    ///         settled is a fact).
    function pendingProtocolPayment() external view returns (uint256);

    // ---------------- redemption hook (HP-3, engine-only) ----------------

    /// @notice In-place swap executed by the redemption engine: pulls up to
    ///         `usdcRequested` of venue/buffer USDC to `lender`, receives
    ///         `cdtIn` CDT into the vault buffer. Returns the USDC actually
    ///         served (partial fills allowed — under-serving is safe;
    ///         repeated failure to serve while low-ranked is the slash
    ///         condition, adjudicated by the engine). Auth: engine only.
    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address lender)
        external
        returns (uint256 usdcServed);

    /// @notice Instantly-serveable USDC (buffer-adjacent + venue instant
    ///         liquidity) — the declared instant-liquidity fraction made
    ///         queryable (HP-39); feeds the system withdrawal-capacity UI.
    function instantLiquidity() external view returns (uint256);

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
