// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICuratorYieldLiabilityLedger} from "../interfaces/ICuratorYieldLiabilityLedger.sol";

interface IYieldLiabilityLedgerFactoryIdentity {
    function yieldLiabilityLedgerImplementation() external view returns (address);
}

interface IYieldLiabilitySourceIdentity {
    function vault() external view returns (address);
    function factory() external view returns (address);
    function asset() external view returns (address);
}

/// @title CuratorYieldLiabilityLedger
/// @notice Immutable-clone satellite that journals one CuratorVault's exact
///         native-asset lender-yield obligation without custody.
/// @dev The authorized coordinator supplies amounts already recognized by the
///      production gain-cap and APR-allowance path. This contract never derives
///      debt from APR, exposure, intervals, decimals, or curator tenure. It has
///      no production caller in the dormant Stage-5 state; cutover remains unwired.
contract CuratorYieldLiabilityLedger is ICuratorYieldLiabilityLedger {
    uint256 public constant MAX_LOTS_PER_CALL = 32;

    address public immutable override implementationSelf = address(this);
    address public override vault;
    address public override factory;
    address public override carryLedger;
    address public override authorized;
    address public override liabilityAsset;
    bool public initialized;

    uint256 public override liabilityCount;
    uint256 public override fundingCount;
    uint256 public override cancellationCount;
    uint256 public override lenderYieldDue;

    mapping(uint256 liabilityId => Liability facts) private _liabilities;
    mapping(uint256 fundingId => FundingRecord facts) private _fundingRecords;
    mapping(uint256 cancellationId => CancellationRecord facts) private _cancellationRecords;
    mapping(bytes32 sourceKey => bool used) private _recognitionSourceUsed;
    mapping(bytes32 sourceKey => bool used) private _fundingSourceUsed;
    mapping(bytes32 sourceKey => bool used) private _cancellationSourceUsed;

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error NotAuthorized(address caller);
    error ZeroAddress();
    error NotContract(address account);
    error InvalidCarryLedgerFactory(address expected, address actual);
    error InvalidCarryLedgerVault(address expected, address actual);
    error InvalidCarryLedgerAsset(address expected, address actual);
    error InvalidMaxLots(uint256 maxLots);
    error InvalidLotCount(uint256 count, uint256 maxLots);
    error InvalidLiabilityCursor(uint256 expected, uint256 actual);
    error InvalidFundingCursor(uint256 expected, uint256 actual);
    error InvalidCancellationCursor(uint256 expected, uint256 actual);
    error LiabilityNotFound(uint256 liabilityId);
    error ZeroRecognition();
    error ZeroFunding();
    error ZeroCancellation();
    error InvalidSource();
    error RecognitionSourceAlreadyUsed(bytes32 sourceKey);
    error FundingSourceAlreadyUsed(bytes32 sourceKey);
    error CancellationSourceAlreadyUsed(bytes32 sourceKey);
    error FundingExceedsLenderYieldDue(uint256 requested, uint256 outstanding);
    error CancellationExceedsLenderYieldDue(uint256 requested, uint256 outstanding);

    event Initialized(
        address indexed factory,
        address indexed vault,
        address indexed authorized,
        address carryLedger,
        address liabilityAsset
    );
    event LiabilityRecognized(uint256 indexed liabilityId, bytes32 indexed sourceKey, uint256 recognizedNative);
    event LiabilityFunded(uint256 indexed fundingId, bytes32 indexed sourceKey, uint256 actualDebitNative);
    event LiabilityCancelled(uint256 indexed cancellationId, bytes32 indexed sourceKey, uint256 cancelledNative);

    modifier onlyAuthorized() {
        if (msg.sender != authorized) revert NotAuthorized(msg.sender);
        _;
    }

    function initialize(address vault_, address carryLedger_, address authorized_, address liabilityAsset_)
        external
        override
    {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (
            vault_ == address(0) || carryLedger_ == address(0) || authorized_ == address(0)
                || liabilityAsset_ == address(0)
        ) revert ZeroAddress();
        if (carryLedger_.code.length == 0) revert NotContract(carryLedger_);
        if (authorized_.code.length == 0) revert NotContract(authorized_);
        if (liabilityAsset_.code.length == 0) revert NotContract(liabilityAsset_);

        (bool ok, bytes memory ret) = msg.sender
            .staticcall(abi.encodeCall(IYieldLiabilityLedgerFactoryIdentity.yieldLiabilityLedgerImplementation, ()));
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }

        IYieldLiabilitySourceIdentity source = IYieldLiabilitySourceIdentity(carryLedger_);
        address boundFactory = source.factory();
        if (boundFactory != msg.sender) revert InvalidCarryLedgerFactory(msg.sender, boundFactory);
        address boundVault = source.vault();
        if (boundVault != vault_) revert InvalidCarryLedgerVault(vault_, boundVault);
        address boundAsset = source.asset();
        if (boundAsset != liabilityAsset_) revert InvalidCarryLedgerAsset(liabilityAsset_, boundAsset);

        initialized = true;
        factory = msg.sender;
        vault = vault_;
        carryLedger = carryLedger_;
        authorized = authorized_;
        liabilityAsset = liabilityAsset_;

        emit Initialized(msg.sender, vault_, authorized_, carryLedger_, liabilityAsset_);
    }

    function liability(uint256 liabilityId) external view override returns (Liability memory) {
        if (liabilityId == 0 || liabilityId > liabilityCount) revert LiabilityNotFound(liabilityId);
        return _liabilities[liabilityId];
    }

    function fundingRecord(uint256 fundingId) external view override returns (FundingRecord memory) {
        if (fundingId == 0 || fundingId > fundingCount) revert InvalidFundingCursor(fundingCount, fundingId);
        return _fundingRecords[fundingId];
    }

    function cancellationRecord(uint256 cancellationId) external view override returns (CancellationRecord memory) {
        if (cancellationId == 0 || cancellationId > cancellationCount) {
            revert InvalidCancellationCursor(cancellationCount, cancellationId);
        }
        return _cancellationRecords[cancellationId];
    }

    function recognitionSourceUsed(bytes32 sourceKey) external view override returns (bool) {
        return _recognitionSourceUsed[sourceKey];
    }

    function fundingSourceUsed(bytes32 sourceKey) external view override returns (bool) {
        return _fundingSourceUsed[sourceKey];
    }

    function cancellationSourceUsed(bytes32 sourceKey) external view override returns (bool) {
        return _cancellationSourceUsed[sourceKey];
    }

    function recordRecognitions(uint256 expectedNextLiabilityId, RecognitionInput[] calldata inputs, uint256 maxLots)
        external
        override
        onlyAuthorized
        returns (uint256 firstLiabilityId, uint256 processed, uint256 recognizedAdded)
    {
        _validatePage(inputs.length, maxLots);
        uint256 nextId = liabilityCount + 1;
        if (expectedNextLiabilityId != nextId) {
            revert InvalidLiabilityCursor(nextId, expectedNextLiabilityId);
        }
        firstLiabilityId = nextId;

        for (uint256 i; i < inputs.length; ++i) {
            RecognitionInput calldata input = inputs[i];
            if (input.recognizedNative == 0) revert ZeroRecognition();
            _consumeRecognitionSource(input.sourceKey);
            _liabilities[nextId] = Liability({sourceKey: input.sourceKey, recognizedNative: input.recognizedNative});
            emit LiabilityRecognized(nextId, input.sourceKey, input.recognizedNative);
            recognizedAdded += input.recognizedNative;
            ++nextId;
        }

        processed = inputs.length;
        liabilityCount = nextId - 1;
        lenderYieldDue += recognizedAdded;
    }

    function recordFunding(uint256 expectedNextFundingId, FundingInput[] calldata inputs, uint256 maxLots)
        external
        override
        onlyAuthorized
        returns (uint256 firstFundingId, uint256 processed, uint256 fundedAdded)
    {
        _validatePage(inputs.length, maxLots);
        uint256 nextId = fundingCount + 1;
        if (expectedNextFundingId != nextId) revert InvalidFundingCursor(nextId, expectedNextFundingId);
        firstFundingId = nextId;

        for (uint256 i; i < inputs.length; ++i) {
            FundingInput calldata input = inputs[i];
            if (input.actualDebitNative == 0) revert ZeroFunding();
            _consumeFundingSource(input.sourceKey);
            uint256 outstanding = lenderYieldDue;
            if (input.actualDebitNative > outstanding) {
                revert FundingExceedsLenderYieldDue(input.actualDebitNative, outstanding);
            }
            lenderYieldDue = outstanding - input.actualDebitNative;
            _fundingRecords[nextId] = FundingRecord(input.sourceKey, input.actualDebitNative);
            emit LiabilityFunded(nextId, input.sourceKey, input.actualDebitNative);
            fundedAdded += input.actualDebitNative;
            ++nextId;
        }

        processed = inputs.length;
        fundingCount = nextId - 1;
    }

    function recordCancellations(
        uint256 expectedNextCancellationId,
        CancellationInput[] calldata inputs,
        uint256 maxLots
    )
        external
        override
        onlyAuthorized
        returns (uint256 firstCancellationId, uint256 processed, uint256 cancelledAdded)
    {
        _validatePage(inputs.length, maxLots);
        uint256 nextId = cancellationCount + 1;
        if (expectedNextCancellationId != nextId) {
            revert InvalidCancellationCursor(nextId, expectedNextCancellationId);
        }
        firstCancellationId = nextId;

        for (uint256 i; i < inputs.length; ++i) {
            CancellationInput calldata input = inputs[i];
            if (input.cancelledNative == 0) revert ZeroCancellation();
            _consumeCancellationSource(input.sourceKey);
            uint256 outstanding = lenderYieldDue;
            if (input.cancelledNative > outstanding) {
                revert CancellationExceedsLenderYieldDue(input.cancelledNative, outstanding);
            }
            lenderYieldDue = outstanding - input.cancelledNative;
            _cancellationRecords[nextId] = CancellationRecord(input.sourceKey, input.cancelledNative);
            emit LiabilityCancelled(nextId, input.sourceKey, input.cancelledNative);
            cancelledAdded += input.cancelledNative;
            ++nextId;
        }

        processed = inputs.length;
        cancellationCount = nextId - 1;
    }

    function _consumeRecognitionSource(bytes32 sourceKey) private {
        if (sourceKey == bytes32(0)) revert InvalidSource();
        if (_recognitionSourceUsed[sourceKey]) revert RecognitionSourceAlreadyUsed(sourceKey);
        _recognitionSourceUsed[sourceKey] = true;
    }

    function _consumeFundingSource(bytes32 sourceKey) private {
        if (sourceKey == bytes32(0)) revert InvalidSource();
        if (_fundingSourceUsed[sourceKey]) revert FundingSourceAlreadyUsed(sourceKey);
        _fundingSourceUsed[sourceKey] = true;
    }

    function _consumeCancellationSource(bytes32 sourceKey) private {
        if (sourceKey == bytes32(0)) revert InvalidSource();
        if (_cancellationSourceUsed[sourceKey]) revert CancellationSourceAlreadyUsed(sourceKey);
        _cancellationSourceUsed[sourceKey] = true;
    }

    function _validatePage(uint256 count, uint256 maxLots) private pure {
        if (maxLots == 0 || maxLots > MAX_LOTS_PER_CALL) revert InvalidMaxLots(maxLots);
        if (count == 0 || count > maxLots) revert InvalidLotCount(count, maxLots);
    }
}
