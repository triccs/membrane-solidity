// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";

interface ICarryLedgerFactoryIdentity {
    function carryLedgerImplementation() external view returns (address);
}

/// @title CuratorCarryLedger
/// @notice Immutable-clone satellite recording carry facts without selecting
///         rate, tranche, fee, reward-conversion, or delayed-yield policy.
/// @dev Every mutation is O(1). Historical endpoint queries are O(log n), with
///      at most 256 binary-search steps. No claim/allocation path is active.
contract CuratorCarryLedger is ICuratorCarryLedger {
    using Math for uint256;

    uint256 private constant WAD = 1e18;
    uint256 public constant MATURATION_DURATION = 7 days;
    uint256 public constant MAX_MATURITY_EXPOSURE = type(uint256).max / type(uint64).max;

    struct IntegralCheckpoint {
        uint64 timestamp;
        uint256 value;
        uint256 cumulative;
    }

    struct VenueFacts {
        uint256 authenticClaimUnits;
        uint256 donatedClaimUnits;
        uint256 remainingBasis;
        uint256 cumulativeClaimUnitSeconds;
        uint256 cumulativeBasisSeconds;
        uint256 receiptGlobalBaseline;
        uint256 receiptBasisBaseline;
        uint256 pendingGlobalShareSeconds;
        uint256 pendingBasisSeconds;
        uint64 lastCheckpointAt;
        uint64 earningFrom;
    }

    struct CuratorTenure {
        address curator;
        uint64 startedAt;
        uint64 endedAt;
    }

    /// @dev Logical monotone stack. Cumulative fields make maturation and C=3
    ///      newest-first closure binary-searchable without walking lots.
    struct MaturityLot {
        uint64 timestamp;
        uint256 cumulativeAmount;
        uint256 cumulativeTimestampAmount;
    }

    address public immutable override implementationSelf = address(this);
    address public override vault;
    address public override factory;
    address public override registry;
    address public override asset;
    uint8 public override assetDecimals;
    uint256 public override assetScale;
    bool public initialized;

    mapping(address => VenueFacts) public venueFacts;
    mapping(address => IntegralCheckpoint[]) private _userCheckpoints;
    IntegralCheckpoint[] private _globalCheckpoints;
    uint256 public override receiptCount;
    mapping(uint256 => bytes32) public override receiptHash;
    uint256 public override withdrawalBatchCount;
    mapping(uint256 => bytes32) public override withdrawalBatchHash;
    CuratorTenure[] private _curatorTenures;
    ExposureCheckpoint[] private _exposureCheckpoints;
    RawObservationLot[] private _rawObservationLots;
    MaturityLot[] private _maturityLots;
    uint256 private _maturityHead;
    uint256 private _maturityTail;
    uint256 private _maturityBaseAmount;
    uint256 private _maturityBaseTimestampAmount;
    uint256 private _matureExposure;
    uint64 public override graceStartedAt;
    uint64 public override graceEndsAt;

    mapping(ReceiptSource => uint256) public eligibleYieldBySource;
    address public currentCurator;

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error NotVault();
    error NotRegistry();
    error ZeroAddress();
    error InvalidDecimals(uint8 decimals);
    error InvalidClaimUnits(address venue, uint256 expected, uint256 actual);
    error InvalidBasis(address venue, uint256 expected, uint256 actual);
    error InvalidShareState(address user, uint256 expected, uint256 actual);
    error InvalidSupplyState(uint256 expected, uint256 actual);
    error InvalidInterval(uint64 earnedFrom, uint64 earnedTo);
    error InvalidBatchSize(uint256 size);
    error InvalidExposureState(uint256 expected, uint256 actual);
    error ExposureSecondsOverflow(uint256 exposure, uint256 elapsed);
    error ExposureCumulativeOverflow(uint256 cumulative, uint256 delta);
    error TimestampOverflow(uint256 timestamp);
    error ObservationIdentityOverflow(uint256 batchId, uint256 entryIndex);
    error InvalidObservationPageSize(uint256 size);
    error InvalidObservationRange(uint256 cursor, uint256 upperExclusive, uint256 lotCount);
    error MaturityExposureTooLarge(uint256 exposure, uint256 maximum);
    error InvalidMaturityState(uint256 expected, uint256 actual);

    event Initialized(
        address indexed factory, address indexed vault, address indexed asset, address registry, uint8 decimals
    );
    event VenueSupplied(address indexed venue, uint256 assetsSpent, uint256 claimUnitsMinted);
    event VenueDonationObserved(address indexed venue, uint256 claimUnits, uint64 observedAt);
    event VenueReceiptRecorded(
        uint256 indexed receiptId,
        address indexed venue,
        ReceiptSource indexed source,
        bytes32 receiptHash,
        uint64 earnedFrom,
        uint64 earnedTo,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 principalRecovery,
        uint256 realizedYield,
        uint256 realizedLoss,
        uint256 roundingUnclassified,
        uint256 globalShareSeconds,
        uint256 venueBasisSeconds
    );
    event WithdrawalBatchCommitted(uint256 indexed batchId, bytes32 indexed batchHash, uint256 entryCount);
    event WithdrawalBatchEntry(
        uint256 indexed batchId,
        uint256 indexed entryIndex,
        address indexed venue,
        uint64 observationFrom,
        uint64 observedAt,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBeforeNative,
        uint256 retiredBasis,
        uint256 basisAfterNative,
        uint256 authenticatedReceived,
        uint256 donatedReceived,
        uint256 roundingUnclassified,
        uint256 principalRecovery,
        uint256 realizedYield,
        uint256 realizedLoss,
        uint256 globalShareSeconds,
        uint256 venueBasisSeconds
    );
    event CuratorTenureOpened(uint256 indexed tenureId, address indexed curator, uint64 startedAt);
    event CuratorTenureClosed(uint256 indexed tenureId, address indexed curator, uint64 endedAt);
    event ExposureCheckpointed(uint64 indexed timestamp, uint256 liveExposure, uint256 cumulativeExposureSeconds);
    event RawObservationLotRecorded(
        uint256 indexed lotIndex,
        uint64 indexed withdrawalBatchId,
        uint32 indexed batchEntryIndex,
        address venue,
        uint64 observationFrom,
        uint64 observationTo,
        uint256 amountNative,
        bytes32 receiptHash
    );
    event MaturityExposureUpdated(
        uint64 indexed timestamp, uint256 matureExposure, uint256 maturingExposure, uint256 avoidanceEligibleExposure
    );

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault();
        _;
    }

    modifier onlyRegistry() {
        if (msg.sender != registry) revert NotRegistry();
        _;
    }

    function initialize(address vault_, address asset_, address registry_) external override {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (vault_ == address(0) || asset_ == address(0) || registry_ == address(0)) revert ZeroAddress();
        (bool ok, bytes memory ret) =
            msg.sender.staticcall(abi.encodeCall(ICarryLedgerFactoryIdentity.carryLedgerImplementation, ()));
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }
        uint8 decimals_ = IERC20Metadata(asset_).decimals();
        if (decimals_ > 77) revert InvalidDecimals(decimals_);
        initialized = true;
        factory = msg.sender;
        vault = vault_;
        asset = asset_;
        registry = registry_;
        assetDecimals = decimals_;
        assetScale = DecimalNormalizer.scale(decimals_);
        emit Initialized(msg.sender, vault_, asset_, registry_, decimals_);
    }

    function recordVenueSupply(
        address venue,
        uint256 assetsSpent,
        uint256 claimUnitsBefore,
        uint256 claimUnitsMinted,
        uint256 basisAfterNative
    ) external override onlyVault {
        if (venue == address(0)) revert ZeroAddress();
        VenueFacts storage facts = venueFacts[venue];
        _syncDonatedClaimUnits(venue, facts, claimUnitsBefore);
        uint256 trackedUnits = facts.authenticClaimUnits + facts.donatedClaimUnits;
        _checkpointVenue(venue, facts, trackedUnits, facts.remainingBasis);
        if (facts.remainingBasis == 0 && claimUnitsMinted != 0) {
            facts.earningFrom = uint64(block.timestamp);
            facts.receiptGlobalBaseline = _globalNow();
            facts.receiptBasisBaseline = facts.cumulativeBasisSeconds;
        }
        if (claimUnitsMinted == 0) {
            if (basisAfterNative != facts.remainingBasis) {
                revert InvalidBasis(venue, facts.remainingBasis, basisAfterNative);
            }
            ReceiptPartition memory failedSupply =
                ReceiptPartition({principalRecovery: 0, realizedYield: 0, realizedLoss: assetsSpent});
            _appendReceipt(
                venue,
                ReceiptSource.AUTHENTICATED_VENUE_RECEIPT,
                uint64(block.timestamp),
                uint64(block.timestamp),
                0,
                0,
                failedSupply,
                0,
                0,
                0
            );
        } else {
            facts.authenticClaimUnits += claimUnitsMinted;
            uint256 expected = facts.remainingBasis + assetsSpent;
            if (basisAfterNative != expected) revert InvalidBasis(venue, expected, basisAfterNative);
            facts.remainingBasis = basisAfterNative;
        }
        emit VenueSupplied(venue, assetsSpent, claimUnitsMinted);
    }

    function recordVenueWithdrawal(
        address venue,
        uint256 received,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBeforeNative
    ) external override onlyVault returns (ReceiptPartition memory partition, uint256 retiredBasis) {
        WithdrawalFact memory fact = WithdrawalFact({
            venue: venue,
            received: received,
            claimUnitsBefore: claimUnitsBefore,
            claimUnitsBurned: claimUnitsBurned,
            basisBeforeNative: basisBeforeNative
        });
        WithdrawalReceipt memory withdrawalReceipt = _processWithdrawal(fact);
        partition = ReceiptPartition({
            principalRecovery: withdrawalReceipt.principalRecovery,
            realizedYield: withdrawalReceipt.realizedYield,
            realizedLoss: withdrawalReceipt.realizedLoss
        });
        retiredBasis = withdrawalReceipt.retiredBasis;
        WithdrawalReceipt[] memory receipts = new WithdrawalReceipt[](1);
        receipts[0] = withdrawalReceipt;
        _commitWithdrawalReceipts(receipts);
    }

    function recordVenueWithdrawalBatch(WithdrawalFact[] calldata input)
        external
        override
        onlyVault
        returns (uint256[] memory realizedLosses, uint256[] memory retiredBases)
    {
        uint256 len = input.length;
        if (len == 0 || len > 8) revert InvalidBatchSize(len);
        WithdrawalReceipt[] memory receipts = new WithdrawalReceipt[](len);
        realizedLosses = new uint256[](len);
        retiredBases = new uint256[](len);
        for (uint256 i; i < len; ++i) {
            WithdrawalFact memory fact = input[i];
            WithdrawalReceipt memory receipt = _processWithdrawal(fact);
            receipts[i] = receipt;
            realizedLosses[i] = receipt.realizedLoss;
            retiredBases[i] = receipt.retiredBasis;
        }
        _commitWithdrawalReceipts(receipts);
    }

    function verifyWithdrawalBatch(uint256 batchId, WithdrawalReceipt[] calldata receipts)
        external
        view
        override
        returns (bool)
    {
        return receipts.length != 0 && receipts.length <= 8 && batchId < withdrawalBatchCount
            && withdrawalBatchHash[batchId] == keccak256(abi.encode(receipts));
    }

    function recordConvertedReward(address venue, uint256 received, uint64 earnedFrom, uint64 earnedTo)
        external
        override
        onlyVault
        returns (uint256 receiptId)
    {
        if (earnedFrom > earnedTo || earnedTo > block.timestamp) revert InvalidInterval(earnedFrom, earnedTo);
        ReceiptPartition memory partition =
            ReceiptPartition({principalRecovery: 0, realizedYield: received, realizedLoss: 0});
        uint256 globalSeconds = _globalAt(earnedTo) - _globalAt(earnedFrom);
        // The conversion hook remains unreachable until its caller can also
        // authenticate a venue-exposure denominator.
        uint256 basisSeconds;
        receiptId = _appendReceipt(
            venue, ReceiptSource.CONVERTED_REWARD, earnedFrom, earnedTo, 0, 0, partition, 0, globalSeconds, basisSeconds
        );
        eligibleYieldBySource[ReceiptSource.CONVERTED_REWARD] += received;
    }

    function recordShareChange(
        address user,
        uint256 balanceBefore,
        uint256 balanceAfter,
        uint256 supplyBefore,
        uint256 supplyAfter
    ) external override onlyVault {
        if (user == address(0)) revert ZeroAddress();
        _checkpointIntegral(_userCheckpoints[user], user, balanceBefore, balanceAfter, false);
        _checkpointIntegral(_globalCheckpoints, address(0), supplyBefore, supplyAfter, true);
    }

    function recordCurator(address nextCurator) external override onlyVault {
        address current = currentCurator;
        if (current == nextCurator) return;
        uint64 nowTs = uint64(block.timestamp);
        uint256 len = _curatorTenures.length;
        if (current != address(0)) {
            CuratorTenure storage prior = _curatorTenures[len - 1];
            prior.endedAt = nowTs;
            emit CuratorTenureClosed(len - 1, current, nowTs);
        }
        currentCurator = nextCurator;
        if (nextCurator != address(0)) {
            _curatorTenures.push(CuratorTenure(nextCurator, nowTs, 0));
            emit CuratorTenureOpened(_curatorTenures.length - 1, nextCurator, nowTs);
        }
    }

    function yieldComponentEligible(ReceiptSource source) external pure override returns (bool) {
        return source == ReceiptSource.AUTHENTICATED_VENUE_RECEIPT || source == ReceiptSource.CONVERTED_REWARD;
    }

    /// @notice Verifies a caller-supplied receipt preimage against the compact
    ///         onchain commitment. Future bounded claims can authenticate
    ///         paged preimages without iterating users or trusting event data.
    function verifyReceipt(uint256 receiptId, Receipt calldata receipt) external view override returns (bool) {
        return receiptId < receiptCount && receiptHash[receiptId] == keccak256(abi.encode(receipt));
    }

    function userCheckpointCount(address user) external view returns (uint256) {
        return _userCheckpoints[user].length;
    }

    function userCheckpointAt(address user, uint256 index) external view returns (IntegralCheckpoint memory) {
        return _userCheckpoints[user][index];
    }

    function globalCheckpointCount() external view returns (uint256) {
        return _globalCheckpoints.length;
    }

    function globalCheckpointAt(uint256 index) external view returns (IntegralCheckpoint memory) {
        return _globalCheckpoints[index];
    }

    function venueState(address venue)
        external
        view
        returns (uint256 claimUnits, uint256 donationFractionWad, uint256 basisNative)
    {
        VenueFacts storage facts = venueFacts[venue];
        claimUnits = facts.authenticClaimUnits + facts.donatedClaimUnits;
        donationFractionWad = claimUnits == 0 ? 0 : facts.donatedClaimUnits.mulDiv(WAD, claimUnits);
        basisNative = facts.remainingBasis;
    }

    function curatorTenureCount() external view returns (uint256) {
        return _curatorTenures.length;
    }

    function curatorTenureAt(uint256 index) external view returns (CuratorTenure memory) {
        return _curatorTenures[index];
    }

    function userShareSecondsBetween(address user, uint64 start, uint64 end) external view returns (uint256) {
        if (start > end || end > block.timestamp) revert InvalidInterval(start, end);
        return _integralAt(_userCheckpoints[user], end) - _integralAt(_userCheckpoints[user], start);
    }

    function globalShareSecondsBetween(uint64 start, uint64 end) external view returns (uint256) {
        if (start > end || end > block.timestamp) revert InvalidInterval(start, end);
        return _integralAt(_globalCheckpoints, end) - _integralAt(_globalCheckpoints, start);
    }

    /// @notice Checkpoint the Registry-authenticated live Transmuter exposure.
    /// @dev Equal before/after values are validated but never append history.
    ///      Multiple changes in one timestamp coalesce into the final value.
    function recordExposureCheckpoint(uint256 beforeExposure, uint256 afterExposure) external override onlyRegistry {
        if (block.timestamp > type(uint64).max) revert TimestampOverflow(block.timestamp);
        if (afterExposure > MAX_MATURITY_EXPOSURE) {
            revert MaturityExposureTooLarge(afterExposure, MAX_MATURITY_EXPOSURE);
        }
        uint256 len = _exposureCheckpoints.length;
        uint256 cumulative;
        if (len == 0) {
            if (beforeExposure != 0) revert InvalidExposureState(0, beforeExposure);
            if (beforeExposure == afterExposure) return;
        } else {
            ExposureCheckpoint storage last = _exposureCheckpoints[len - 1];
            if (last.liveExposure != beforeExposure) {
                revert InvalidExposureState(last.liveExposure, beforeExposure);
            }
            if (beforeExposure == afterExposure) return;
            uint256 elapsed = block.timestamp - last.timestamp;
            if (elapsed != 0 && beforeExposure > type(uint256).max / elapsed) {
                revert ExposureSecondsOverflow(beforeExposure, elapsed);
            }
            uint256 delta = beforeExposure * elapsed;
            if (last.cumulativeExposureSeconds > type(uint256).max - delta) {
                revert ExposureCumulativeOverflow(last.cumulativeExposureSeconds, delta);
            }
            cumulative = last.cumulativeExposureSeconds + delta;
            _recordMaturityChange(beforeExposure, afterExposure, uint64(block.timestamp));
            if (last.timestamp == block.timestamp) {
                last.liveExposure = afterExposure;
                emit ExposureCheckpointed(uint64(block.timestamp), afterExposure, cumulative);
                return;
            }
        }
        if (len == 0) _recordMaturityChange(beforeExposure, afterExposure, uint64(block.timestamp));
        _exposureCheckpoints.push(ExposureCheckpoint(uint64(block.timestamp), afterExposure, cumulative));
        emit ExposureCheckpointed(uint64(block.timestamp), afterExposure, cumulative);
    }

    function liveExposure() external view override returns (uint256) {
        uint256 len = _exposureCheckpoints.length;
        return len == 0 ? 0 : _exposureCheckpoints[len - 1].liveExposure;
    }

    function avoidanceEligibleExposure() external view override returns (uint256) {
        (,,, uint256 eligible) = _maturityStateAt(uint64(block.timestamp));
        return eligible;
    }

    /// @notice Exact seven-day linear maturation after C=3 newest-maturing-first
    ///         closures. Fully mature exposure is returned as one fungible pool.
    /// @dev The sparse timestamp tree makes draws and arbitrary split closures
    ///      bounded to 64 levels, independent of the number of historical lots.
    function maturityStateAt(uint64 timestamp)
        external
        view
        override
        returns (uint256 live, uint256 mature, uint256 maturing, uint256 avoidanceEligible)
    {
        return _maturityStateAt(timestamp);
    }

    function exposureCheckpointCount() external view override returns (uint256) {
        return _exposureCheckpoints.length;
    }

    function exposureCheckpointAt(uint256 index) external view override returns (ExposureCheckpoint memory) {
        return _exposureCheckpoints[index];
    }

    function cumulativeExposureAt(uint64 timestamp) external view override returns (uint256) {
        if (timestamp > block.timestamp) revert InvalidInterval(uint64(block.timestamp), timestamp);
        return _exposureIntegralAt(timestamp);
    }

    function rawObservationLotCount() external view override returns (uint256) {
        return _rawObservationLots.length;
    }

    /// @notice First append-monotone lot whose receipt time can overlap a
    ///         window beginning at `timestamp` (`observationTo > timestamp`).
    function firstRawObservationAfter(uint64 timestamp) external view override returns (uint256) {
        uint256 low;
        uint256 high = _rawObservationLots.length;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (_rawObservationLots[mid].observationTo <= timestamp) low = mid + 1;
            else high = mid;
        }
        return low;
    }

    function rawObservationLotAt(uint256 index) external view override returns (RawObservationLot memory) {
        return _rawObservationLots[index];
    }

    function rawObservationLots(uint256 cursor, uint256 frozenUpperExclusive, uint256 limit)
        external
        view
        override
        returns (RawObservationLot[] memory lots, uint256 nextCursor)
    {
        uint256 count = _rawObservationLots.length;
        if (limit == 0 || limit > 32) revert InvalidObservationPageSize(limit);
        if (cursor > frozenUpperExclusive || frozenUpperExclusive > count) {
            revert InvalidObservationRange(cursor, frozenUpperExclusive, count);
        }
        nextCursor = cursor + limit;
        if (nextCursor > frozenUpperExclusive) nextCursor = frozenUpperExclusive;
        lots = new RawObservationLot[](nextCursor - cursor);
        for (uint256 i; i < lots.length; ++i) {
            lots[i] = _rawObservationLots[cursor + i];
        }
    }

    function verifyRawObservationLot(uint256 lotIndex, WithdrawalReceipt calldata receipt)
        external
        view
        override
        returns (bool)
    {
        if (lotIndex >= _rawObservationLots.length) return false;
        RawObservationLot storage lot = _rawObservationLots[lotIndex];
        return lot.receiptHash == keccak256(abi.encode(receipt)) && lot.venue == receipt.venue
            && lot.observationFrom == receipt.observationFrom && lot.observationTo == receipt.observedAt
            && lot.amountNative == receipt.realizedYield;
    }

    function _checkpointIntegral(
        IntegralCheckpoint[] storage history,
        address user,
        uint256 beforeValue,
        uint256 afterValue,
        bool global
    ) private {
        uint256 len = history.length;
        uint256 cumulative;
        if (len == 0) {
            if (beforeValue != 0) {
                if (global) revert InvalidSupplyState(0, beforeValue);
                revert InvalidShareState(user, 0, beforeValue);
            }
        } else {
            IntegralCheckpoint storage last = history[len - 1];
            if (last.value != beforeValue) {
                if (global) revert InvalidSupplyState(last.value, beforeValue);
                revert InvalidShareState(user, last.value, beforeValue);
            }
            cumulative = last.cumulative + beforeValue * (block.timestamp - last.timestamp);
            if (last.timestamp == block.timestamp) {
                last.value = afterValue;
                last.cumulative = cumulative;
                return;
            }
        }
        history.push(IntegralCheckpoint(uint64(block.timestamp), afterValue, cumulative));
    }

    function _checkpointVenue(address, VenueFacts storage facts, uint256 units, uint256 basis) private {
        uint64 last = facts.lastCheckpointAt;
        if (last != 0) {
            uint256 dt = block.timestamp - last;
            facts.cumulativeClaimUnitSeconds += units * dt;
            facts.cumulativeBasisSeconds += basis * dt;
        }
        facts.lastCheckpointAt = uint64(block.timestamp);
    }

    function _syncDonatedClaimUnits(address venue, VenueFacts storage facts, uint256 physicalClaimUnits) private {
        uint256 tracked = facts.authenticClaimUnits + facts.donatedClaimUnits;
        if (physicalClaimUnits < tracked) revert InvalidClaimUnits(venue, tracked, physicalClaimUnits);
        uint256 donated = physicalClaimUnits - tracked;
        if (donated == 0) return;
        _checkpointVenue(venue, facts, tracked, facts.remainingBasis);
        facts.donatedClaimUnits += donated;
        emit VenueDonationObserved(venue, donated, uint64(block.timestamp));
    }

    function _allocateDonationValue(uint256 received, uint256 donatedBurned, uint256 totalBurned)
        private
        pure
        returns (uint256 donatedFloor, uint256 authenticatedFloor, uint256 roundingUnclassified)
    {
        if (received == 0) return (0, 0, 0);
        if (donatedBurned == 0) return (0, received, 0);
        if (donatedBurned == totalBurned) return (received, 0, 0);
        donatedFloor = received.mulDiv(donatedBurned, totalBurned);
        authenticatedFloor = received.mulDiv(totalBurned - donatedBurned, totalBurned);
        roundingUnclassified = received - donatedFloor - authenticatedFloor;
    }

    function _processWithdrawal(WithdrawalFact memory fact) private returns (WithdrawalReceipt memory receipt) {
        VenueFacts storage facts = venueFacts[fact.venue];
        _syncDonatedClaimUnits(fact.venue, facts, fact.claimUnitsBefore);
        if (fact.claimUnitsBurned > fact.claimUnitsBefore) {
            revert InvalidClaimUnits(fact.venue, fact.claimUnitsBefore, fact.claimUnitsBurned);
        }
        if (facts.remainingBasis != fact.basisBeforeNative) {
            revert InvalidBasis(fact.venue, facts.remainingBasis, fact.basisBeforeNative);
        }

        _checkpointVenue(fact.venue, facts, fact.claimUnitsBefore, facts.remainingBasis);
        uint256 donatedBurned = Math.min(fact.claimUnitsBurned, facts.donatedClaimUnits);
        uint256 authenticBurned = fact.claimUnitsBurned - donatedBurned;
        if (authenticBurned > facts.authenticClaimUnits) {
            revert InvalidClaimUnits(fact.venue, facts.authenticClaimUnits, authenticBurned);
        }
        uint256 retiredBasis = authenticBurned == 0
            ? 0
            : authenticBurned == facts.authenticClaimUnits
                ? fact.basisBeforeNative
                : fact.basisBeforeNative.mulDiv(authenticBurned, facts.authenticClaimUnits);
        uint256 basisAfterNative = fact.basisBeforeNative - retiredBasis;
        (uint256 donatedReceived, uint256 authenticatedReceived, uint256 roundingUnclassified) =
            _allocateDonationValue(fact.received, donatedBurned, fact.claimUnitsBurned);
        uint256 authenticatedUpperBound = authenticatedReceived + roundingUnclassified;
        uint256 principalRecovery = authenticatedReceived < retiredBasis ? authenticatedReceived : retiredBasis;
        uint256 realizedYield = authenticatedReceived > retiredBasis ? authenticatedReceived - retiredBasis : 0;
        uint256 realizedLoss = retiredBasis > authenticatedUpperBound ? retiredBasis - authenticatedUpperBound : 0;

        facts.donatedClaimUnits -= donatedBurned;
        facts.authenticClaimUnits -= authenticBurned;
        facts.remainingBasis = basisAfterNative;

        uint256 globalNow = _globalNow();
        uint256 basisNow = facts.cumulativeBasisSeconds;
        facts.pendingGlobalShareSeconds += globalNow - facts.receiptGlobalBaseline;
        facts.pendingBasisSeconds += basisNow - facts.receiptBasisBaseline;
        bool finalExit = fact.claimUnitsBurned == fact.claimUnitsBefore;
        uint256 globalSeconds = finalExit
            ? facts.pendingGlobalShareSeconds
            : facts.pendingGlobalShareSeconds.mulDiv(fact.claimUnitsBurned, fact.claimUnitsBefore);
        uint256 basisSeconds = finalExit
            ? facts.pendingBasisSeconds
            : facts.pendingBasisSeconds.mulDiv(fact.claimUnitsBurned, fact.claimUnitsBefore);
        facts.pendingGlobalShareSeconds -= globalSeconds;
        facts.pendingBasisSeconds -= basisSeconds;
        uint64 observationFrom = facts.earningFrom;
        uint64 observedAt = uint64(block.timestamp);
        facts.receiptGlobalBaseline = globalNow;
        facts.receiptBasisBaseline = basisNow;
        if (facts.authenticClaimUnits + facts.donatedClaimUnits == 0) facts.earningFrom = observedAt;
        eligibleYieldBySource[ReceiptSource.AUTHENTICATED_VENUE_RECEIPT] += realizedYield;

        receipt = WithdrawalReceipt({
            venue: fact.venue,
            observationFrom: observationFrom,
            observedAt: observedAt,
            claimUnitsBefore: fact.claimUnitsBefore,
            claimUnitsBurned: fact.claimUnitsBurned,
            basisBeforeNative: fact.basisBeforeNative,
            retiredBasis: retiredBasis,
            basisAfterNative: basisAfterNative,
            authenticatedReceived: authenticatedReceived,
            donatedReceived: donatedReceived,
            roundingUnclassified: roundingUnclassified,
            principalRecovery: principalRecovery,
            realizedYield: realizedYield,
            realizedLoss: realizedLoss,
            globalShareSeconds: globalSeconds,
            venueBasisSeconds: basisSeconds
        });
    }

    function _emitWithdrawalEntry(uint256 batchId, uint256 index, WithdrawalReceipt memory receipt) private {
        emit WithdrawalBatchEntry(
            batchId,
            index,
            receipt.venue,
            receipt.observationFrom,
            receipt.observedAt,
            receipt.claimUnitsBefore,
            receipt.claimUnitsBurned,
            receipt.basisBeforeNative,
            receipt.retiredBasis,
            receipt.basisAfterNative,
            receipt.authenticatedReceived,
            receipt.donatedReceived,
            receipt.roundingUnclassified,
            receipt.principalRecovery,
            receipt.realizedYield,
            receipt.realizedLoss,
            receipt.globalShareSeconds,
            receipt.venueBasisSeconds
        );
    }

    function _commitWithdrawalReceipts(WithdrawalReceipt[] memory receipts) private {
        uint256 len = receipts.length;
        uint256 batchId = withdrawalBatchCount;
        bytes32 commitment = keccak256(abi.encode(receipts));
        withdrawalBatchHash[batchId] = commitment;
        withdrawalBatchCount = batchId + 1;
        emit WithdrawalBatchCommitted(batchId, commitment, len);
        for (uint256 i; i < len; ++i) {
            _emitWithdrawalEntry(batchId, i, receipts[i]);
            if (receipts[i].realizedYield != 0) _appendRawObservationLot(batchId, i, receipts[i]);
        }
    }

    function _appendRawObservationLot(uint256 batchId, uint256 entryIndex, WithdrawalReceipt memory receipt) private {
        if (batchId > type(uint64).max || entryIndex > type(uint32).max) {
            revert ObservationIdentityOverflow(batchId, entryIndex);
        }
        bytes32 commitment = keccak256(abi.encode(receipt));
        uint256 lotIndex = _rawObservationLots.length;
        _rawObservationLots.push(
            RawObservationLot({
                venue: receipt.venue,
                observationFrom: receipt.observationFrom,
                batchEntryIndex: uint32(entryIndex),
                observationTo: receipt.observedAt,
                withdrawalBatchId: uint64(batchId),
                amountNative: receipt.realizedYield,
                receiptHash: commitment
            })
        );
        emit RawObservationLotRecorded(
            lotIndex,
            uint64(batchId),
            uint32(entryIndex),
            receipt.venue,
            receipt.observationFrom,
            receipt.observedAt,
            receipt.realizedYield,
            commitment
        );
    }

    function _appendReceipt(
        address venue,
        ReceiptSource source,
        uint64 earnedFrom,
        uint64 earnedTo,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        ReceiptPartition memory partition,
        uint256 roundingUnclassified,
        uint256 globalSeconds,
        uint256 basisSeconds
    ) private returns (uint256 receiptId) {
        receiptId = receiptCount;
        Receipt memory receipt = Receipt({
            venue: venue,
            source: source,
            earnedFrom: earnedFrom,
            earnedTo: earnedTo,
            claimUnitsBefore: claimUnitsBefore,
            claimUnitsBurned: claimUnitsBurned,
            principalRecovery: partition.principalRecovery,
            realizedYield: partition.realizedYield,
            realizedLoss: partition.realizedLoss,
            roundingUnclassified: roundingUnclassified,
            globalShareSeconds: globalSeconds,
            venueBasisSeconds: basisSeconds
        });
        bytes32 commitment = keccak256(abi.encode(receipt));
        receiptHash[receiptId] = commitment;
        receiptCount = receiptId + 1;
        emit VenueReceiptRecorded(
            receiptId,
            venue,
            source,
            commitment,
            earnedFrom,
            earnedTo,
            claimUnitsBefore,
            claimUnitsBurned,
            partition.principalRecovery,
            partition.realizedYield,
            partition.realizedLoss,
            roundingUnclassified,
            globalSeconds,
            basisSeconds
        );
    }

    function _globalAt(uint64 timestamp) private view returns (uint256) {
        return _integralAt(_globalCheckpoints, timestamp);
    }

    function _globalNow() private view returns (uint256) {
        uint256 len = _globalCheckpoints.length;
        if (len == 0) return 0;
        IntegralCheckpoint storage point = _globalCheckpoints[len - 1];
        return point.cumulative + point.value * (block.timestamp - point.timestamp);
    }

    function _integralAt(IntegralCheckpoint[] storage history, uint64 timestamp) private view returns (uint256) {
        uint256 len = history.length;
        if (len == 0 || timestamp < history[0].timestamp) return 0;
        uint256 lo;
        uint256 hi = len;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (history[mid].timestamp <= timestamp) lo = mid;
            else hi = mid;
        }
        IntegralCheckpoint storage point = history[lo];
        return point.cumulative + point.value * (timestamp - point.timestamp);
    }

    function _exposureIntegralAt(uint64 timestamp) private view returns (uint256) {
        uint256 len = _exposureCheckpoints.length;
        if (len == 0 || timestamp < _exposureCheckpoints[0].timestamp) return 0;
        uint256 lo;
        uint256 hi = len;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (_exposureCheckpoints[mid].timestamp <= timestamp) lo = mid;
            else hi = mid;
        }
        ExposureCheckpoint storage point = _exposureCheckpoints[lo];
        uint256 elapsed = timestamp - point.timestamp;
        if (elapsed != 0 && point.liveExposure > type(uint256).max / elapsed) {
            revert ExposureSecondsOverflow(point.liveExposure, elapsed);
        }
        uint256 delta = point.liveExposure * elapsed;
        if (point.cumulativeExposureSeconds > type(uint256).max - delta) {
            revert ExposureCumulativeOverflow(point.cumulativeExposureSeconds, delta);
        }
        return point.cumulativeExposureSeconds + delta;
    }

    function _recordMaturityChange(uint256 beforeExposure, uint256 afterExposure, uint64 nowTs) private {
        (uint256 pending,) = _maturingTotals();
        uint256 tracked = _matureExposure + pending;
        if (tracked != beforeExposure) revert InvalidMaturityState(beforeExposure, tracked);
        if (afterExposure == 0) {
            _matureExposure = 0;
            _resetMaturing();
            emit MaturityExposureUpdated(nowTs, 0, 0, 0);
            return;
        }
        _matureExpired(nowTs);

        if (afterExposure > beforeExposure) {
            uint256 added = afterExposure - beforeExposure;
            _appendMaturityLot(nowTs, added);
            if (graceStartedAt == 0) {
                graceStartedAt = nowTs;
                graceEndsAt = nowTs + uint64(MATURATION_DURATION);
            }
        } else {
            uint256 removed = beforeExposure - afterExposure;
            uint256 fromMaturing = _consumeNewest(removed);
            uint256 fromMature = removed - fromMaturing;
            if (fromMature > _matureExposure) revert InvalidMaturityState(beforeExposure, tracked);
            _matureExposure -= fromMature;
        }

        (,, uint256 maturing, uint256 eligible) = _maturityStateAt(nowTs);
        emit MaturityExposureUpdated(nowTs, _matureExposure, maturing, eligible);
    }

    function _matureExpired(uint64 nowTs) private {
        if (_maturityHead == _maturityTail || nowTs < MATURATION_DURATION) return;
        uint64 cutoff = nowTs - uint64(MATURATION_DURATION);
        uint256 nextHead = _firstMaturityAfter(cutoff);
        if (nextHead == _maturityHead) return;
        MaturityLot storage lastExpired = _maturityLots[nextHead - 1];
        uint256 expired = lastExpired.cumulativeAmount - _maturityBaseAmount;
        _matureExposure += expired;
        _maturityBaseAmount = lastExpired.cumulativeAmount;
        _maturityBaseTimestampAmount = lastExpired.cumulativeTimestampAmount;
        _maturityHead = nextHead;
        if (nextHead == _maturityTail) _resetMaturing();
    }

    function _maturityStateAt(uint64 timestamp)
        private
        view
        returns (uint256 live, uint256 mature, uint256 maturing, uint256 avoidanceEligible)
    {
        if (timestamp > block.timestamp) revert InvalidInterval(uint64(block.timestamp), timestamp);
        uint256 checkpointCount = _exposureCheckpoints.length;
        if (checkpointCount != 0 && timestamp < _exposureCheckpoints[checkpointCount - 1].timestamp) {
            revert InvalidInterval(_exposureCheckpoints[checkpointCount - 1].timestamp, timestamp);
        }

        (uint256 pending, uint256 pendingTimestampAmount) = _maturingTotals();
        uint256 expired;
        uint256 expiredTimestampAmount;
        if (_maturityHead != _maturityTail && timestamp >= MATURATION_DURATION) {
            uint256 virtualHead = _firstMaturityAfter(timestamp - uint64(MATURATION_DURATION));
            if (virtualHead != _maturityHead) {
                MaturityLot storage lastExpired = _maturityLots[virtualHead - 1];
                expired = lastExpired.cumulativeAmount - _maturityBaseAmount;
                expiredTimestampAmount = lastExpired.cumulativeTimestampAmount - _maturityBaseTimestampAmount;
            }
        }
        mature = _matureExposure + expired;
        maturing = pending - expired;
        uint256 maturingTimestampAmount = pendingTimestampAmount - expiredTimestampAmount;
        uint256 weightedAge = maturing * uint256(timestamp) - maturingTimestampAmount;
        avoidanceEligible = mature + weightedAge / MATURATION_DURATION;
        live = mature + maturing;
    }

    function _appendMaturityLot(uint64 timestamp, uint256 amount) private {
        uint256 tail = _maturityTail;
        if (tail != _maturityHead && _maturityLots[tail - 1].timestamp == timestamp) {
            MaturityLot storage last = _maturityLots[tail - 1];
            last.cumulativeAmount += amount;
            last.cumulativeTimestampAmount += amount * uint256(timestamp);
            return;
        }
        uint256 priorAmount = tail == _maturityHead ? _maturityBaseAmount : _maturityLots[tail - 1].cumulativeAmount;
        uint256 priorTimestampAmount =
            tail == _maturityHead ? _maturityBaseTimestampAmount : _maturityLots[tail - 1].cumulativeTimestampAmount;
        MaturityLot memory lot = MaturityLot({
            timestamp: timestamp,
            cumulativeAmount: priorAmount + amount,
            cumulativeTimestampAmount: priorTimestampAmount + amount * uint256(timestamp)
        });
        if (tail == _maturityLots.length) _maturityLots.push(lot);
        else _maturityLots[tail] = lot;
        _maturityTail = tail + 1;
    }

    function _consumeNewest(uint256 amount) private returns (uint256 consumed) {
        (uint256 pending,) = _maturingTotals();
        consumed = Math.min(amount, pending);
        if (consumed == 0) return 0;
        uint256 remaining = pending - consumed;
        if (remaining == 0) {
            _resetMaturing();
            return consumed;
        }
        uint256 targetCumulative = _maturityBaseAmount + remaining;
        uint256 index = _firstMaturityAmountAtLeast(targetCumulative);
        MaturityLot storage boundary = _maturityLots[index];
        if (boundary.cumulativeAmount != targetCumulative) {
            uint256 priorAmount =
                index == _maturityHead ? _maturityBaseAmount : _maturityLots[index - 1].cumulativeAmount;
            uint256 priorTimestampAmount = index == _maturityHead
                ? _maturityBaseTimestampAmount
                : _maturityLots[index - 1].cumulativeTimestampAmount;
            boundary.cumulativeAmount = targetCumulative;
            boundary.cumulativeTimestampAmount =
                priorTimestampAmount + (targetCumulative - priorAmount) * uint256(boundary.timestamp);
        }
        _maturityTail = index + 1;
    }

    function _firstMaturityAfter(uint64 timestamp) private view returns (uint256) {
        uint256 low = _maturityHead;
        uint256 high = _maturityTail;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (_maturityLots[mid].timestamp <= timestamp) low = mid + 1;
            else high = mid;
        }
        return low;
    }

    function _firstMaturityAmountAtLeast(uint256 target) private view returns (uint256) {
        uint256 low = _maturityHead;
        uint256 high = _maturityTail;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (_maturityLots[mid].cumulativeAmount < target) low = mid + 1;
            else high = mid;
        }
        return low;
    }

    function _maturingTotals() private view returns (uint256 amount, uint256 timestampAmount) {
        if (_maturityHead == _maturityTail) return (0, 0);
        MaturityLot storage last = _maturityLots[_maturityTail - 1];
        return
            (last.cumulativeAmount - _maturityBaseAmount, last.cumulativeTimestampAmount - _maturityBaseTimestampAmount);
    }

    function _resetMaturing() private {
        _maturityHead = 0;
        _maturityTail = 0;
        _maturityBaseAmount = 0;
        _maturityBaseTimestampAmount = 0;
    }
}
