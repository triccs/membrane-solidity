// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICuratorCarryLedger} from "./interfaces/ICuratorCarryLedger.sol";
import {CuratorRateIndex} from "./CuratorRateIndex.sol";

/// @title CuratorRegistryRateFacet
/// @notice Stateless delegatecalled orchestration for Registry rate refreshes.
/// @dev Delegatecall preserves `address(this) == CuratorRegistry`, so the
///      immutable RateIndex still sees its sole authorized Registry caller.
contract CuratorRegistryRateFacet {
    address private immutable SELF = address(this);

    error DirectFacetCall();
    error ExposureCheckpointMismatch(uint256 expected, uint256 actual);

    modifier onlyDelegateCall() {
        if (address(this) == SELF) revert DirectFacetCall();
        _;
    }

    function syncExposure(
        address index,
        address vault,
        address ledger,
        uint256 previous,
        uint256 next,
        uint256 avoidanceSnapshot,
        uint256 phiRate,
        bool primary,
        bool redemptionCapable
    ) external onlyDelegateCall returns (uint256 avoidance, uint256 selected) {
        CuratorRateIndex rateIndex = CuratorRateIndex(index);
        if (!primary) {
            rateIndex.syncVault(vault, redemptionCapable ? next : 0, 0, 0);
            return rateIndex.avoidanceRate();
        }

        ICuratorCarryLedger carry = ICuratorCarryLedger(ledger);
        carry.recordExposureCheckpoint(previous, next);
        if (previous == 0 && next != 0) {
            rateIndex.recordFirstDrawBootstrap(vault, ledger, avoidanceSnapshot);
        }
        return _sync(rateIndex, vault, ledger, next, phiRate);
    }

    function sync(address index, address vault, address ledger, uint256 expectedLive, uint256 phiRate)
        external
        onlyDelegateCall
        returns (uint256 avoidance, uint256 selected)
    {
        return _sync(CuratorRateIndex(index), vault, ledger, expectedLive, phiRate);
    }

    function begin(
        address index,
        address vault,
        address ledger,
        uint256 obligationCap,
        uint256 phiRate,
        uint256 expectedLive
    ) external onlyDelegateCall returns (bool finalized, uint256 avoidance, uint256 selected) {
        CuratorRateIndex rateIndex = CuratorRateIndex(index);
        finalized = rateIndex.beginRateRefresh(vault, ledger, obligationCap);
        (avoidance, selected) = _sync(rateIndex, vault, ledger, expectedLive, phiRate);
    }

    function step(address index, address vault, address ledger, uint256 limit, uint256 phiRate, uint256 expectedLive)
        external
        onlyDelegateCall
        returns (bool finalized, uint256 nextCursor, uint256 avoidance, uint256 selected)
    {
        CuratorRateIndex rateIndex = CuratorRateIndex(index);
        (finalized, nextCursor) = rateIndex.continueRateRefresh(vault, limit);
        (avoidance, selected) = _sync(rateIndex, vault, ledger, expectedLive, phiRate);
    }

    function _sync(CuratorRateIndex rateIndex, address vault, address ledger, uint256 expectedLive, uint256 phiRate)
        private
        returns (uint256 avoidance, uint256 selected)
    {
        (uint256 live,,, uint256 eligible) = ICuratorCarryLedger(ledger).maturityStateAt(uint64(block.timestamp));
        if (live != expectedLive) revert ExposureCheckpointMismatch(expectedLive, live);
        uint256 effectiveRate = phiRate == 0 ? rateIndex.ordinaryRate(vault) : phiRate;
        rateIndex.syncVault(vault, live, eligible, effectiveRate);
        return rateIndex.avoidanceRate();
    }
}
