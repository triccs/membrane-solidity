// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPairedRevenueCreditLedger} from "../interfaces/IPairedRevenueCreditLedger.sol";

interface IPairedRevenueCreditLedgerFactoryIdentity {
    function pairedRevenueCreditLedgerImplementation() external view returns (address);
}

/// @title PairedRevenueCreditLedger
/// @notice Dormant, no-custody accounting substrate that keeps paired-asset
///         revenue isolated by its exact origin-vault and settlement key.
/// @dev This ledger deliberately has no token transfer, tranche dispatch,
///      payout, or economic allocation behavior. Its authority must authenticate
///      the external settlement facts before recording them here. Consumption
///      can only reduce the exact source key that was credited.
///      Before activation, the production consumer must pin both this deployed
///      ledger address and its factory as canonical provenance. The initializer's
///      factory implementation self-report authenticates clone consistency but
///      cannot by itself prove that an independently deployed factory is canonical.
///      Lifetime cumulative credit is bounded by uint256 even after prior credit
///      has been consumed; consumption restores outstanding capacity, not the
///      monotone cumulative-credit counter.
contract PairedRevenueCreditLedger is IPairedRevenueCreditLedger {
    address public immutable override implementationSelf = address(this);
    address public override factory;
    address public override authority;
    bool public override initialized;

    uint256 public override totalCreditedNative;
    uint256 public override totalConsumedNative;
    uint256 public override totalOutstandingNative;

    mapping(address originVault => uint256 amountNative) public override outstandingByOrigin;
    mapping(bytes32 sourceKey => Credit credit) private _credits;
    mapping(bytes32 consumptionId => bytes32 factsHash) private _consumptionFacts;

    event Initialized(address indexed factory, address indexed authority);
    event CreditRecorded(
        address indexed originVault, bytes32 indexed settlementKey, uint256 amountNative
    );
    event CreditConsumed(
        address indexed originVault,
        bytes32 indexed settlementKey,
        bytes32 indexed consumptionId,
        uint256 amountNative,
        uint256 remainingNative
    );

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error ZeroAddress();
    error NotAuthority(address caller);
    error InvalidIdentity();
    error InvalidAmount();
    error CreditConflict(address originVault, bytes32 settlementKey);
    error ConsumptionConflict(bytes32 consumptionId);
    error UnknownCredit(address originVault, bytes32 settlementKey);
    error InsufficientCredit(uint256 requestedNative, uint256 outstandingNative);

    modifier onlyAuthority() {
        if (msg.sender != authority) revert NotAuthority(msg.sender);
        _;
    }

    /// @notice One-shot clone initialization by the factory advertising this
    ///         exact implementation. The bound authority is the sole mutator.
    function initialize(address authority_) external override {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (authority_ == address(0) || authority_.code.length == 0) revert ZeroAddress();
        (bool ok, bytes memory ret) = msg.sender.staticcall(
            abi.encodeCall(IPairedRevenueCreditLedgerFactoryIdentity.pairedRevenueCreditLedgerImplementation, ())
        );
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }

        initialized = true;
        factory = msg.sender;
        authority = authority_;
        emit Initialized(msg.sender, authority_);
    }

    /// @notice Records one authenticated source settlement exactly once.
    /// @dev Replaying identical facts is idempotent; changing the amount under
    ///      the same origin/settlement tuple is rejected.
    function recordCredit(address originVault, bytes32 settlementKey, uint256 amountNative)
        external
        override
        onlyAuthority
        returns (bool applied)
    {
        if (originVault == address(0) || settlementKey == bytes32(0)) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        bytes32 key = _sourceKey(originVault, settlementKey);
        Credit storage credit = _credits[key];
        if (credit.creditedNative != 0) {
            if (credit.creditedNative != amountNative) revert CreditConflict(originVault, settlementKey);
            return false;
        }

        credit.creditedNative = amountNative;
        totalCreditedNative += amountNative;
        totalOutstandingNative += amountNative;
        outstandingByOrigin[originVault] += amountNative;
        emit CreditRecorded(originVault, settlementKey, amountNative);
        return true;
    }

    /// @notice Consumes native units only from the named source credit.
    /// @dev A consumption identity cannot be reused for different facts. An
    ///      identical retry is idempotent and cannot double-decrement.
    function consumeCredit(
        address originVault,
        bytes32 settlementKey,
        bytes32 consumptionId,
        uint256 amountNative
    ) external override onlyAuthority returns (bool applied) {
        if (
            originVault == address(0) || settlementKey == bytes32(0) || consumptionId == bytes32(0)
        ) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        bytes32 factsHash = keccak256(abi.encode(originVault, settlementKey, amountNative));
        bytes32 prior = _consumptionFacts[consumptionId];
        if (prior != bytes32(0)) {
            if (prior != factsHash) revert ConsumptionConflict(consumptionId);
            return false;
        }

        bytes32 key = _sourceKey(originVault, settlementKey);
        Credit storage credit = _credits[key];
        uint256 credited = credit.creditedNative;
        if (credited == 0) revert UnknownCredit(originVault, settlementKey);
        uint256 outstanding = credited - credit.consumedNative;
        if (amountNative > outstanding) revert InsufficientCredit(amountNative, outstanding);

        _consumptionFacts[consumptionId] = factsHash;
        credit.consumedNative += amountNative;
        totalConsumedNative += amountNative;
        totalOutstandingNative -= amountNative;
        outstandingByOrigin[originVault] -= amountNative;
        emit CreditConsumed(
            originVault, settlementKey, consumptionId, amountNative, outstanding - amountNative
        );
        return true;
    }

    function creditOf(address originVault, bytes32 settlementKey)
        external
        view
        override
        returns (Credit memory credit, uint256 outstandingNative)
    {
        credit = _credits[_sourceKey(originVault, settlementKey)];
        outstandingNative = credit.creditedNative - credit.consumedNative;
    }

    function consumptionFacts(bytes32 consumptionId) external view override returns (bytes32) {
        return _consumptionFacts[consumptionId];
    }

    function conservation()
        external
        view
        override
        returns (
            uint256 creditedNative,
            uint256 consumedNative,
            uint256 outstandingNative,
            bool conserved
        )
    {
        creditedNative = totalCreditedNative;
        consumedNative = totalConsumedNative;
        outstandingNative = totalOutstandingNative;
        conserved = creditedNative == consumedNative + outstandingNative;
    }

    function _sourceKey(address originVault, bytes32 settlementKey) private pure returns (bytes32) {
        return keccak256(abi.encode(originVault, settlementKey));
    }
}
