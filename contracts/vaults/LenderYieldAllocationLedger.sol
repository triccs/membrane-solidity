// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {SacrificeLedger} from "../SacrificeLedger.sol";
import {ILenderYieldAllocationLedger} from "../interfaces/ILenderYieldAllocationLedger.sol";

interface ILenderYieldAllocationLedgerFactoryIdentity {
    function lenderYieldAllocationLedgerImplementation() external view returns (address);
}

/// @title LenderYieldAllocationLedger
/// @notice Dormant, no-custody historical allocation for one CuratorVault's
///         immutable lender-yield liabilities.
/// @dev Liability creation fixes an 80% junior / 20% senior split, with the
///      indivisible complement assigned to senior. Every later installment is
///      split from cumulative funding targets, so payment partitioning cannot
///      change tranche totals. Lots read the bound SacrificeLedger's historical
///      share-time; no holder iteration, token movement, or production caller
///      exists here. The opaque tranche asset is retained without selecting the
///      unresolved CuratorVault-to-Transmuter asset-key policy.
contract LenderYieldAllocationLedger is ILenderYieldAllocationLedger {
    uint256 public constant ALLOCATION_SCALE = 1e36;
    uint256 public constant MAX_LOTS_PER_CALL = 32;
    uint256 private constant NO_LOT = type(uint256).max;

    address public immutable override implementationSelf = address(this);
    address public override factory;
    address public override vault;
    address public override historySource;
    bool public override initialized;

    struct CompactLiability {
        bytes32 liabilityKey;
        bytes32 trancheAsset;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 totalDue;
        uint256 fundedNative;
    }

    struct CompactFundingRecord {
        bytes32 settlementKey;
        bytes32 consumptionId;
        uint256 liabilityId;
        uint256 amountNative;
        uint256 cumulativeFundedAfter;
        uint256 firstLotId;
    }

    struct CompactAllocationLot {
        uint256 liabilityId;
        uint256 fundingId;
        bytes32 trancheAsset;
        bool junior;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 amountNative;
        uint256 totalShareSeconds;
        uint256 indexWhole;
        uint256 indexFraction;
    }

    uint256 public override liabilityCount;
    uint256 public override fundingCount;
    uint256 public override lotCount;
    uint256 public override totalLiabilityNative;
    uint256 public override totalFundedNative;
    uint256 public override totalJuniorDue;
    uint256 public override totalJuniorFunded;
    uint256 public override totalIndexedNative;
    uint256 public override totalIndexedFraction;
    uint256 public override totalUnallocatedNative;
    uint256 public override totalUnallocatedFraction;
    uint256 public override totalMaterializedNative;
    uint256 public override totalMaterializedFraction;

    mapping(uint256 liabilityId => CompactLiability facts) private _liabilities;
    mapping(bytes32 liabilityKey => uint256 liabilityIdPlusOne) private _liabilityIds;
    mapping(uint256 fundingId => CompactFundingRecord facts) private _fundingRecords;
    mapping(bytes32 consumptionId => uint256 fundingIdPlusOne) private _fundingIds;
    mapping(bytes32 consumptionId => bytes32 factsHash) private _fundingFacts;
    mapping(uint256 lotId => CompactAllocationLot facts) private _lots;
    mapping(address user => UserAccount account) private _userAccounts;

    event Initialized(address indexed factory, address indexed vault, address indexed historySource);
    event LiabilityRecorded(
        uint256 indexed liabilityId,
        bytes32 indexed liabilityKey,
        bytes32 indexed trancheAsset,
        uint256 totalDue,
        uint256 juniorDue,
        uint256 seniorDue,
        uint64 earningFrom,
        uint64 earningTo
    );
    event LiabilityReplay(uint256 indexed liabilityId, bytes32 indexed liabilityKey);
    event AllocationLotRecorded(
        uint256 indexed lotId,
        uint256 indexed liabilityId,
        uint256 indexed fundingId,
        bool junior,
        uint256 amountNative,
        uint256 totalShareSeconds,
        uint256 unallocatedNative,
        uint256 unallocatedFraction
    );
    event FundingRecorded(
        uint256 indexed fundingId,
        uint256 indexed liabilityId,
        bytes32 indexed consumptionId,
        address originVault,
        bytes32 settlementKey,
        uint256 amountNative,
        uint256 juniorDelta,
        uint256 seniorDelta
    );
    event FundingReplay(uint256 indexed fundingId, bytes32 indexed consumptionId);
    event UserMaterialized(
        address indexed user,
        uint256 indexed fromLot,
        uint256 indexed toLot,
        uint256 newlyClaimableNative,
        uint256 claimableNative,
        uint256 remainderScaled
    );

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error ZeroAddress();
    error NotContract(address account);
    error NotVault(address caller);
    error InvalidIdentity();
    error InvalidAmount();
    error InvalidInterval(uint256 earningFrom, uint256 earningTo, uint256 currentTime);
    error LiabilityNotFound(uint256 liabilityId);
    error FundingNotFound(uint256 fundingId);
    error LotNotFound(uint256 lotId);
    error LiabilityKeyConflict(bytes32 liabilityKey);
    error ConsumptionConflict(bytes32 consumptionId);
    error Overfunding(uint256 requestedNative, uint256 outstandingNative);
    error EmptyHistory(bytes32 trancheAsset, bool junior, uint256 earningFrom, uint256 earningTo);
    error InvalidHistory(uint256 userShareSeconds, uint256 totalShareSeconds);
    error InvalidPageSize(uint256 maxLots);

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault(msg.sender);
        _;
    }

    /// @notice Initializes one deterministic-clone-compatible per-vault ledger.
    /// @dev The factory self-report authenticates clone consistency. A future
    ///      production cutover must separately pin the canonical factory and
    ///      history instance; no such construction or caller exists yet.
    function initialize(address vault_, address historySource_) external override {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (vault_ == address(0) || historySource_ == address(0)) revert ZeroAddress();
        if (historySource_.code.length == 0) revert NotContract(historySource_);
        (bool ok, bytes memory ret) = msg.sender
            .staticcall(
                abi.encodeCall(
                    ILenderYieldAllocationLedgerFactoryIdentity.lenderYieldAllocationLedgerImplementation, ()
                )
            );
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }

        initialized = true;
        factory = msg.sender;
        vault = vault_;
        historySource = historySource_;
        emit Initialized(msg.sender, vault_, historySource_);
    }

    function recordLiability(
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint64 earningFrom,
        uint64 earningTo,
        uint256 totalDue
    ) external override onlyVault returns (uint256 liabilityId, bool created) {
        if (liabilityKey == bytes32(0) || trancheAsset == bytes32(0)) revert InvalidIdentity();
        if (totalDue == 0) revert InvalidAmount();
        uint256 nowTs = block.timestamp;
        if (earningFrom >= earningTo || earningTo > nowTs) {
            revert InvalidInterval(earningFrom, earningTo, nowTs);
        }

        uint256 existing = _liabilityIds[liabilityKey];
        if (existing != 0) {
            liabilityId = existing - 1;
            CompactLiability storage prior = _liabilities[liabilityId];
            if (
                prior.trancheAsset != trancheAsset || prior.earningFrom != earningFrom || prior.earningTo != earningTo
                    || prior.totalDue != totalDue
            ) revert LiabilityKeyConflict(liabilityKey);
            emit LiabilityReplay(liabilityId, liabilityKey);
            return (liabilityId, false);
        }

        (uint256 juniorDue, uint256 seniorDue) = _split(totalDue);
        liabilityId = liabilityCount++;
        _liabilities[liabilityId] = CompactLiability({
            liabilityKey: liabilityKey,
            trancheAsset: trancheAsset,
            earningFrom: earningFrom,
            earningTo: earningTo,
            totalDue: totalDue,
            fundedNative: 0
        });
        _liabilityIds[liabilityKey] = liabilityId + 1;
        totalLiabilityNative += totalDue;
        totalJuniorDue += juniorDue;
        created = true;

        emit LiabilityRecorded(
            liabilityId, liabilityKey, trancheAsset, totalDue, juniorDue, seniorDue, earningFrom, earningTo
        );
    }

    function preflightFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        public
        view
        override
        returns (FundingPreview memory preview)
    {
        if (settlementKey == bytes32(0) || consumptionId == bytes32(0)) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        if (liabilityId >= liabilityCount) revert LiabilityNotFound(liabilityId);

        bytes32 factsHash = _fundingHash(liabilityId, settlementKey, amountNative);
        bytes32 priorHash = _fundingFacts[consumptionId];
        if (priorHash != bytes32(0)) {
            if (priorHash != factsHash) revert ConsumptionConflict(consumptionId);
            uint256 priorId = _fundingIds[consumptionId] - 1;
            CompactFundingRecord storage prior = _fundingRecords[priorId];
            CompactLiability storage priorLiability = _liabilities[liabilityId];
            (uint256 juniorFunded, uint256 seniorFunded) = _split(priorLiability.fundedNative);
            (uint256 juniorDelta, uint256 seniorDelta, uint256 juniorLotId, uint256 seniorLotId) = _fundingSplit(prior);
            preview.replay = true;
            preview.fundingId = priorId;
            preview.cumulativeFundedAfter = priorLiability.fundedNative;
            preview.juniorFundedAfter = juniorFunded;
            preview.seniorFundedAfter = seniorFunded;
            preview.juniorDelta = juniorDelta;
            preview.seniorDelta = seniorDelta;
            if (juniorLotId != NO_LOT) {
                preview.juniorShareSeconds = _lots[juniorLotId].totalShareSeconds;
            }
            if (seniorLotId != NO_LOT) {
                preview.seniorShareSeconds = _lots[seniorLotId].totalShareSeconds;
            }
            return preview;
        }

        CompactLiability storage facts = _liabilities[liabilityId];
        uint256 outstanding = facts.totalDue - facts.fundedNative;
        if (amountNative > outstanding) revert Overfunding(amountNative, outstanding);
        uint256 cumulative = facts.fundedNative + amountNative;
        (uint256 juniorTarget, uint256 seniorTarget) = _split(cumulative);
        (uint256 juniorBefore,) = _split(facts.fundedNative);

        preview.fundingId = fundingCount;
        preview.cumulativeFundedAfter = cumulative;
        preview.juniorFundedAfter = juniorTarget;
        preview.seniorFundedAfter = seniorTarget;
        preview.juniorDelta = juniorTarget - juniorBefore;
        preview.seniorDelta = amountNative - preview.juniorDelta;

        if (preview.juniorDelta != 0) {
            preview.juniorShareSeconds = SacrificeLedger(historySource)
                .totalShareSeconds(facts.trancheAsset, true, facts.earningFrom, facts.earningTo);
            if (preview.juniorShareSeconds == 0) {
                revert EmptyHistory(facts.trancheAsset, true, facts.earningFrom, facts.earningTo);
            }
        }
        if (preview.seniorDelta != 0) {
            preview.seniorShareSeconds = SacrificeLedger(historySource)
                .totalShareSeconds(facts.trancheAsset, false, facts.earningFrom, facts.earningTo);
            if (preview.seniorShareSeconds == 0) {
                revert EmptyHistory(facts.trancheAsset, false, facts.earningFrom, facts.earningTo);
            }
        }
    }

    function recordFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        override
        onlyVault
        returns (uint256 fundingId, bool applied)
    {
        FundingPreview memory preview = preflightFunding(liabilityId, settlementKey, consumptionId, amountNative);
        if (preview.replay) {
            emit FundingReplay(preview.fundingId, consumptionId);
            return (preview.fundingId, false);
        }

        fundingId = fundingCount++;
        CompactLiability storage facts = _liabilities[liabilityId];
        uint256 firstLotId = lotCount;
        if (preview.juniorDelta != 0) {
            _appendLot(fundingId, liabilityId, facts, true, preview.juniorDelta, preview.juniorShareSeconds);
        }
        if (preview.seniorDelta != 0) {
            _appendLot(fundingId, liabilityId, facts, false, preview.seniorDelta, preview.seniorShareSeconds);
        }

        facts.fundedNative = preview.cumulativeFundedAfter;
        totalFundedNative += amountNative;
        totalJuniorFunded += preview.juniorDelta;

        bytes32 factsHash = _fundingHash(liabilityId, settlementKey, amountNative);
        _fundingFacts[consumptionId] = factsHash;
        _fundingIds[consumptionId] = fundingId + 1;
        _fundingRecords[fundingId] = CompactFundingRecord({
            settlementKey: settlementKey,
            consumptionId: consumptionId,
            liabilityId: liabilityId,
            amountNative: amountNative,
            cumulativeFundedAfter: preview.cumulativeFundedAfter,
            firstLotId: firstLotId
        });
        applied = true;

        emit FundingRecorded(
            fundingId,
            liabilityId,
            consumptionId,
            vault,
            settlementKey,
            amountNative,
            preview.juniorDelta,
            preview.seniorDelta
        );
    }

    function materializeUser(address user, uint256 maxLots)
        external
        override
        onlyVault
        returns (uint256 newlyClaimableNative, uint256 nextCursor)
    {
        if (user == address(0)) revert ZeroAddress();
        _validatePage(maxLots);
        UserAccount storage account = _userAccounts[user];
        uint256 cursor = account.cursor;
        uint256 end = cursor + maxLots;
        if (end > lotCount) end = lotCount;
        uint256 start = cursor;

        while (cursor < end) {
            (uint256 whole, uint256 fraction) = _userLotEntitlement(user, _lots[cursor]);
            _addMaterialized(whole, fraction);
            uint256 combinedFraction = account.remainderScaled + fraction;
            if (combinedFraction >= ALLOCATION_SCALE) {
                combinedFraction -= ALLOCATION_SCALE;
                whole += 1;
            }
            account.claimableNative += whole;
            account.remainderScaled = combinedFraction;
            newlyClaimableNative += whole;
            unchecked {
                ++cursor;
            }
        }

        account.cursor = cursor;
        nextCursor = cursor;
        emit UserMaterialized(
            user, start, cursor, newlyClaimableNative, account.claimableNative, account.remainderScaled
        );
    }

    function previewUser(address user, uint256 maxLots)
        external
        view
        override
        returns (uint256 claimableNativeAfter, uint256 remainderScaledAfter, uint256 nextCursor)
    {
        if (user == address(0)) revert ZeroAddress();
        _validatePage(maxLots);
        UserAccount storage account = _userAccounts[user];
        uint256 cursor = account.cursor;
        uint256 end = cursor + maxLots;
        if (end > lotCount) end = lotCount;
        claimableNativeAfter = account.claimableNative;
        remainderScaledAfter = account.remainderScaled;

        while (cursor < end) {
            (uint256 whole, uint256 fraction) = _userLotEntitlement(user, _lots[cursor]);
            uint256 combinedFraction = remainderScaledAfter + fraction;
            if (combinedFraction >= ALLOCATION_SCALE) {
                combinedFraction -= ALLOCATION_SCALE;
                whole += 1;
            }
            claimableNativeAfter += whole;
            remainderScaledAfter = combinedFraction;
            unchecked {
                ++cursor;
            }
        }
        nextCursor = cursor;
    }

    function liability(uint256 liabilityId) external view override returns (Liability memory) {
        if (liabilityId >= liabilityCount) revert LiabilityNotFound(liabilityId);
        CompactLiability storage facts = _liabilities[liabilityId];
        (uint256 juniorDue, uint256 seniorDue) = _split(facts.totalDue);
        (uint256 juniorFunded, uint256 seniorFunded) = _split(facts.fundedNative);
        return Liability({
            liabilityKey: facts.liabilityKey,
            trancheAsset: facts.trancheAsset,
            earningFrom: facts.earningFrom,
            earningTo: facts.earningTo,
            totalDue: facts.totalDue,
            juniorDue: juniorDue,
            seniorDue: seniorDue,
            fundedNative: facts.fundedNative,
            juniorFunded: juniorFunded,
            seniorFunded: seniorFunded
        });
    }

    function fundingRecord(uint256 fundingId) external view override returns (FundingRecord memory) {
        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);
        CompactFundingRecord storage facts = _fundingRecords[fundingId];
        (uint256 juniorDelta, uint256 seniorDelta, uint256 juniorLotId, uint256 seniorLotId) = _fundingSplit(facts);
        return FundingRecord({
            originVault: vault,
            settlementKey: facts.settlementKey,
            consumptionId: facts.consumptionId,
            liabilityId: facts.liabilityId,
            amountNative: facts.amountNative,
            juniorDelta: juniorDelta,
            seniorDelta: seniorDelta,
            juniorLotId: juniorLotId,
            seniorLotId: seniorLotId
        });
    }

    function totalSeniorDue() external view override returns (uint256) {
        return totalLiabilityNative - totalJuniorDue;
    }

    function totalSeniorFunded() external view override returns (uint256) {
        return totalFundedNative - totalJuniorFunded;
    }

    function allocationLot(uint256 lotId) external view override returns (AllocationLot memory) {
        if (lotId >= lotCount) revert LotNotFound(lotId);
        CompactAllocationLot storage facts = _lots[lotId];
        (uint256 indexedNative, uint256 indexedFraction, uint256 unallocatedNative, uint256 unallocatedFraction) =
            _allocationResults(facts.amountNative, facts.totalShareSeconds, facts.indexFraction);
        return AllocationLot({
            liabilityId: facts.liabilityId,
            fundingId: facts.fundingId,
            trancheAsset: facts.trancheAsset,
            junior: facts.junior,
            earningFrom: facts.earningFrom,
            earningTo: facts.earningTo,
            amountNative: facts.amountNative,
            totalShareSeconds: facts.totalShareSeconds,
            indexWhole: facts.indexWhole,
            indexFraction: facts.indexFraction,
            indexedNative: indexedNative,
            indexedFraction: indexedFraction,
            unallocatedNative: unallocatedNative,
            unallocatedFraction: unallocatedFraction
        });
    }

    function userAccount(address user) external view override returns (UserAccount memory) {
        return _userAccounts[user];
    }

    function liabilityForKey(bytes32 liabilityKey) external view override returns (bool exists, uint256 liabilityId) {
        uint256 stored = _liabilityIds[liabilityKey];
        exists = stored != 0;
        if (exists) liabilityId = stored - 1;
    }

    function fundingForConsumption(bytes32 consumptionId)
        external
        view
        override
        returns (bool exists, uint256 fundingId, bytes32 factsHash)
    {
        uint256 stored = _fundingIds[consumptionId];
        exists = stored != 0;
        if (exists) fundingId = stored - 1;
        factsHash = _fundingFacts[consumptionId];
    }

    function liabilityConservation()
        external
        view
        override
        returns (
            uint256 dueNative,
            uint256 fundedNative,
            uint256 outstandingNative,
            uint256 juniorDue,
            uint256 juniorFunded,
            uint256 seniorDue,
            uint256 seniorFunded,
            bool conserved
        )
    {
        dueNative = totalLiabilityNative;
        fundedNative = totalFundedNative;
        outstandingNative = dueNative - fundedNative;
        juniorDue = totalJuniorDue;
        juniorFunded = totalJuniorFunded;
        seniorDue = dueNative - juniorDue;
        seniorFunded = fundedNative - juniorFunded;
        conserved = dueNative == juniorDue + seniorDue && fundedNative == juniorFunded + seniorFunded
            && dueNative == fundedNative + outstandingNative;
    }

    function distributionConservation()
        external
        view
        override
        returns (
            uint256 fundedNative,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            uint256 materializedNative,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        )
    {
        fundedNative = totalFundedNative;
        indexedNative = totalIndexedNative;
        indexedFraction = totalIndexedFraction;
        unallocatedNative = totalUnallocatedNative;
        unallocatedFraction = totalUnallocatedFraction;
        materializedNative = totalMaterializedNative;
        materializedFraction = totalMaterializedFraction;

        uint256 fractionSum = indexedFraction + unallocatedFraction;
        uint256 carry = fractionSum >= ALLOCATION_SCALE ? 1 : 0;
        if (carry != 0) fractionSum -= ALLOCATION_SCALE;
        conserved = indexedNative + unallocatedNative + carry == fundedNative && fractionSum == 0;
        materializedWithinIndexed = materializedNative < indexedNative
            || (materializedNative == indexedNative && materializedFraction <= indexedFraction);
    }

    function _appendLot(
        uint256 fundingId,
        uint256 liabilityId,
        CompactLiability storage liabilityFacts,
        bool junior,
        uint256 amountNative,
        uint256 totalSeconds
    ) private returns (uint256 lotId) {
        uint256 indexWhole = amountNative / totalSeconds;
        uint256 remainderNative = amountNative % totalSeconds;
        uint256 indexFraction = Math.mulDiv(remainderNative, ALLOCATION_SCALE, totalSeconds);
        uint256 indexedNative = amountNative - remainderNative;
        indexedNative += Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);
        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);
        uint256 unallocatedNative;
        uint256 unallocatedFraction;
        if (indexedFraction == 0) {
            unallocatedNative = amountNative - indexedNative;
        } else {
            unallocatedNative = amountNative - indexedNative - 1;
            unallocatedFraction = ALLOCATION_SCALE - indexedFraction;
        }

        lotId = lotCount++;
        _lots[lotId] = CompactAllocationLot({
            liabilityId: liabilityId,
            fundingId: fundingId,
            trancheAsset: liabilityFacts.trancheAsset,
            junior: junior,
            earningFrom: liabilityFacts.earningFrom,
            earningTo: liabilityFacts.earningTo,
            amountNative: amountNative,
            totalShareSeconds: totalSeconds,
            indexWhole: indexWhole,
            indexFraction: indexFraction
        });
        (totalIndexedNative, totalIndexedFraction) =
            _addSplit(totalIndexedNative, totalIndexedFraction, indexedNative, indexedFraction);
        (totalUnallocatedNative, totalUnallocatedFraction) =
            _addSplit(totalUnallocatedNative, totalUnallocatedFraction, unallocatedNative, unallocatedFraction);

        emit AllocationLotRecorded(
            lotId, liabilityId, fundingId, junior, amountNative, totalSeconds, unallocatedNative, unallocatedFraction
        );
    }

    function _userLotEntitlement(address user, CompactAllocationLot storage lotFacts)
        private
        view
        returns (uint256 whole, uint256 fraction)
    {
        uint256 userSeconds = SacrificeLedger(historySource)
            .userShareSeconds(user, lotFacts.trancheAsset, lotFacts.junior, lotFacts.earningFrom, lotFacts.earningTo);
        if (userSeconds > lotFacts.totalShareSeconds) {
            revert InvalidHistory(userSeconds, lotFacts.totalShareSeconds);
        }
        whole = Math.mulDiv(userSeconds, lotFacts.indexWhole, 1);
        whole += Math.mulDiv(userSeconds, lotFacts.indexFraction, ALLOCATION_SCALE);
        fraction = mulmod(userSeconds, lotFacts.indexFraction, ALLOCATION_SCALE);
    }

    function _allocationResults(uint256 amountNative, uint256 totalSeconds, uint256 indexFraction)
        private
        pure
        returns (uint256 indexedNative, uint256 indexedFraction, uint256 unallocatedNative, uint256 unallocatedFraction)
    {
        uint256 remainderNative = amountNative % totalSeconds;
        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);
        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);
        if (indexedFraction == 0) {
            unallocatedNative = amountNative - indexedNative;
        } else {
            unallocatedNative = amountNative - indexedNative - 1;
            unallocatedFraction = ALLOCATION_SCALE - indexedFraction;
        }
    }

    function _addMaterialized(uint256 whole, uint256 fraction) private {
        (totalMaterializedNative, totalMaterializedFraction) =
            _addSplit(totalMaterializedNative, totalMaterializedFraction, whole, fraction);
    }

    function _split(uint256 amount) private pure returns (uint256 junior, uint256 senior) {
        junior = Math.mulDiv(amount, 80, 100);
        senior = amount - junior;
    }

    function _fundingSplit(CompactFundingRecord storage facts)
        private
        view
        returns (uint256 juniorDelta, uint256 seniorDelta, uint256 juniorLotId, uint256 seniorLotId)
    {
        uint256 previous = facts.cumulativeFundedAfter - facts.amountNative;
        (uint256 juniorAfter,) = _split(facts.cumulativeFundedAfter);
        (uint256 juniorBefore,) = _split(previous);
        juniorDelta = juniorAfter - juniorBefore;
        seniorDelta = facts.amountNative - juniorDelta;
        juniorLotId = juniorDelta == 0 ? NO_LOT : facts.firstLotId;
        seniorLotId = seniorDelta == 0 ? NO_LOT : facts.firstLotId + (juniorDelta == 0 ? 0 : 1);
    }

    function _addSplit(uint256 aWhole, uint256 aFraction, uint256 bWhole, uint256 bFraction)
        private
        pure
        returns (uint256 whole, uint256 fraction)
    {
        whole = aWhole + bWhole;
        fraction = aFraction + bFraction;
        if (fraction >= ALLOCATION_SCALE) {
            fraction -= ALLOCATION_SCALE;
            whole += 1;
        }
    }

    function _fundingHash(uint256 liabilityId, bytes32 settlementKey, uint256 amountNative)
        private
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(vault, settlementKey, liabilityId, amountNative));
    }

    function _validatePage(uint256 maxLots) private pure {
        if (maxLots == 0 || maxLots > MAX_LOTS_PER_CALL) revert InvalidPageSize(maxLots);
    }
}
