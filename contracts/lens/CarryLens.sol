// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal ABI slices used only by the stateless Carry lens.
interface ICarryLensRegistry {
    function isListed(address vault) external view returns (bool);
    function declaredRate(address vault) external view returns (uint256);
    function pendingRate(address vault) external view returns (uint256 rateWad, uint64 validAt);
    function rawVenueRate(address vault) external view returns (uint256);
    function ordinaryRate(address vault) external view returns (uint256);
    function effectiveRate(address vault) external view returns (uint256);
    function avoidanceRate() external view returns (uint256);
    function phiRankRate(address vault) external view returns (uint256);
    function phiLockUntil(address vault) external view returns (uint64);
    function phiSticky(address vault) external view returns (bool);
    function owedPhi(address vault) external view returns (uint256);
    function rateIndex() external view returns (address);
    function vaultFactory() external view returns (address);
    function curatorAllocator() external view returns (address);
    function curatorBondEscrow(address vault) external view returns (address);
}

interface ICarryLensRateIndex {
    function registry() external view returns (address);
    function publishedRateState(address vault)
        external
        view
        returns (
            address ledger,
            uint256 bootstrapRateWad,
            uint256 obligationRateCapWad,
            uint256 rawVenueRateWad,
            uint256 observedFundedRateWad,
            uint64 lastRealizedAt,
            uint64 publishedAsOf,
            uint64 windowStart,
            uint256 fundedNative,
            uint256 exposureSeconds
        );
    function rateRefreshState(address vault)
        external
        view
        returns (
            bool active,
            uint64 refreshEffectiveAsOf,
            uint64 windowStart,
            uint256 cursor,
            uint256 frozenUpperExclusive,
            uint256 fundedNative,
            uint256 exposureSeconds
        );
    function bootstrapRecorded(address vault) external view returns (bool);
}

interface ICarryLensFactory {
    function isCuratorVault(address vault) external view returns (bool);
    function carryLedgerOf(address vault) external view returns (address);
}

interface ICarryLensLedger {
    function vault() external view returns (address);
    function factory() external view returns (address);
    function registry() external view returns (address);
    function graceStartedAt() external view returns (uint64);
    function graceEndsAt() external view returns (uint64);
    function maturityStateAt(uint64 timestamp)
        external
        view
        returns (uint256 live, uint256 mature, uint256 maturing, uint256 avoidanceEligible);
}

interface ICarryLensEscrow {
    function vault() external view returns (address);
    function registry() external view returns (address);
    function pairedAsset() external view returns (address);
    function pairedAssetDecimals() external view returns (uint8);
    function totalBonded() external view returns (uint256);
    function backedBond() external view returns (uint256);
    function totalShares() external view returns (uint256);
    function sharesOf(address account) external view returns (uint256);
    function claimOf(address account) external view returns (uint256);
    function bridgeAvailable() external view returns (uint256);
    function backedBridge() external view returns (uint256);
    function bridgeTotalShares() external view returns (uint256);
    function bridgeSharesOf(address account) external view returns (uint256);
    function bridgeClaimOf(address account) external view returns (uint256);
    function bridgeDeficit() external view returns (uint256);
    function requiredBond() external view returns (uint256);
    function requiredBridge() external view returns (uint256);
    function excessBond() external view returns (uint256);
    function excessBridge() external view returns (uint256);
    function requestableAmount(address account) external view returns (uint256);
    function executableAmount(address account) external view returns (uint256);
    function requestableBridgeAmount(address account) external view returns (uint256);
    function executableBridgeAmount(address account) external view returns (uint256);
    function withdrawalRequest(address account)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime);
    function bridgeWithdrawalRequest(address account)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime);
}

interface ICarryLensToken {
    function balanceOf(address account) external view returns (uint256);
}

interface ICarryLensVault {
    function asset() external view returns (address);
    function withdrawQueueLength() external view returns (uint256);
    function withdrawQueue(uint256 index) external view returns (address);
    function venueCap(address venue) external view returns (uint256);
    function venueRedemptionRetryAt(address venue) external view returns (uint64);
}

interface ICarryLensCdp {
    struct DeploymentVenue {
        address venue;
        uint256 deployedAmount;
    }

    function curatorAllocator() external view returns (address);
    function positionCoverage(uint256 positionId) external view returns (uint256);
    function position(uint256 positionId)
        external
        view
        returns (
            uint256 id,
            address owner,
            uint256 pendingInterest,
            uint256 totalAccrued,
            uint256 collateralLen,
            uint256 segmentsLen
        );
    function deployedToLength(uint256 positionId) external view returns (uint256);
    function getDeployedTo(uint256 positionId) external view returns (DeploymentVenue[] memory);
}

interface ICarryLensAllocator {
    function cdp() external view returns (address);
    function registry() external view returns (address);
    function shareOf(address user, address vault) external view returns (uint256);
    function principalOf(address user, address vault) external view returns (uint256);
    function boundPositionOf(address user, address vault) external view returns (uint256);
}

/// @title CarryLens
/// @notice Stateless, fail-contained read aggregation for Carry UX.
/// @dev This contract is not an accounting authority. A false availability flag
///      means the paired numeric field is unknown, never an economic zero.
///      Fail containment assumes canonical, bounded Carry roots. Solidity
///      try/catch does not bound caller-controlled gas consumption or ABI return
///      data from an arbitrary counterfeit root graph.
contract CarryLens {
    uint256 public constant MAX_REDEMPTION_PAGE = 10;
    uint256 public constant MAX_POSITION_DESTINATIONS = 3;
    uint256 public constant RATE_STALE_HOLD = 7 days;

    error PageTooLarge(uint256 requested, uint256 maximum);

    struct PublishedRate {
        address ledger;
        uint256 bootstrapRate;
        uint256 obligationRateCap;
        uint256 rawVenueRate;
        uint256 observedFundedRate;
        uint64 lastRealizedAt;
        uint64 publishedAsOf;
        uint64 windowStart;
        uint256 fundedNative;
        uint256 exposureSeconds;
    }

    struct RefreshState {
        bool active;
        uint64 effectiveAsOf;
        uint64 windowStart;
        uint256 cursor;
        uint256 frozenUpperExclusive;
        uint256 fundedNative;
        uint256 exposureSeconds;
    }

    struct RateHealth {
        bool registryAvailable;
        bool listed;
        uint256 declaredRate;
        uint256 pendingDeclaredRate;
        uint64 pendingDeclaredRateValidAt;
        bool pendingDeclaredRateMatured;
        uint256 rawVenueRate;
        uint256 ordinaryRate;
        uint256 effectiveRate;
        uint256 avoidanceRate;
        uint256 phiRankRate;
        uint64 phiLockUntil;
        bool phiSticky;
        bool phiReleasePending;
        uint256 owedPhi;
        bool rateIndexAvailable;
        address rateIndex;
        PublishedRate published;
        RefreshState refresh;
        uint64 expectedAsOf;
        bool bootstrap;
        uint64 publicationAge;
        bool staleHoldActive;
        bool publicationPolicyCurrent;
        bool durationAdjusted;
        bool publicationPending;
    }

    struct AccountCoverage {
        uint256 bondShares;
        uint256 bondClaim;
        uint256 bridgeShares;
        uint256 bridgeClaim;
        uint256 requestableBond;
        uint256 executableBond;
        uint256 requestableBridge;
        uint256 executableBridge;
        uint256 bondRequestShares;
        uint64 bondUnlockTime;
        uint64 bondExpiryTime;
        uint256 bridgeRequestShares;
        uint64 bridgeUnlockTime;
        uint64 bridgeExpiryTime;
    }

    struct CoverageHealth {
        bool available;
        address escrow;
        address pairedAsset;
        uint8 pairedAssetDecimals;
        uint256 physicalBalance;
        uint256 totalBond;
        uint256 backedBond;
        uint256 totalBondShares;
        uint256 totalBridge;
        uint256 backedBridge;
        uint256 totalBridgeShares;
        uint256 requiredBond;
        uint256 requiredBridge;
        uint256 excessBond;
        uint256 excessBridge;
        uint256 bondCoverageDeficit;
        uint256 bridgeCoverageDeficit;
        /// @notice Historical bridge advances awaiting recovery; distinct
        ///         from the live physical floor shortfall above.
        uint256 bridgeDeficit;
        AccountCoverage account;
        bool keeperFloorAvailable;
    }

    struct ExposureHealth {
        bool available;
        address factory;
        address ledger;
        uint64 graceStartedAt;
        uint64 graceEndsAt;
        bool graceActive;
        bool graceComplete;
        uint256 liveExposure;
        uint256 matureExposure;
        uint256 maturingExposure;
        uint256 avoidanceEligibleExposure;
    }

    struct BorrowerDestination {
        address vault;
        uint256 cdpPrincipal;
        bool allocatorDataAvailable;
        uint256 allocatorShares;
        uint256 allocatorPrincipal;
        uint256 boundPositionId;
        bool bindingMatches;
    }

    struct BorrowerCarry {
        bool cdpAvailable;
        bool allocatorAvailable;
        bool positionDataAvailable;
        bool coverageAvailable;
        bool destinationsAvailable;
        /// @notice The retained Cdp record identifies this position. This is
        ///         historical identity, not proof that the position is live.
        bool positionIdentityObserved;
        address positionOwner;
        uint256 currentPositionCoverage;
        bool requestedVaultPresent;
        /// @notice All currently nonzero deployment records agree with the
        ///         allocator and their sum equals current position coverage.
        bool currentBindingsMatch;
        BorrowerDestination[] destinations;
    }

    struct VenueRedemption {
        address venue;
        bool capAvailable;
        uint256 cap;
        bool retryAvailable;
        uint64 retryAt;
        bool retryBlocked;
    }

    struct VenueRedemptionPage {
        bool vaultAvailable;
        uint256 total;
        uint256 next;
        VenueRedemption[] venues;
    }

    function rateHealth(address registry, address vault) external view returns (RateHealth memory h) {
        if (registry.code.length == 0) return h;
        ICarryLensRegistry r = ICarryLensRegistry(registry);
        try r.isListed(vault) returns (bool v) {
            h.listed = v;
        } catch {
            return h;
        }
        h.registryAvailable = true;
        if (!h.listed) return h;
        try r.declaredRate(vault) returns (uint256 v) {
            h.declaredRate = v;
        } catch {
            return h;
        }
        try r.pendingRate(vault) returns (uint256 rateWad, uint64 validAt) {
            h.pendingDeclaredRate = rateWad;
            h.pendingDeclaredRateValidAt = validAt;
            h.pendingDeclaredRateMatured = validAt != 0 && block.timestamp >= validAt;
        } catch {
            return h;
        }
        try r.rawVenueRate(vault) returns (uint256 v) {
            h.rawVenueRate = v;
        } catch {
            return h;
        }
        try r.ordinaryRate(vault) returns (uint256 v) {
            h.ordinaryRate = v;
        } catch {
            return h;
        }
        try r.effectiveRate(vault) returns (uint256 v) {
            h.effectiveRate = v;
        } catch {
            return h;
        }
        try r.avoidanceRate() returns (uint256 v) {
            h.avoidanceRate = v;
        } catch {
            return h;
        }
        try r.phiRankRate(vault) returns (uint256 v) {
            h.phiRankRate = v;
        } catch {
            return h;
        }
        try r.phiLockUntil(vault) returns (uint64 v) {
            h.phiLockUntil = v;
        } catch {
            return h;
        }
        try r.phiSticky(vault) returns (bool v) {
            h.phiSticky = v;
        } catch {
            return h;
        }
        try r.owedPhi(vault) returns (uint256 v) {
            h.owedPhi = v;
        } catch {
            return h;
        }
        h.phiReleasePending = !h.phiSticky && h.phiRankRate != 0 && block.timestamp >= h.phiLockUntil;
        try r.rateIndex() returns (address index) {
            h.rateIndex = index;
        } catch {
            return h;
        }
        if (h.rateIndex.code.length == 0) return h;
        if (!_rateIndexBinding(h.rateIndex, registry)) return h;
        (bool publishedOk, PublishedRate memory published) = _publishedRate(h.rateIndex, vault);
        if (!publishedOk) return h;
        (bool refreshOk, RefreshState memory refresh) = _refreshState(h.rateIndex, vault);
        if (!refreshOk) return h;
        bool bootstrapRecorded;
        try ICarryLensRateIndex(h.rateIndex).bootstrapRecorded(vault) returns (bool v) {
            bootstrapRecorded = v;
        } catch {
            return h;
        }
        if (published.ledger != address(0) && !_canonicalLedger(registry, vault, published.ledger)) return h;
        h.published = published;
        h.refresh = refresh;
        h.rateIndexAvailable = true;
        h.expectedAsOf = _expectedAsOf(published.lastRealizedAt, uint64(block.timestamp));
        h.durationAdjusted = published.lastRealizedAt != 0 && h.expectedAsOf != published.lastRealizedAt;
        bool publicationTimestampValid = published.publishedAsOf == 0 || published.publishedAsOf <= block.timestamp;
        h.publicationPending = h.pendingDeclaredRateMatured || refresh.active || !publicationTimestampValid
            || (published.lastRealizedAt != 0 && published.publishedAsOf != h.expectedAsOf);
        h.publicationAge = published.publishedAsOf != 0 && block.timestamp >= published.publishedAsOf
            ? uint64(block.timestamp - published.publishedAsOf)
            : 0;
        h.staleHoldActive =
            published.lastRealizedAt != 0 && block.timestamp <= uint256(published.lastRealizedAt) + RATE_STALE_HOLD;
        h.publicationPolicyCurrent = !h.publicationPending;
        h.bootstrap = bootstrapRecorded && published.lastRealizedAt == 0 && _graceStillActive(published.ledger);
    }

    function coverageHealth(address registry, address vault, address account)
        external
        view
        returns (CoverageHealth memory h)
    {
        if (registry.code.length == 0) return h;
        try ICarryLensRegistry(registry).isListed(vault) returns (bool listed) {
            if (!listed) return h;
        } catch {
            return h;
        }
        try ICarryLensRegistry(registry).curatorBondEscrow(vault) returns (address escrow) {
            h.escrow = escrow;
        } catch {
            return h;
        }
        if (h.escrow.code.length == 0 || !_escrowBinding(h.escrow, registry, vault)) return h;
        ICarryLensEscrow e = ICarryLensEscrow(h.escrow);
        try e.pairedAsset() returns (address v) {
            h.pairedAsset = v;
        } catch {
            return h;
        }
        if (h.pairedAsset.code.length == 0) return h;
        try e.pairedAssetDecimals() returns (uint8 v) {
            h.pairedAssetDecimals = v;
        } catch {
            return h;
        }
        try ICarryLensToken(h.pairedAsset).balanceOf(h.escrow) returns (uint256 v) {
            h.physicalBalance = v;
        } catch {
            return h;
        }
        try e.totalBonded() returns (uint256 v) {
            h.totalBond = v;
        } catch {
            return h;
        }
        try e.backedBond() returns (uint256 v) {
            h.backedBond = v;
        } catch {
            return h;
        }
        try e.totalShares() returns (uint256 v) {
            h.totalBondShares = v;
        } catch {
            return h;
        }
        try e.bridgeAvailable() returns (uint256 v) {
            h.totalBridge = v;
        } catch {
            return h;
        }
        try e.backedBridge() returns (uint256 v) {
            h.backedBridge = v;
        } catch {
            return h;
        }
        try e.bridgeTotalShares() returns (uint256 v) {
            h.totalBridgeShares = v;
        } catch {
            return h;
        }
        try e.requiredBond() returns (uint256 v) {
            h.requiredBond = v;
        } catch {
            return h;
        }
        try e.requiredBridge() returns (uint256 v) {
            h.requiredBridge = v;
        } catch {
            return h;
        }
        try e.excessBond() returns (uint256 v) {
            h.excessBond = v;
        } catch {
            return h;
        }
        try e.excessBridge() returns (uint256 v) {
            h.excessBridge = v;
        } catch {
            return h;
        }
        try e.bridgeDeficit() returns (uint256 v) {
            h.bridgeDeficit = v;
        } catch {
            return h;
        }
        h.bondCoverageDeficit = h.requiredBond > h.backedBond ? h.requiredBond - h.backedBond : 0;
        h.bridgeCoverageDeficit = h.requiredBridge > h.backedBridge ? h.requiredBridge - h.backedBridge : 0;
        (bool ok, AccountCoverage memory a) = _accountCoverage(e, account);
        if (!ok) return h;
        h.account = a;
        // Stage-5 keeper floors are not live. Preserve explicit unavailability.
        h.keeperFloorAvailable = false;
        h.available = true;
    }

    function exposureHealth(address registry, address vault) external view returns (ExposureHealth memory h) {
        if (registry.code.length == 0) return h;
        try ICarryLensRegistry(registry).isListed(vault) returns (bool listed) {
            if (!listed) return h;
        } catch {
            return h;
        }
        try ICarryLensRegistry(registry).vaultFactory() returns (address factory) {
            h.factory = factory;
        } catch {
            return h;
        }
        if (h.factory.code.length == 0) return h;
        try ICarryLensFactory(h.factory).isCuratorVault(vault) returns (bool yes) {
            if (!yes) return h;
        } catch {
            return h;
        }
        try ICarryLensFactory(h.factory).carryLedgerOf(vault) returns (address ledger) {
            h.ledger = ledger;
        } catch {
            return h;
        }
        if (h.ledger.code.length == 0 || !_ledgerBinding(h.ledger, registry, h.factory, vault)) return h;
        ICarryLensLedger l = ICarryLensLedger(h.ledger);
        try l.graceStartedAt() returns (uint64 v) {
            h.graceStartedAt = v;
        } catch {
            return h;
        }
        try l.graceEndsAt() returns (uint64 v) {
            h.graceEndsAt = v;
        } catch {
            return h;
        }
        try l.maturityStateAt(uint64(block.timestamp)) returns (
            uint256 live, uint256 mature, uint256 maturing, uint256 eligible
        ) {
            h.liveExposure = live;
            h.matureExposure = mature;
            h.maturingExposure = maturing;
            h.avoidanceEligibleExposure = eligible;
        } catch {
            return h;
        }
        h.graceActive = h.graceStartedAt != 0 && block.timestamp < h.graceEndsAt;
        h.graceComplete = h.graceStartedAt != 0 && block.timestamp >= h.graceEndsAt;
        h.available = true;
    }

    function borrowerCarry(address cdp, address allocator, uint256 positionId, address user, address vault)
        external
        view
        returns (BorrowerCarry memory h)
    {
        if (cdp.code.length == 0) return h;
        ICarryLensCdp c = ICarryLensCdp(cdp);
        address configuredAllocator;
        try c.curatorAllocator() returns (address v) {
            configuredAllocator = v;
        } catch {
            return h;
        }
        if (configuredAllocator != allocator || allocator.code.length == 0) return h;
        h.cdpAvailable = true;
        try ICarryLensAllocator(allocator).cdp() returns (address v) {
            if (v != cdp) return h;
        } catch {
            return h;
        }
        address registry;
        try ICarryLensAllocator(allocator).registry() returns (address v) {
            registry = v;
        } catch {
            return h;
        }
        if (registry.code.length == 0) return h;
        try ICarryLensRegistry(registry).curatorAllocator() returns (address v) {
            if (v != allocator) return h;
        } catch {
            return h;
        }
        h.allocatorAvailable = true;
        try c.position(positionId) returns (uint256 id, address owner, uint256, uint256, uint256, uint256) {
            h.positionIdentityObserved = id == positionId && id != 0;
            h.positionOwner = owner;
            h.positionDataAvailable = true;
        } catch {
            return h;
        }
        try c.positionCoverage(positionId) returns (uint256 v) {
            h.currentPositionCoverage = v;
            h.coverageAvailable = true;
        } catch {
            return h;
        }
        uint256 destinationCount;
        try c.deployedToLength(positionId) returns (uint256 v) {
            destinationCount = v;
        } catch {
            return h;
        }
        if (destinationCount > MAX_POSITION_DESTINATIONS) return h;
        ICarryLensCdp.DeploymentVenue[] memory list;
        try c.getDeployedTo(positionId) returns (ICarryLensCdp.DeploymentVenue[] memory v) {
            list = v;
        } catch {
            return h;
        }
        if (list.length != destinationCount) return h;
        h.destinationsAvailable = true;
        h.destinations = new BorrowerDestination[](list.length);
        bool allMatch = h.positionIdentityObserved && h.positionOwner == user && h.currentPositionCoverage != 0;
        uint256 aggregate;
        for (uint256 i; i < list.length; ++i) {
            BorrowerDestination memory d;
            d.vault = list[i].venue;
            d.cdpPrincipal = list[i].deployedAmount;
            (d.allocatorDataAvailable, d.allocatorShares, d.allocatorPrincipal, d.boundPositionId) =
                _allocatorPosition(ICarryLensAllocator(allocator), user, d.vault);
            d.bindingMatches = d.allocatorDataAvailable && d.cdpPrincipal != 0 && d.allocatorShares != 0
                && d.boundPositionId == positionId && d.allocatorPrincipal == d.cdpPrincipal;
            if (d.cdpPrincipal > type(uint256).max - aggregate) {
                allMatch = false;
            } else {
                aggregate += d.cdpPrincipal;
            }
            if (d.vault == vault) h.requestedVaultPresent = true;
            if (!d.bindingMatches) allMatch = false;
            h.destinations[i] = d;
        }
        h.currentBindingsMatch = allMatch && h.requestedVaultPresent && aggregate == h.currentPositionCoverage;
    }

    function venueRedemptionStatus(address registry, address vault, uint256 start, uint256 limit)
        external
        view
        returns (VenueRedemptionPage memory p)
    {
        if (limit > MAX_REDEMPTION_PAGE) revert PageTooLarge(limit, MAX_REDEMPTION_PAGE);
        if (!_canonicalListedVault(registry, vault)) return p;
        try ICarryLensVault(vault).withdrawQueueLength() returns (uint256 total) {
            if (total > MAX_REDEMPTION_PAGE) return p;
            p.total = total;
        } catch {
            return p;
        }
        p.vaultAvailable = true;
        if (start >= p.total || limit == 0) {
            p.next = start >= p.total ? p.total : start;
            p.venues = new VenueRedemption[](0);
            return p;
        }
        uint256 end = start + limit;
        if (end > p.total) end = p.total;
        p.next = end;
        p.venues = new VenueRedemption[](end - start);
        ICarryLensVault v = ICarryLensVault(vault);
        for (uint256 i = start; i < end; ++i) {
            VenueRedemption memory item;
            try v.withdrawQueue(i) returns (address venue) {
                item.venue = venue;
            } catch {
                p.vaultAvailable = false;
                p.venues = new VenueRedemption[](0);
                return p;
            }
            try v.venueCap(item.venue) returns (uint256 cap) {
                item.cap = cap;
                item.capAvailable = true;
            } catch {}
            try v.venueRedemptionRetryAt(item.venue) returns (uint64 retryAt) {
                item.retryAt = retryAt;
                item.retryAvailable = true;
                item.retryBlocked = retryAt > block.timestamp;
            } catch {}
            p.venues[i - start] = item;
        }
    }

    function _publishedRate(address index, address vault) private view returns (bool ok, PublishedRate memory p) {
        try ICarryLensRateIndex(index).publishedRateState(vault) returns (
            address ledger,
            uint256 bootstrapRate,
            uint256 obligationRateCap,
            uint256 rawVenueRate,
            uint256 observedFundedRate,
            uint64 lastRealizedAt,
            uint64 publishedAsOf,
            uint64 windowStart,
            uint256 fundedNative,
            uint256 exposureSeconds
        ) {
            p = PublishedRate(
                ledger,
                bootstrapRate,
                obligationRateCap,
                rawVenueRate,
                observedFundedRate,
                lastRealizedAt,
                publishedAsOf,
                windowStart,
                fundedNative,
                exposureSeconds
            );
            ok = true;
        } catch {}
    }

    function _refreshState(address index, address vault) private view returns (bool ok, RefreshState memory p) {
        try ICarryLensRateIndex(index).rateRefreshState(vault) returns (
            bool active,
            uint64 effectiveAsOf,
            uint64 windowStart,
            uint256 cursor,
            uint256 upper,
            uint256 fundedNative,
            uint256 exposureSeconds
        ) {
            p = RefreshState(active, effectiveAsOf, windowStart, cursor, upper, fundedNative, exposureSeconds);
            ok = true;
        } catch {}
    }

    function _accountCoverage(ICarryLensEscrow e, address account)
        private
        view
        returns (bool ok, AccountCoverage memory a)
    {
        try e.sharesOf(account) returns (uint256 v) {
            a.bondShares = v;
        } catch {
            return (false, a);
        }
        try e.claimOf(account) returns (uint256 v) {
            a.bondClaim = v;
        } catch {
            return (false, a);
        }
        try e.bridgeSharesOf(account) returns (uint256 v) {
            a.bridgeShares = v;
        } catch {
            return (false, a);
        }
        try e.bridgeClaimOf(account) returns (uint256 v) {
            a.bridgeClaim = v;
        } catch {
            return (false, a);
        }
        try e.requestableAmount(account) returns (uint256 v) {
            a.requestableBond = v;
        } catch {
            return (false, a);
        }
        try e.executableAmount(account) returns (uint256 v) {
            a.executableBond = v;
        } catch {
            return (false, a);
        }
        try e.requestableBridgeAmount(account) returns (uint256 v) {
            a.requestableBridge = v;
        } catch {
            return (false, a);
        }
        try e.executableBridgeAmount(account) returns (uint256 v) {
            a.executableBridge = v;
        } catch {
            return (false, a);
        }
        try e.withdrawalRequest(account) returns (uint256 s, uint64 u, uint64 x) {
            a.bondRequestShares = s;
            a.bondUnlockTime = u;
            a.bondExpiryTime = x;
        } catch {
            return (false, a);
        }
        try e.bridgeWithdrawalRequest(account) returns (uint256 s, uint64 u, uint64 x) {
            a.bridgeRequestShares = s;
            a.bridgeUnlockTime = u;
            a.bridgeExpiryTime = x;
        } catch {
            return (false, a);
        }
        ok = true;
    }

    function _allocatorPosition(ICarryLensAllocator a, address user, address vault)
        private
        view
        returns (bool ok, uint256 shares, uint256 principal, uint256 bound)
    {
        try a.shareOf(user, vault) returns (uint256 v) {
            shares = v;
        } catch {
            return (false, 0, 0, 0);
        }
        try a.principalOf(user, vault) returns (uint256 v) {
            principal = v;
        } catch {
            return (false, 0, 0, 0);
        }
        try a.boundPositionOf(user, vault) returns (uint256 v) {
            bound = v;
        } catch {
            return (false, 0, 0, 0);
        }
        ok = true;
    }

    function _rateIndexBinding(address index, address registry) private view returns (bool) {
        try ICarryLensRateIndex(index).registry() returns (address v) {
            return v == registry;
        } catch {
            return false;
        }
    }

    function _escrowBinding(address escrow, address registry, address vault) private view returns (bool) {
        try ICarryLensEscrow(escrow).vault() returns (address v) {
            if (v != vault) return false;
        } catch {
            return false;
        }
        try ICarryLensEscrow(escrow).registry() returns (address v) {
            return v == registry;
        } catch {
            return false;
        }
    }

    function _ledgerBinding(address ledger, address registry, address factory, address vault)
        private
        view
        returns (bool)
    {
        ICarryLensLedger l = ICarryLensLedger(ledger);
        try l.vault() returns (address v) {
            if (v != vault) return false;
        } catch {
            return false;
        }
        try l.registry() returns (address v) {
            if (v != registry) return false;
        } catch {
            return false;
        }
        try l.factory() returns (address v) {
            return v == factory;
        } catch {
            return false;
        }
    }

    function _canonicalLedger(address registry, address vault, address ledger) private view returns (bool) {
        address factory;
        try ICarryLensRegistry(registry).vaultFactory() returns (address v) {
            factory = v;
        } catch {
            return false;
        }
        if (factory.code.length == 0) return false;
        try ICarryLensFactory(factory).carryLedgerOf(vault) returns (address v) {
            return v == ledger && _ledgerBinding(ledger, registry, factory, vault);
        } catch {
            return false;
        }
    }

    function _canonicalListedVault(address registry, address vault) private view returns (bool) {
        if (registry.code.length == 0 || vault.code.length == 0) return false;
        try ICarryLensRegistry(registry).isListed(vault) returns (bool listed) {
            if (!listed) return false;
        } catch {
            return false;
        }
        address factory;
        try ICarryLensRegistry(registry).vaultFactory() returns (address v) {
            factory = v;
        } catch {
            return false;
        }
        if (factory.code.length == 0) return false;
        try ICarryLensFactory(factory).isCuratorVault(vault) returns (bool canonical) {
            return canonical;
        } catch {
            return false;
        }
    }

    function _graceStillActive(address ledger) private view returns (bool) {
        if (ledger.code.length == 0) return false;
        try ICarryLensLedger(ledger).graceEndsAt() returns (uint64 ends) {
            return ends != 0 && block.timestamp < ends;
        } catch {
            return false;
        }
    }

    function _expectedAsOf(uint64 lastRealizedAt, uint64 timestamp) private pure returns (uint64) {
        if (lastRealizedAt == 0) return timestamp;
        return
            timestamp <= uint256(lastRealizedAt) + RATE_STALE_HOLD
                ? lastRealizedAt
                : timestamp - uint64(RATE_STALE_HOLD);
    }
}
