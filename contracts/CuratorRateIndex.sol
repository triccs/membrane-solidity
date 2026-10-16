// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICuratorCarryLedger} from "./interfaces/ICuratorCarryLedger.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";

/// @title CuratorRateIndex
/// @notice Registry-owned, event-driven index for CuratorVault observed rates.
/// @dev Rates are rounded down into fixed 0.1 percentage-point bands. Exact
///      nonzero AUM always remains in redemption membership, while only AUM at
///      or above `MIN_INDEXED_AUM` contributes to avoidance-rate discovery.
///      A fixed four-way segment tree makes mutations and cheapest-depth queries bounded.
contract CuratorRateIndex {
    using Math for uint256;

    uint256 public constant BAND_WIDTH_WAD = 1e15;
    uint256 public constant MAX_BAND_INDEX = 10_000;
    uint256 public constant LEAF_COUNT = 16_384;
    uint256 public constant TREE_NODE_COUNT = LEAF_COUNT * 2;
    uint256 private constant FIRST_LEAF_PARENT = 1366;
    uint256 private constant LAST_INTERNAL_NODE = 5461;
    uint256 public constant MIN_INDEXED_AUM = 5e18;
    uint256 public constant DISCOVERY_BPS = 900;
    uint256 public constant BPS = 10_000;
    uint256 public constant WAD = 1e18;
    uint256 public constant MAX_PAGE_SIZE = 128;
    uint256 public constant MAX_REFRESH_PAGE_SIZE = 32;
    uint256 public constant OBSERVATION_WINDOW = 14 days;
    uint256 public constant STALE_HOLD = 7 days;
    uint256 public constant YEAR = 365 days;
    uint256 public constant LIVE_BAND_WORDS = 40;
    uint256 public constant NO_LIVE_BAND = type(uint256).max;

    /// @dev Bounds both aggregate fields to uint128 even if every unit sits in
    ///      the highest band. About 3.4e16 whole 18-decimal units.
    uint256 public constant MAX_SUPPORTED_AUM = uint256(type(uint128).max) / MAX_BAND_INDEX;

    address public immutable registry;

    struct Node {
        uint128 aum;
        uint128 bandAum;
    }

    struct VaultState {
        uint128 liveExposure;
        uint128 indexedAum;
        uint96 memberIndexPlusOne;
        uint16 band;
        bool present;
    }

    struct RateState {
        address ledger;
        uint64 lastRealizedAt;
        uint64 publishedAsOf;
        uint64 windowStart;
        uint64 refreshAsOf;
        uint256 bootstrapRateWad;
        uint256 obligationRateCapWad;
        uint256 rawVenueRateWad;
        uint256 observedFundedRateWad;
        uint256 fundedNative;
        uint256 windowExposureSeconds;
        uint256 refreshCursor;
        uint256 refreshUpperExclusive;
        uint256 refreshFundedNative;
        uint256 refreshExposureSeconds;
        uint256 refreshPriorOrdinaryRateWad;
        uint64 refreshLastMeasurableAt;
        bool bootstrapSet;
        bool refreshActive;
        bool refreshPriorWasBootstrap;
        bool refreshHasMeasurableLot;
    }

    Node[TREE_NODE_COUNT] private _tree;
    mapping(address vault => VaultState state) private _vaultState;
    mapping(uint256 band => address[] members) private _bandMembers;
    mapping(address vault => RateState state) private _rateState;
    mapping(uint256 band => uint256 liveAum) private _liveBandAum;
    mapping(uint256 word => uint256 bitmap) private _liveBandBitmap;

    error ZeroRegistry();
    error OnlyRegistry(address caller);
    error ZeroVault();
    error InvalidBand(uint256 band);
    error PageTooLarge(uint256 requested, uint256 maximum);
    error AumTooLarge(uint256 aum, uint256 maximum);
    error AvoidanceExposureExceedsLive(uint256 avoidanceEligibleExposure, uint256 liveExposure);
    error AggregateOverflow(uint256 node, uint256 aum, uint256 bandAum);
    error AggregateUnderflow(uint256 node, uint256 oldAum, uint256 removeAum);
    error CorruptMembership(address vault, uint256 band);
    error ZeroLedger();
    error InvalidCarryLedger(address vault, address ledger);
    error CarryLedgerChanged(address expected, address actual);
    error GraceNotStarted(address vault);
    error BootstrapNotAtFirstDraw(uint64 graceStartedAt, uint64 attemptedAt);
    error RefreshAlreadyActive(address vault);
    error RefreshNotActive(address vault);
    error InvalidRefreshPageSize(uint256 requested, uint256 maximum);
    error FundedNativeOverflow(uint256 accumulated, uint256 added);

    event VaultSynced(
        address indexed vault,
        uint256 oldLiveExposure,
        uint256 newLiveExposure,
        uint256 oldBand,
        uint256 newBand,
        uint256 indexedAum
    );
    event RateRefreshStarted(
        address indexed vault,
        address indexed ledger,
        uint64 effectiveAsOf,
        uint64 windowStart,
        uint256 frozenUpperExclusive,
        uint256 obligationRateCapWad
    );
    event FirstDrawBootstrapRecorded(
        address indexed vault, address indexed ledger, uint64 indexed graceStartedAt, uint256 avoidanceSnapshotWad
    );
    event RateRefreshProgress(
        address indexed vault, uint256 cursor, uint256 frozenUpperExclusive, uint256 fundedNative
    );
    event RateRefreshRestarted(
        address indexed vault,
        uint64 oldEffectiveAsOf,
        uint64 newEffectiveAsOf,
        uint256 oldFrozenUpperExclusive,
        uint256 newFrozenUpperExclusive
    );
    event RatePublished(
        address indexed vault,
        uint64 indexed effectiveAsOf,
        uint64 lastRealizedAt,
        uint256 fundedNative,
        uint256 exposureSeconds,
        uint256 rawVenueRateWad,
        uint256 observedFundedRateWad,
        uint256 avoidanceEligibleExposure
    );

    modifier onlyRegistry() {
        if (msg.sender != registry) revert OnlyRegistry(msg.sender);
        _;
    }

    constructor(address registry_) {
        if (registry_ == address(0)) revert ZeroRegistry();
        registry = registry_;
    }

    /// @notice Synchronize one vault after an authoritative Registry exposure or
    ///         observed-rate checkpoint.
    /// @dev `liveExposure` controls redemption membership. The Registry supplies
    ///      the already-matured `avoidanceEligibleExposure`; this contract only
    ///      applies the 5e18 discovery floor and does not compute maturation.
    ///      Passing zero live exposure removes the vault from redemption.
    function syncVault(address vault, uint256 liveExposure, uint256 avoidanceEligibleExposure, uint256 realizedRateWad)
        external
        onlyRegistry
    {
        _syncVault(vault, liveExposure, avoidanceEligibleExposure, realizedRateWad);
    }

    /// @notice Permanently bind a vault's carry ledger and B=1 first-draw
    ///         avoidance snapshot at the exact positive-draw checkpoint.
    /// @dev Replays are idempotent and can never replace the original snapshot.
    function recordFirstDrawBootstrap(address vault, address ledger, uint256 firstDrawAvoidanceSnapshotWad)
        external
        onlyRegistry
    {
        if (vault == address(0)) revert ZeroVault();
        if (ledger == address(0)) revert ZeroLedger();
        ICuratorCarryLedger carry = ICuratorCarryLedger(ledger);
        if (carry.vault() != vault || carry.registry() != registry) revert InvalidCarryLedger(vault, ledger);

        RateState storage rate = _rateState[vault];
        if (rate.bootstrapSet) {
            if (rate.ledger != ledger) revert CarryLedgerChanged(rate.ledger, ledger);
            return;
        }
        uint64 graceStart = carry.graceStartedAt();
        if (graceStart == 0) revert GraceNotStarted(vault);
        if (graceStart != block.timestamp) revert BootstrapNotAtFirstDraw(graceStart, uint64(block.timestamp));
        rate.ledger = ledger;
        rate.bootstrapRateWad = firstDrawAvoidanceSnapshotWad;
        rate.bootstrapSet = true;
        emit FirstDrawBootstrapRecorded(vault, ledger, graceStart, firstDrawAvoidanceSnapshotWad);
    }

    /// @notice Starts a frozen-upper-index refresh over authenticated R=1 lots.
    /// @dev Pages are consumed by `continueRateRefresh`; bootstrap authority was
    ///      already frozen by `recordFirstDrawBootstrap` at the first draw.
    function beginRateRefresh(address vault, address ledger, uint256 effectiveObligationRateWad)
        external
        onlyRegistry
        returns (bool finalized)
    {
        if (vault == address(0)) revert ZeroVault();
        if (ledger == address(0)) revert ZeroLedger();

        ICuratorCarryLedger carry = ICuratorCarryLedger(ledger);
        if (carry.vault() != vault || carry.registry() != registry) revert InvalidCarryLedger(vault, ledger);
        uint64 graceStart = carry.graceStartedAt();
        if (graceStart == 0) revert GraceNotStarted(vault);

        RateState storage rate = _rateState[vault];
        if (rate.refreshActive) revert RefreshAlreadyActive(vault);
        if (!rate.bootstrapSet) revert GraceNotStarted(vault);
        if (rate.ledger != ledger) {
            revert CarryLedgerChanged(rate.ledger, ledger);
        }

        uint256 upper = carry.rawObservationLotCount();
        uint64 lastRealizedAt;
        if (upper != 0) lastRealizedAt = carry.rawObservationLotAt(upper - 1).observationTo;
        (uint64 asOf, uint64 windowStart) = _effectiveWindow(lastRealizedAt, uint64(block.timestamp));

        rate.obligationRateCapWad = effectiveObligationRateWad;
        rate.refreshPriorOrdinaryRateWad = _ordinaryRate(rate);
        rate.refreshPriorWasBootstrap = rate.lastRealizedAt == 0 && block.timestamp < carry.graceEndsAt();
        rate.refreshHasMeasurableLot = rate.lastRealizedAt != 0;
        rate.refreshLastMeasurableAt = rate.lastRealizedAt;
        _resetRefresh(rate, carry, upper, asOf, windowStart);
        emit RateRefreshStarted(vault, ledger, asOf, windowStart, upper, effectiveObligationRateWad);

        if (rate.refreshCursor == upper) return _finalizeOrRestart(vault, rate, carry);
        return false;
    }

    /// @notice Consumes at most 32 authenticated receipt fragments and
    ///         publishes atomically when the frozen page upper bound is reached.
    /// @return finalized True only when this call published authority. False
    ///         also covers an atomic stale-window restart; callers continue the
    ///         returned cursor and resync membership only after publication.
    function continueRateRefresh(address vault, uint256 limit)
        external
        onlyRegistry
        returns (bool finalized, uint256 nextCursor)
    {
        RateState storage rate = _rateState[vault];
        if (!rate.refreshActive) revert RefreshNotActive(vault);
        if (limit == 0 || limit > MAX_REFRESH_PAGE_SIZE) {
            revert InvalidRefreshPageSize(limit, MAX_REFRESH_PAGE_SIZE);
        }
        ICuratorCarryLedger carry = ICuratorCarryLedger(rate.ledger);
        (ICuratorCarryLedger.RawObservationLot[] memory lots, uint256 cursor) =
            carry.rawObservationLots(rate.refreshCursor, rate.refreshUpperExclusive, limit);

        uint256 funded = rate.refreshFundedNative;
        uint64 windowStart = rate.windowStart;
        uint64 asOf = rate.refreshAsOf;
        for (uint256 i; i < lots.length; ++i) {
            ICuratorCarryLedger.RawObservationLot memory lot = lots[i];
            uint256 fullExposure;
            if (lot.observationFrom < lot.observationTo) {
                fullExposure =
                    carry.cumulativeExposureAt(lot.observationTo) - carry.cumulativeExposureAt(lot.observationFrom);
                if (fullExposure != 0) {
                    rate.refreshHasMeasurableLot = true;
                    if (lot.observationTo > rate.refreshLastMeasurableAt) {
                        rate.refreshLastMeasurableAt = lot.observationTo;
                    }
                }
            }
            uint64 overlapFrom = lot.observationFrom > windowStart ? lot.observationFrom : windowStart;
            uint64 overlapTo = lot.observationTo < asOf ? lot.observationTo : asOf;
            if (overlapFrom >= overlapTo) continue;
            if (fullExposure == 0) continue;
            uint256 overlapExposure = carry.cumulativeExposureAt(overlapTo) - carry.cumulativeExposureAt(overlapFrom);
            uint256 includedNative = lot.amountNative.mulDiv(overlapExposure, fullExposure);
            if (funded > type(uint256).max - includedNative) {
                revert FundedNativeOverflow(funded, includedNative);
            }
            funded += includedNative;
        }
        rate.refreshFundedNative = funded;
        rate.refreshCursor = cursor;
        emit RateRefreshProgress(vault, cursor, rate.refreshUpperExclusive, funded);

        if (cursor == rate.refreshUpperExclusive) finalized = _finalizeOrRestart(vault, rate, carry);
        nextCursor = rate.refreshCursor;
    }

    function _syncVault(address vault, uint256 liveExposure, uint256 avoidanceEligibleExposure, uint256 realizedRateWad)
        private
    {
        if (vault == address(0)) revert ZeroVault();
        if (liveExposure > MAX_SUPPORTED_AUM) revert AumTooLarge(liveExposure, MAX_SUPPORTED_AUM);
        if (avoidanceEligibleExposure > liveExposure) {
            revert AvoidanceExposureExceedsLive(avoidanceEligibleExposure, liveExposure);
        }

        VaultState storage state = _vaultState[vault];
        uint256 oldLiveExposure = state.liveExposure;
        uint256 oldIndexedAum = state.indexedAum;
        uint256 oldBand = state.band;

        uint256 newIndexedAum = avoidanceEligibleExposure >= MIN_INDEXED_AUM ? avoidanceEligibleExposure : 0;
        uint256 newBand = liveExposure == 0 ? 0 : bandForRate(realizedRateWad);

        if (oldLiveExposure == 0) {
            if (liveExposure != 0) _addMember(newBand, vault, state);
        } else if (liveExposure == 0) {
            _removeMember(oldBand, vault, state);
        } else if (oldBand != newBand) {
            _removeMember(oldBand, vault, state);
            _addMember(newBand, vault, state);
        }

        _moveTree(oldBand, oldIndexedAum, newBand, newIndexedAum);
        _moveLiveBand(oldBand, oldLiveExposure, newBand, liveExposure);

        state.liveExposure = uint128(liveExposure);
        state.indexedAum = uint128(newIndexedAum);
        state.band = uint16(newBand);
        state.present = liveExposure != 0;

        emit VaultSynced(vault, oldLiveExposure, liveExposure, oldBand, newBand, newIndexedAum);
    }

    function _finalizeRateRefresh(address vault, RateState storage rate, ICuratorCarryLedger carry) private {
        uint256 rawRate;
        uint256 observedRate;
        uint64 lastRealizedAt = rate.refreshHasMeasurableLot ? rate.refreshLastMeasurableAt : rate.lastRealizedAt;
        if (!rate.refreshHasMeasurableLot) {
            if (block.timestamp < carry.graceEndsAt()) observedRate = rate.bootstrapRateWad;
        } else if (rate.refreshExposureSeconds != 0) {
            uint256 fundedCanonical =
                DecimalNormalizer.toCanonical(rate.refreshFundedNative, carry.assetDecimals(), Math.Rounding.Floor);
            rawRate = fundedCanonical.mulDiv(YEAR * WAD, rate.refreshExposureSeconds);
            observedRate = Math.min(rawRate, rate.obligationRateCapWad);
        }

        (uint256 live,,, uint256 avoidanceEligible) = carry.maturityStateAt(uint64(block.timestamp));
        _syncVault(vault, live, avoidanceEligible, observedRate);

        rate.lastRealizedAt = lastRealizedAt;
        rate.publishedAsOf = rate.refreshAsOf;
        rate.rawVenueRateWad = rawRate;
        rate.observedFundedRateWad = observedRate;
        rate.fundedNative = rate.refreshFundedNative;
        rate.windowExposureSeconds = rate.refreshExposureSeconds;
        rate.refreshActive = false;
        emit RatePublished(
            vault,
            rate.publishedAsOf,
            lastRealizedAt,
            rate.fundedNative,
            rate.windowExposureSeconds,
            rawRate,
            observedRate,
            avoidanceEligible
        );
    }

    function _finalizeOrRestart(address vault, RateState storage rate, ICuratorCarryLedger carry)
        private
        returns (bool finalized)
    {
        uint256 currentUpper = carry.rawObservationLotCount();
        if (currentUpper != rate.refreshUpperExclusive) {
            uint64 newestRawAt = carry.rawObservationLotAt(currentUpper - 1).observationTo;
            (uint64 newestRawAsOf, uint64 newestRawWindowStart) = _effectiveWindow(newestRawAt, uint64(block.timestamp));
            if (newestRawAsOf != rate.refreshAsOf || newestRawWindowStart != rate.windowStart) {
                _restartRefresh(vault, rate, carry, currentUpper, newestRawAsOf, newestRawWindowStart);
                return false;
            }
        }

        uint64 measurableAt = rate.refreshHasMeasurableLot ? rate.refreshLastMeasurableAt : 0;
        (uint64 currentAsOf, uint64 currentWindowStart) = _effectiveWindow(measurableAt, uint64(block.timestamp));
        if (currentAsOf != rate.refreshAsOf || currentWindowStart != rate.windowStart) {
            _restartRefresh(vault, rate, carry, rate.refreshUpperExclusive, currentAsOf, currentWindowStart);
            return false;
        }

        _finalizeRateRefresh(vault, rate, carry);
        return true;
    }

    function _restartRefresh(
        address vault,
        RateState storage rate,
        ICuratorCarryLedger carry,
        uint256 upper,
        uint64 asOf,
        uint64 windowStart
    ) private {
        uint64 oldAsOf = rate.refreshAsOf;
        uint256 oldUpper = rate.refreshUpperExclusive;
        _resetRefresh(rate, carry, upper, asOf, windowStart);
        emit RateRefreshRestarted(vault, oldAsOf, asOf, oldUpper, upper);
    }

    function _resetRefresh(
        RateState storage rate,
        ICuratorCarryLedger carry,
        uint256 upper,
        uint64 asOf,
        uint64 windowStart
    ) private {
        rate.refreshAsOf = asOf;
        rate.windowStart = windowStart;
        rate.refreshCursor = carry.firstRawObservationAfter(windowStart);
        rate.refreshUpperExclusive = upper;
        rate.refreshFundedNative = 0;
        rate.refreshExposureSeconds = carry.cumulativeExposureAt(asOf) - carry.cumulativeExposureAt(windowStart);
        rate.refreshActive = true;
    }

    function _effectiveWindow(uint64 lastRealizedAt, uint64 timestamp)
        private
        pure
        returns (uint64 asOf, uint64 windowStart)
    {
        asOf = lastRealizedAt == 0
            ? timestamp
            : timestamp <= uint256(lastRealizedAt) + STALE_HOLD ? lastRealizedAt : timestamp - uint64(STALE_HOLD);
        windowStart = asOf > OBSERVATION_WINDOW ? asOf - uint64(OBSERVATION_WINDOW) : 0;
    }

    /// @notice Rounded-down band for a WAD annualized observed rate.
    function bandForRate(uint256 realizedRateWad) public pure returns (uint256 band) {
        band = realizedRateWad / BAND_WIDTH_WAD;
        if (band > MAX_BAND_INDEX) band = MAX_BAND_INDEX;
    }

    /// @notice AUM-weighted mean rate of the cheapest 9% of indexed AUM.
    /// @dev The target and final mean both round down. Registry owns hold-last
    ///      behavior when this returns `(0, 0)` for an empty discovery set.
    function avoidanceRate() external view returns (uint256 rateWad, uint256 selectedAum) {
        uint256 total = _tree[1].aum;
        selectedAum = (total * DISCOVERY_BPS) / BPS;
        if (selectedAum == 0) return (0, 0);
        // A zero weighted root with positive AUM means every indexed unit is
        // in band zero, so the cheapest selection also has zero rate.
        if (_tree[1].bandAum == 0) return (0, selectedAum);

        uint256 remaining = selectedAum;
        uint256 weighted;
        uint256 node = 1;

        while (node <= LAST_INTERNAL_NODE) {
            uint256 firstChild = _firstChild(node);
            bool selected;
            // The fourth child is implied by the parent aggregate, so the
            // descent needs at most three child reads at each of seven levels.
            for (uint256 offset; offset < 3; ++offset) {
                Node memory child = _tree[firstChild + offset];
                if (remaining <= child.aum) {
                    node = firstChild + offset;
                    selected = true;
                    break;
                }
                weighted += child.bandAum;
                unchecked {
                    remaining -= child.aum;
                }
            }
            if (!selected) node = firstChild + 3;
        }

        uint256 boundaryBand = node - LEAF_COUNT;
        weighted += boundaryBand * remaining;
        rateWad = (weighted * BAND_WIDTH_WAD) / selectedAum;
    }

    function aggregateState() external view returns (uint256 indexedAum, uint256 weightedBandAum) {
        Node memory root = _tree[1];
        return (root.aum, root.bandAum);
    }

    function bandAggregate(uint256 band) external view returns (uint256 indexedAum, uint256 weightedBandAum) {
        _requireBand(band);
        Node memory leaf = _tree[LEAF_COUNT + band];
        return (leaf.aum, leaf.bandAum);
    }

    function treeNode(uint256 node) external view returns (uint256 indexedAum, uint256 weightedBandAum) {
        if (node == 0 || node >= TREE_NODE_COUNT) revert InvalidBand(node);
        Node memory value = _tree[node];
        return (value.aum, value.bandAum);
    }

    function vaultState(address vault)
        external
        view
        returns (uint256 liveExposure, uint256 indexedAum, uint256 band, bool present, uint256 memberIndexPlusOne)
    {
        VaultState memory state = _vaultState[vault];
        return (state.liveExposure, state.indexedAum, state.band, state.present, state.memberIndexPlusOne);
    }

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
        )
    {
        RateState storage rate = _rateState[vault];
        return (
            rate.ledger,
            rate.bootstrapRateWad,
            rate.obligationRateCapWad,
            rate.rawVenueRateWad,
            rate.observedFundedRateWad,
            rate.lastRealizedAt,
            rate.publishedAsOf,
            rate.windowStart,
            rate.fundedNative,
            rate.windowExposureSeconds
        );
    }

    /// @notice Compact Registry consumer for B=1 bootstrap or the last fully
    ///         published O=1 capped rate. An in-progress page cannot alter it.
    function ordinaryRate(address vault) external view returns (uint256) {
        return _ordinaryRate(_rateState[vault]);
    }

    /// @notice Whether this vault has permanently consumed its first-draw bootstrap.
    function bootstrapRecorded(address vault) external view returns (bool) {
        return _rateState[vault].bootstrapSet;
    }

    /// @notice Compact raw authenticated venue telemetry, without O=1 cap.
    function rawVenueRate(address vault) external view returns (uint256) {
        return _rateState[vault].rawVenueRateWad;
    }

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
        )
    {
        RateState storage rate = _rateState[vault];
        return (
            rate.refreshActive,
            rate.refreshAsOf,
            rate.windowStart,
            rate.refreshCursor,
            rate.refreshUpperExclusive,
            rate.refreshFundedNative,
            rate.refreshExposureSeconds
        );
    }

    /// @notice K=1 effective window end for a previously realized receipt.
    function effectiveAsOf(uint64 lastRealizedAt, uint64 timestamp) external pure returns (uint64) {
        if (lastRealizedAt == 0) return timestamp;
        return timestamp <= uint256(lastRealizedAt) + STALE_HOLD ? lastRealizedAt : timestamp - uint64(STALE_HOLD);
    }

    function _ordinaryRate(RateState storage rate) private view returns (uint256) {
        if (rate.refreshActive) {
            if (rate.refreshPriorWasBootstrap && block.timestamp >= ICuratorCarryLedger(rate.ledger).graceEndsAt()) {
                return 0;
            }
            return rate.refreshPriorOrdinaryRateWad;
        }
        if (rate.lastRealizedAt == 0) {
            if (rate.bootstrapSet && block.timestamp < ICuratorCarryLedger(rate.ledger).graceEndsAt()) {
                return rate.bootstrapRateWad;
            }
            return 0;
        }
        return rate.observedFundedRateWad;
    }

    function bandMemberCount(uint256 band) external view returns (uint256) {
        _requireBand(band);
        return _bandMembers[band].length;
    }

    function bandOf(address vault) external view returns (uint256) {
        return _vaultState[vault].band;
    }

    function inSet(address vault) external view returns (bool) {
        return _vaultState[vault].present;
    }

    function liveBandAum(uint256 band) external view returns (uint256) {
        _requireBand(band);
        return _liveBandAum[band];
    }

    /// @notice Inclusive next nonempty live-redemption band. Scans at most 40
    ///         bitmap words and returns `NO_LIVE_BAND` when none remains.
    function nextLiveBand(uint256 from) external view returns (uint256) {
        if (from > MAX_BAND_INDEX) return NO_LIVE_BAND;
        uint256 wordIndex = from >> 8;
        uint256 word = _liveBandBitmap[wordIndex] & (type(uint256).max << (from & 255));
        while (wordIndex < LIVE_BAND_WORDS) {
            if (word != 0) {
                uint256 isolated = word & (~word + 1);
                uint256 band = (wordIndex << 8) + Math.log2(isolated);
                return band <= MAX_BAND_INDEX ? band : NO_LIVE_BAND;
            }
            unchecked {
                ++wordIndex;
            }
            if (wordIndex < LIVE_BAND_WORDS) word = _liveBandBitmap[wordIndex];
        }
        return NO_LIVE_BAND;
    }

    function bandMemberAt(uint256 band, uint256 index) external view returns (address vault, uint256 liveExposure) {
        _requireBand(band);
        vault = _bandMembers[band][index];
        liveExposure = _vaultState[vault].liveExposure;
    }

    /// @notice One redemption candidate without allocating a snapshot page.
    /// @dev Missing cursors, including cursors beyond a swap-pop shortened band,
    ///      return an explicit absence instead of reverting on array bounds.
    function bandMemberAtOrNone(uint256 band, uint256 index)
        external
        view
        returns (bool found, address vault, uint256 liveExposure)
    {
        _requireBand(band);
        address[] storage members = _bandMembers[band];
        if (index >= members.length) return (false, address(0), 0);
        vault = members[index];
        return (true, vault, _vaultState[vault].liveExposure);
    }

    /// @notice Bounded snapshot page for UI and read-only indexer queries.
    /// @dev This cursor is NOT safe to resume a redemption after membership
    ///      mutation: swap-pop may move an unvisited tail member below
    ///      `nextCursor`. A mutating redemption should fetch one candidate with
    ///      `bandMemberAtOrNone`, process it, and advance its external cursor only if
    ///      that candidate remains at the same band/index. When processing
    ///      removes the candidate, retry the same index so the swapped member
    ///      cannot be skipped.
    function bandMembers(uint256 band, uint256 cursor, uint256 limit)
        external
        view
        returns (address[] memory vaults, uint256[] memory liveExposures, uint256 nextCursor)
    {
        _requireBand(band);
        if (limit > MAX_PAGE_SIZE) revert PageTooLarge(limit, MAX_PAGE_SIZE);
        address[] storage members = _bandMembers[band];
        uint256 length = members.length;
        if (cursor >= length || limit == 0) {
            return (new address[](0), new uint256[](0), cursor >= length ? length : cursor);
        }

        uint256 end = cursor + limit;
        if (end > length) end = length;
        uint256 count = end - cursor;
        vaults = new address[](count);
        liveExposures = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            address vault = members[cursor + i];
            vaults[i] = vault;
            liveExposures[i] = _vaultState[vault].liveExposure;
        }
        nextCursor = end;
    }

    function _addMember(uint256 band, address vault, VaultState storage state) private {
        if (state.memberIndexPlusOne != 0) revert CorruptMembership(vault, band);
        address[] storage members = _bandMembers[band];
        members.push(vault);
        uint256 indexPlusOne = members.length;
        if (indexPlusOne > type(uint96).max) revert AggregateOverflow(band, indexPlusOne, 0);
        state.memberIndexPlusOne = uint96(indexPlusOne);
    }

    function _removeMember(uint256 band, address vault, VaultState storage state) private {
        uint256 indexPlusOne = state.memberIndexPlusOne;
        address[] storage members = _bandMembers[band];
        if (indexPlusOne == 0 || indexPlusOne > members.length || members[indexPlusOne - 1] != vault) {
            revert CorruptMembership(vault, band);
        }
        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = members.length - 1;
        if (index != lastIndex) {
            address moved = members[lastIndex];
            members[index] = moved;
            _vaultState[moved].memberIndexPlusOne = uint96(indexPlusOne);
        }
        members.pop();
        state.memberIndexPlusOne = 0;
    }

    function _moveTree(uint256 oldBand, uint256 oldAum, uint256 newBand, uint256 newAum) private {
        if (oldAum == 0 && newAum == 0) return;
        uint256 oldBandAum = oldBand * oldAum;
        uint256 newBandAum = newBand * newAum;
        if (oldBand == newBand) {
            if (oldAum == newAum) return;
            _mutateLeaf(oldBand, oldAum, newAum);
            _propagateDelta(LEAF_COUNT + oldBand, oldAum, oldBandAum, newAum, newBandAum);
            return;
        }
        if (oldAum == 0) {
            _mutateLeaf(newBand, 0, newAum);
            _propagateDelta(LEAF_COUNT + newBand, 0, 0, newAum, newBandAum);
            return;
        }
        if (newAum == 0) {
            _mutateLeaf(oldBand, oldAum, 0);
            _propagateDelta(LEAF_COUNT + oldBand, oldAum, oldBandAum, 0, 0);
            return;
        }

        uint256 oldNode = LEAF_COUNT + oldBand;
        uint256 newNode = LEAF_COUNT + newBand;
        _mutateLeaf(oldBand, oldAum, 0);
        _mutateLeaf(newBand, 0, newAum);

        oldNode = _parent(oldNode);
        newNode = _parent(newNode);
        while (oldNode != newNode) {
            _updateNode(oldNode, oldAum, oldBandAum, 0, 0);
            _updateNode(newNode, 0, 0, newAum, newBandAum);
            oldNode = _parent(oldNode);
            newNode = _parent(newNode);
        }
        while (oldNode != 0) {
            _updateNode(oldNode, oldAum, oldBandAum, newAum, newBandAum);
            oldNode = _parent(oldNode);
        }
    }

    function _moveLiveBand(uint256 oldBand, uint256 oldAum, uint256 newBand, uint256 newAum) private {
        if (oldBand == newBand) {
            if (oldAum == newAum) return;

            uint256 currentAum = _liveBandAum[oldBand];
            uint256 nextAum = currentAum - oldAum + newAum;
            _liveBandAum[oldBand] = nextAum;

            uint256 mask = uint256(1) << (oldBand & 255);
            if (currentAum == 0) {
                _liveBandBitmap[oldBand >> 8] |= mask;
            } else if (nextAum == 0) {
                _liveBandBitmap[oldBand >> 8] &= ~mask;
            }
            return;
        }

        if (oldAum != 0) {
            _liveBandAum[oldBand] -= oldAum;
            if (_liveBandAum[oldBand] == 0) {
                _liveBandBitmap[oldBand >> 8] &= ~(uint256(1) << (oldBand & 255));
            }
        }
        if (newAum != 0) {
            _liveBandAum[newBand] += newAum;
            _liveBandBitmap[newBand >> 8] |= uint256(1) << (newBand & 255);
        }
    }

    function _mutateLeaf(uint256 band, uint256 oldAum, uint256 newAum) private {
        uint256 node = LEAF_COUNT + band;
        Node memory current = _tree[node];
        if (current.aum < oldAum) revert AggregateUnderflow(node, current.aum, oldAum);
        uint256 nextAum = uint256(current.aum) - oldAum + newAum;
        uint256 nextBandAum = band * nextAum;
        _writeNode(node, nextAum, nextBandAum);
    }

    function _propagateDelta(uint256 node, uint256 removeAum, uint256 removeBandAum, uint256 addAum, uint256 addBandAum)
        private
    {
        node = _parent(node);
        while (node != 0) {
            _updateNode(node, removeAum, removeBandAum, addAum, addBandAum);
            node = _parent(node);
        }
    }

    function _updateNode(uint256 node, uint256 removeAum, uint256 removeBandAum, uint256 addAum, uint256 addBandAum)
        private
    {
        Node memory current = _tree[node];
        if (current.aum < removeAum || current.bandAum < removeBandAum) {
            revert AggregateUnderflow(node, current.aum, removeAum);
        }
        _writeNode(
            node, uint256(current.aum) - removeAum + addAum, uint256(current.bandAum) - removeBandAum + addBandAum
        );
    }

    function _parent(uint256 node) private pure returns (uint256) {
        if (node >= LEAF_COUNT) return FIRST_LEAF_PARENT + ((node - LEAF_COUNT) >> 2);
        if (node <= 1) return 0;
        return (node + 2) >> 2;
    }

    function _firstChild(uint256 node) private pure returns (uint256) {
        if (node >= FIRST_LEAF_PARENT) return LEAF_COUNT + ((node - FIRST_LEAF_PARENT) << 2);
        return node * 4 - 2;
    }

    function _writeNode(uint256 node, uint256 aum, uint256 bandAum) private {
        if (aum > MAX_SUPPORTED_AUM || bandAum > type(uint128).max) {
            revert AggregateOverflow(node, aum, bandAum);
        }
        _tree[node] = Node(uint128(aum), uint128(bandAum));
    }

    function _requireBand(uint256 band) private pure {
        if (band > MAX_BAND_INDEX) revert InvalidBand(band);
    }
}
