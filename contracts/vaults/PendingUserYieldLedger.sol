// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CuratorCarryLedger} from "./CuratorCarryLedger.sol";

interface IPendingUserYieldLedgerFactoryIdentity {
    function pendingUserYieldLedgerImplementation() external view returns (address);
}

/// @title PendingUserYieldLedger
/// @notice No-custody ownership ledger for one CuratorVault's rolling seven-day
///         reserve of realized user yield.
/// @dev Each funded lot keeps its original earning interval. User ownership is
///      computed from the bound share-time history, so a late depositor receives
///      no earlier yield and a user that exits keeps the claim already earned.
///      This dormant satellite deliberately does not choose waterfall ordering,
///      allocate division residue, move tokens, or classify roundingUnclassified.
contract PendingUserYieldLedger {
    uint256 public constant HOLD_PERIOD = 7 days;
    uint256 public constant MAX_LOTS_PER_CALL = 32;

    struct Lot {
        bytes32 sourceKey;
        uint64 earningFrom;
        uint64 earningTo;
        uint64 recognizedAt;
        uint64 unlockAt;
        uint256 fundedNative;
        uint256 remainingNative;
        uint256 totalShareSeconds;
    }

    struct ClaimRecord {
        uint256 amountNative;
        uint256 remainderNumerator;
        bool processed;
    }

    address public immutable implementationSelf = address(this);
    address public factory;
    address public vault;
    CuratorCarryLedger public carryLedger;
    bool public initialized;

    uint256 public lotCount;
    uint256 public maturityCursor;
    /// @notice Amount not yet moved through the bounded maturity cursor.
    /// @dev This accounting total may include timestamp-matured lots until a
    ///      checkpoint runs. `backstopAvailable(lotId)` is the exact-time guard.
    uint256 public pendingNative;
    uint256 public maturedUnclaimedNative;
    uint256 public totalFundedNative;
    uint256 public totalPendingConsumedNative;
    uint256 public totalClaimedNative;

    mapping(uint256 lotId => Lot) private _lots;
    mapping(bytes32 sourceKey => uint256 lotIdPlusOne) private _sourceLot;
    mapping(bytes32 consumptionKey => bytes32 factsHash) private _pendingConsumptions;
    mapping(address user => uint256 cursor) public userClaimCursor;
    mapping(uint256 lotId => mapping(address user => ClaimRecord)) private _claimRecords;

    event YieldLotFunded(
        uint256 indexed lotId,
        bytes32 indexed sourceKey,
        uint256 amountNative,
        uint64 earningFrom,
        uint64 earningTo,
        uint64 recognizedAt,
        uint64 unlockAt,
        uint256 totalShareSeconds
    );
    event Initialized(address indexed factory, address indexed vault, address indexed carryLedger);
    event YieldLotReplay(uint256 indexed lotId, bytes32 indexed sourceKey);
    event MaturityCheckpointed(uint256 indexed fromLot, uint256 indexed toLot, uint256 maturedNative);
    event PendingYieldConsumed(
        uint256 indexed lotId, bytes32 indexed consumptionKey, uint256 amountNative, uint256 remainingNative
    );
    event UserYieldClaimed(
        address indexed user,
        uint256 indexed lotId,
        uint256 amountNative,
        uint256 remainderNumerator,
        uint256 remainderDenominator
    );

    error ZeroAddress();
    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error CarryLedgerFactoryMismatch(address expectedFactory, address actualFactory);
    error CarryLedgerVaultMismatch(address expectedVault, address actualVault);
    error NotVault(address caller);
    error InvalidSourceKey();
    error SourceKeyConflict(bytes32 sourceKey);
    error ConsumptionKeyConflict(bytes32 consumptionKey);
    error InvalidAmount();
    error InvalidInterval(uint256 earningFrom, uint256 earningTo, uint256 nowTs);
    error EmptyShareTime(uint256 earningFrom, uint256 earningTo);
    error InvalidPageSize(uint256 maxLots);
    error TimestampOverflow(uint256 timestamp);
    error LotNotFound(uint256 lotId);
    error LotAlreadyMatured(uint256 lotId, uint256 unlockAt, uint256 nowTs);
    error PendingConsumptionExceedsLot(uint256 lotId, uint256 requestedNative, uint256 availableNative);
    error InvalidShareTime(uint256 userShareSeconds, uint256 totalShareSeconds);

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault(msg.sender);
        _;
    }

    /// @notice One-shot clone initialization by the factory that advertises
    ///         this exact shared implementation.
    function initialize(address vault_, address carryLedger_) external {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (vault_ == address(0) || carryLedger_ == address(0) || carryLedger_.code.length == 0) revert ZeroAddress();
        (bool ok, bytes memory ret) = msg.sender
            .staticcall(abi.encodeCall(IPendingUserYieldLedgerFactoryIdentity.pendingUserYieldLedgerImplementation, ()));
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }
        address historyFactory = CuratorCarryLedger(carryLedger_).factory();
        if (historyFactory != msg.sender) revert CarryLedgerFactoryMismatch(msg.sender, historyFactory);
        address historyVault = CuratorCarryLedger(carryLedger_).vault();
        if (historyVault != vault_) revert CarryLedgerVaultMismatch(vault_, historyVault);
        initialized = true;
        factory = msg.sender;
        vault = vault_;
        carryLedger = CuratorCarryLedger(carryLedger_);
        emit Initialized(msg.sender, vault_, carryLedger_);
    }

    /// @notice Records actual realized user yield once. Replaying the same
    ///         source key and facts returns the original lot without duplication.
    function fundLot(bytes32 sourceKey, uint256 amountNative, uint64 earningFrom, uint64 earningTo)
        external
        onlyVault
        returns (uint256 lotId, bool created)
    {
        if (sourceKey == bytes32(0)) revert InvalidSourceKey();
        uint256 existing = _sourceLot[sourceKey];
        if (existing != 0) {
            lotId = existing - 1;
            Lot storage prior = _lots[lotId];
            if (prior.fundedNative != amountNative || prior.earningFrom != earningFrom || prior.earningTo != earningTo) revert SourceKeyConflict(sourceKey);
            emit YieldLotReplay(lotId, sourceKey);
            return (lotId, false);
        }
        if (amountNative == 0) revert InvalidAmount();
        uint256 nowTs = block.timestamp;
        if (earningFrom >= earningTo || earningTo > nowTs) {
            revert InvalidInterval(earningFrom, earningTo, nowTs);
        }
        if (nowTs > type(uint64).max - HOLD_PERIOD) revert TimestampOverflow(nowTs);

        uint256 totalSeconds = carryLedger.globalShareSecondsBetween(earningFrom, earningTo);
        if (totalSeconds == 0) revert EmptyShareTime(earningFrom, earningTo);

        lotId = lotCount++;
        uint64 recognizedAt = uint64(nowTs);
        uint64 unlockAt = uint64(nowTs + HOLD_PERIOD);
        _lots[lotId] = Lot({
            sourceKey: sourceKey,
            earningFrom: earningFrom,
            earningTo: earningTo,
            recognizedAt: recognizedAt,
            unlockAt: unlockAt,
            fundedNative: amountNative,
            remainingNative: amountNative,
            totalShareSeconds: totalSeconds
        });
        _sourceLot[sourceKey] = lotId + 1;
        pendingNative += amountNative;
        totalFundedNative += amountNative;
        created = true;

        emit YieldLotFunded(
            lotId, sourceKey, amountNative, earningFrom, earningTo, recognizedAt, unlockAt, totalSeconds
        );
    }

    /// @notice Advances the global maturity prefix by at most `maxLots`.
    /// @dev A lot is never pending at `unlockAt`; callers may checkpoint in
    ///      pages without changing the timestamp at which user ownership vests.
    function checkpointMaturity(uint256 maxLots) public returns (uint256 nextCursor, uint256 maturedNative) {
        _validatePage(maxLots);
        uint256 cursor = maturityCursor;
        uint256 end = cursor + maxLots;
        uint256 count = lotCount;
        if (end > count) end = count;
        uint256 start = cursor;

        while (cursor < end) {
            Lot storage lot_ = _lots[cursor];
            if (block.timestamp < lot_.unlockAt) break;
            uint256 remaining = lot_.remainingNative;
            pendingNative -= remaining;
            maturedUnclaimedNative += remaining;
            maturedNative += remaining;
            unchecked {
                ++cursor;
            }
        }
        maturityCursor = cursor;
        nextCursor = cursor;
        if (cursor != start) emit MaturityCheckpointed(start, cursor, maturedNative);
    }

    /// @notice Applies a caller-selected reduction to a still-pending lot.
    /// @dev Selection/order belongs to the future waterfall. Reducing the lot's
    ///      numerator applies the loss pro rata to every member of that cohort.
    function consumePendingLot(uint256 lotId, uint256 amountNative, bytes32 consumptionKey)
        external
        onlyVault
        returns (bool applied)
    {
        if (consumptionKey == bytes32(0)) revert InvalidSourceKey();
        if (lotId >= lotCount) revert LotNotFound(lotId);
        bytes32 factsHash = keccak256(abi.encode(lotId, amountNative));
        bytes32 priorHash = _pendingConsumptions[consumptionKey];
        if (priorHash != bytes32(0)) {
            if (priorHash != factsHash) revert ConsumptionKeyConflict(consumptionKey);
            return false;
        }
        Lot storage lot_ = _lots[lotId];
        if (block.timestamp >= lot_.unlockAt) {
            revert LotAlreadyMatured(lotId, lot_.unlockAt, block.timestamp);
        }
        if (amountNative > lot_.remainingNative) {
            revert PendingConsumptionExceedsLot(lotId, amountNative, lot_.remainingNative);
        }
        if (amountNative == 0) revert InvalidAmount();

        _pendingConsumptions[consumptionKey] = factsHash;
        lot_.remainingNative -= amountNative;
        pendingNative -= amountNative;
        totalPendingConsumedNative += amountNative;
        emit PendingYieldConsumed(lotId, consumptionKey, amountNative, lot_.remainingNative);
        return true;
    }

    /// @notice Materializes at most `maxLots` globally matured lots for a user.
    /// @dev The bound vault performs any token transfer. Every per-lot division
    ///      remainder is retained verbatim and is neither reassigned nor swept.
    function claimMatured(address user, uint256 maxLots)
        external
        onlyVault
        returns (uint256 amountNative, uint256 nextCursor)
    {
        if (user == address(0)) revert ZeroAddress();
        _validatePage(maxLots);
        uint256 cursor = userClaimCursor[user];
        uint256 matureEnd = maturityCursor;
        uint256 end = cursor + maxLots;
        if (end > matureEnd) end = matureEnd;

        while (cursor < end) {
            ClaimRecord storage record = _claimRecords[cursor][user];
            if (!record.processed) {
                Lot storage lot_ = _lots[cursor];
                uint256 userSeconds = carryLedger.userShareSecondsBetween(user, lot_.earningFrom, lot_.earningTo);
                if (userSeconds > lot_.totalShareSeconds) {
                    revert InvalidShareTime(userSeconds, lot_.totalShareSeconds);
                }
                uint256 entitlement = Math.mulDiv(lot_.remainingNative, userSeconds, lot_.totalShareSeconds);
                uint256 remainder = mulmod(lot_.remainingNative, userSeconds, lot_.totalShareSeconds);
                record.amountNative = entitlement;
                record.remainderNumerator = remainder;
                record.processed = true;
                amountNative += entitlement;
                emit UserYieldClaimed(user, cursor, entitlement, remainder, lot_.totalShareSeconds);
            }
            unchecked {
                ++cursor;
            }
        }

        if (amountNative != 0) {
            maturedUnclaimedNative -= amountNative;
            totalClaimedNative += amountNative;
        }
        userClaimCursor[user] = cursor;
        nextCursor = cursor;
    }

    function lot(uint256 lotId) external view returns (Lot memory) {
        if (lotId >= lotCount) revert LotNotFound(lotId);
        return _lots[lotId];
    }

    function sourceLot(bytes32 sourceKey) external view returns (bool exists, uint256 lotId) {
        uint256 stored = _sourceLot[sourceKey];
        exists = stored != 0;
        if (exists) lotId = stored - 1;
    }

    function pendingConsumption(bytes32 consumptionKey) external view returns (bytes32 factsHash) {
        return _pendingConsumptions[consumptionKey];
    }

    function backstopAvailable(uint256 lotId) external view returns (uint256 amountNative) {
        if (lotId >= lotCount) revert LotNotFound(lotId);
        Lot storage lot_ = _lots[lotId];
        if (block.timestamp < lot_.unlockAt) amountNative = lot_.remainingNative;
    }

    function claimRecord(uint256 lotId, address user) external view returns (ClaimRecord memory) {
        if (lotId >= lotCount) revert LotNotFound(lotId);
        return _claimRecords[lotId][user];
    }

    function previewLotClaim(uint256 lotId, address user)
        external
        view
        returns (uint256 amountNative, uint256 remainderNumerator, uint256 remainderDenominator, bool processed)
    {
        if (lotId >= lotCount) revert LotNotFound(lotId);
        ClaimRecord storage record = _claimRecords[lotId][user];
        if (record.processed) {
            return (record.amountNative, record.remainderNumerator, _lots[lotId].totalShareSeconds, true);
        }
        Lot storage lot_ = _lots[lotId];
        uint256 userSeconds = carryLedger.userShareSecondsBetween(user, lot_.earningFrom, lot_.earningTo);
        if (userSeconds > lot_.totalShareSeconds) revert InvalidShareTime(userSeconds, lot_.totalShareSeconds);
        amountNative = Math.mulDiv(lot_.remainingNative, userSeconds, lot_.totalShareSeconds);
        remainderNumerator = mulmod(lot_.remainingNative, userSeconds, lot_.totalShareSeconds);
        remainderDenominator = lot_.totalShareSeconds;
    }

    /// @notice Exact whole-native conservation. Per-user fractional numerators
    ///         remain attached to claim records and are not assigned an owner.
    function conservation()
        external
        view
        returns (
            uint256 fundedNative,
            uint256 pendingNative_,
            uint256 maturedUnclaimedNative_,
            uint256 pendingConsumedNative,
            uint256 claimedNative,
            bool conserved
        )
    {
        fundedNative = totalFundedNative;
        pendingNative_ = pendingNative;
        maturedUnclaimedNative_ = maturedUnclaimedNative;
        pendingConsumedNative = totalPendingConsumedNative;
        claimedNative = totalClaimedNative;
        conserved = fundedNative == pendingNative_ + maturedUnclaimedNative_ + pendingConsumedNative + claimedNative;
    }

    function _validatePage(uint256 maxLots) private pure {
        if (maxLots == 0 || maxLots > MAX_LOTS_PER_CALL) revert InvalidPageSize(maxLots);
    }
}
