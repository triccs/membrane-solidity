// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library CuratorIncentiveStorage {
    bytes32 internal constant SLOT = keccak256("membrane.curator.vault.incentives.v1");

    struct Bucket {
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
    }

    function layout() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }
}
