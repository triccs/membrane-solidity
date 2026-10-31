// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library CuratorIncentiveStorage {
    bytes32 internal constant SLOT = keccak256("membrane.curator.vault.incentives.v1");

    struct Bucket {
        uint64 epochPlusOne;
        uint256 curatorAmount;
        uint256 affiliateAmount;
    }

    struct FeeLot {
        address curator;
        address affiliate;
        uint64 epochPlusOne;
        uint256 curatorAmount;
        uint256 affiliateAmount;
    }

    struct Layout {
        address facet;
        address curator;
        address pendingCurator;
        address affiliate;
        address pendingAffiliate;
        bool curatorConsented;
        bool affiliateConsented;
        uint192 pendingCuratorFeeValue;
        uint64 pendingCuratorFeeValidAt;
        uint256 curatorFeeWad;
        uint256 affiliateShareWad;
        uint256 pendingAffiliateShareWad;
        uint64 epochZero;
        uint64 skinLastTs;
        uint256 curatorTwShares;
        uint256 feeBufferLedger;
        uint256 vestedCurator;
        uint256 vestedAffiliate;
        Bucket[4] buckets;
        mapping(address => uint256) venuePrincipal;
        uint256 totalVenuePrincipal;
        uint256 pendingLoss;
        uint256 pendingLossRatioWad;
        uint256 lossSlashBasis;
        uint256 lossSlashCumulativeLoss;
        uint256 lossSlashApplied;
        // Append-only v2 fee accounting. Indexed queues keep every operation
        // bounded while each lot snapshots the beneficiaries that earned it.
        mapping(uint256 => FeeLot) unfundedFeeLots;
        uint256 unfundedFeeHead;
        uint256 unfundedFeeTail;
        uint256 unfundedFeeTotal;
        mapping(uint256 => FeeLot) fundedFeeLots;
        uint256 fundedFeeHead;
        uint256 fundedFeeTail;
        mapping(address => uint256) fundedFeeClaimCursor;
        // Remaining curator-side cancellation for one bounded gain-reversal
        // incident. The vault-side protocol/curator ordering is intentionally
        // not selected in this storage layer.
        uint256 pendingFeeLoss;
        bool legacyFeesMigrated;
        // Snapshotted when the first loss in a pending batch is queued. Role
        // succession cannot redirect an already-realized incident.
        address pendingLossCurator;
        address pendingLossAffiliate;
        // Append-only: exact child-venue operational retry state for the
        // redemption-only drain. Never used to exclude the outer CuratorVault.
        mapping(address => uint64) venueRedemptionRetryAt;
        // Append-only: next withdrawQueue child considered by the bounded
        // redemption drain. Stored CV-locally through delegatecall so repeated
        // calls cannot strand healthy tail venues behind cheap empty heads.
        uint256 redemptionChildCursor;
        // Append-only: exact DeploymentVaultFactory lineage pinned by the
        // CuratorVaultFactory at construction. Never mutable after init.
        address deploymentVaultFactory;
        // Append-only: canonical 18-decimal value represented by one native
        // vault-asset unit. Cached from immutable token metadata at construction.
        uint256 pairedScale;
        // Append-only: sub-native curator performance fee numerator, carried
        // between settlements in WAD precision until it reaches one asset atom.
        uint256 curatorFeeRemainderWad;
        // Append-only: immutable paired-asset bond custody created by the
        // canonical CuratorVaultFactory immediately after this vault.
        address bondEscrow;
        // Append-only: monotonically increasing realized-loss incident nonce.
        // Combined with the cumulative target, this makes each escrow debit
        // exact-once without coupling identity to curator succession.
        uint256 bondLossNonce;
        // Append-only: immutable CuratorCarryLedger clone created and
        // published by the canonical CuratorVaultFactory before vault CREATE2.
        // Direct-new test fixtures retain zero and all hooks stay dormant.
        address carryLedger;
        // Append-only: next supplyQueue child considered by the bounded
        // automatic carry-deployment walk. A persistent cursor prevents a
        // reverting or gas-burning head from permanently hiding healthy tail
        // venues. Fully idle assets remain accounted by CuratorVault.
        uint256 supplyChildCursor;
        // Exact subset of CuratorVault.idleLedger left by a bounded initial
        // carry walk. Ordinary idle is not swept on a later carry ingress.
        uint256 supplyDeferredIdle;
        // Loss and capped-ratio watermarks already admitted into the bounded
        // unfunded-fee/points waterfall for the currently pending loss batch.
        // New venue losses may arrive while an older fee cancellation is being
        // paginated; these keep that delta exact without replaying prior work.
        uint256 feeLossAccounted;
        uint256 feeLossRatioAccountedWad;
        // Append-only: native paired-token decimals. `pairedScale` alone does
        // not encode whether normalization multiplies or divides once assets
        // above 18 decimals are admitted.
        uint8 pairedDecimals;
        // Append-only optional keeper reserve custody. Zero for direct-new
        // vaults, whose funding path is deliberately unavailable.
        address keeperReserveFactory;
        address keeperReserveLedger;
        uint256 keeperReserveOperationNonce;
    }

    function layout() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }
}
