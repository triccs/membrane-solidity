// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAsyncExitLedger} from "../interfaces/IAsyncExitLedger.sol";

/// @notice Immutable, no-custody accounting satellite for asynchronous venue exits.
/// @dev The bound vault alone may mutate facts. This contract deliberately has
///      no token imports, arbitrary-call surface, owner, or upgrade mechanism.
contract AsyncExitLedger is IAsyncExitLedger {
    error NotVault(address caller);
    error ZeroAddress();
    error InvalidCapabilities(uint8 capabilities);
    error InvalidExternalKey();
    error ExternalKeyAlreadyUsed(address venue, bytes32 externalKey);
    error InvalidIntermediateAsset(address intermediateAsset);
    error BasisWithoutRetiredReceiptUnits(uint256 reservedPrincipalBasis);
    error InvalidStaleAt(uint64 currentTime, uint64 staleAt);
    error TicketNotFound(uint256 ticketId);
    error TerminalTicket(uint256 ticketId, State state);
    error ZeroReceipt();
    error IntermediateAssetNotConfigured(uint256 ticketId);
    error BridgeAssetNotConfigured(uint256 ticketId);
    error CapabilityNotEnabled(uint256 ticketId, Capability capability);
    error IntermediateConsumptionExceedsOutstanding(uint256 ticketId, uint256 requested, uint256 outstanding);
    error OutstandingIntermediate(uint256 ticketId, uint256 outstanding);
    error ReturnedReceiptUnitsExceedRetired(uint256 ticketId, uint256 returnedUnits, uint256 retiredUnits);
    error TicketNotStale(uint256 ticketId, uint64 staleAt, uint64 currentTime);
    error TimestampOverflow(uint256 timestamp);

    event TicketOpened(
        uint256 indexed ticketId,
        address indexed venue,
        bytes32 indexed externalKey,
        uint8 capabilities,
        address beneficiary,
        address terminalAsset,
        address intermediateAsset,
        address bridgeAsset,
        uint256 retiredReceiptUnits,
        uint256 reservedPrincipalBasis,
        uint256 immediateTerminalReceipt,
        uint256 bridgeAdvance,
        uint64 staleAt
    );
    event TerminalReceiptRecorded(uint256 indexed ticketId, uint256 amount, uint256 cumulativeTerminalReceipts);
    event IntermediateReceiptRecorded(
        uint256 indexed ticketId, address indexed intermediateAsset, uint256 amount, uint256 cumulativeReceipts
    );
    event IntermediateConversionRecorded(
        uint256 indexed ticketId,
        address indexed intermediateAsset,
        uint256 unitsConsumed,
        uint256 cumulativeUnitsConsumed,
        uint256 terminalAmount,
        uint256 cumulativeTerminalReceipts
    );
    event BridgeAdvanceRecorded(
        uint256 indexed ticketId, address indexed bridgeAsset, uint256 amount, uint256 cumulativeBridgeAdvance
    );
    event TicketRekicked(
        uint256 indexed ticketId,
        bytes32 indexed previousExternalKey,
        bytes32 indexed newExternalKey,
        uint256 attempts,
        uint64 nextStaleAt
    );
    event BeneficiaryChanged(
        uint256 indexed ticketId, address indexed previousBeneficiary, address indexed beneficiary
    );
    event TicketCancelled(
        uint256 indexed ticketId,
        uint256 returnedReceiptUnits,
        uint256 restoredPrincipalBasis,
        uint256 fulfilledBasis,
        uint256 realizedYield,
        uint256 realizedLoss
    );
    event TicketSettled(uint256 indexed ticketId, uint256 realizedYield, uint256 realizedLoss);

    address public immutable VAULT;
    uint256 public override ticketCount;

    uint8 private constant _CAP_REQUEST_CLAIM = 0x01;
    uint8 private constant _CAP_COOLDOWN = 0x02;
    uint8 private constant _CAP_CANCELLABLE = 0x04;
    uint8 private constant _CAP_AUCTION_REKICK = 0x08;
    uint8 private constant _CAP_PUSH = 0x10;
    uint8 private constant _VALID_CAPABILITIES =
        _CAP_REQUEST_CLAIM | _CAP_COOLDOWN | _CAP_CANCELLABLE | _CAP_AUCTION_REKICK | _CAP_PUSH;

    mapping(uint256 ticketId => Ticket facts) private _tickets;
    mapping(address venue => mapping(bytes32 externalKey => bool used)) private _usedExternalKeys;

    modifier onlyVault() {
        _checkVault();
        _;
    }

    constructor(address vault_) {
        if (vault_ == address(0)) revert ZeroAddress();
        VAULT = vault_;
    }

    function vault() external view override returns (address) {
        return VAULT;
    }

    function ticket(uint256 ticketId) external view override returns (Ticket memory) {
        return _ticket(ticketId);
    }

    function externalKeyUsed(address venue, bytes32 externalKey) external view override returns (bool) {
        return _usedExternalKeys[venue][externalKey];
    }

    function status(uint256 ticketId) public view override returns (Status) {
        Ticket storage facts = _tickets[ticketId];
        if (facts.state == State.NONE) return Status.NONE;
        if (facts.state == State.SETTLED) return Status.SETTLED;
        if (facts.state == State.CANCELLED) return Status.CANCELLED;
        if (facts.staleAt != 0 && block.timestamp >= facts.staleAt) {
            return _hasCapability(facts.capabilities, _CAP_AUCTION_REKICK) ? Status.REKICKABLE : Status.STALE;
        }
        if (facts.state == State.PARTIALLY_CLAIMED) return Status.PARTIALLY_CLAIMED;
        return Status.PENDING;
    }

    function conservation(uint256 ticketId) external view override returns (Conservation memory values) {
        Ticket storage facts = _ticketStorage(ticketId);
        uint256 basisForReceipts = facts.reservedPrincipalBasis;
        if (facts.state == State.CANCELLED) basisForReceipts -= facts.restoredPrincipalBasis;
        uint256 receiptPrincipal = _min(facts.cumulativeTerminalReceipts, basisForReceipts);

        values.state = facts.state;
        values.status = status(ticketId);
        values.reservedPrincipalBasis = facts.reservedPrincipalBasis;
        values.terminalReceipts = facts.cumulativeTerminalReceipts;
        values.receiptPrincipal = receiptPrincipal;
        values.realizedYield = facts.realizedYield;
        values.realizedLoss = facts.realizedLoss;

        if (facts.state == State.CANCELLED) {
            values.restoredBasis = facts.restoredPrincipalBasis;
            values.fulfilledBasis = basisForReceipts;
        } else if (facts.state == State.SETTLED) {
            values.fulfilledBasis = facts.reservedPrincipalBasis;
            // Exact final classification leaves no pending or unrecognized value.
        } else {
            values.pendingBasis = facts.reservedPrincipalBasis - receiptPrincipal;
            values.unrecognizedReceiptExcess = facts.cumulativeTerminalReceipts - receiptPrincipal;
        }
    }

    function open(OpenParams calldata params) external override onlyVault returns (uint256 ticketId) {
        if (params.capabilities == 0 || params.capabilities & ~_VALID_CAPABILITIES != 0) {
            revert InvalidCapabilities(params.capabilities);
        }
        if (params.venue == address(0) || params.terminalAsset == address(0) || params.beneficiary == address(0)) {
            revert ZeroAddress();
        }
        if (params.externalKey == bytes32(0)) revert InvalidExternalKey();
        if (params.intermediateAsset == params.terminalAsset) {
            revert InvalidIntermediateAsset(params.intermediateAsset);
        }
        if (params.retiredReceiptUnits == 0 && params.reservedPrincipalBasis != 0) {
            revert BasisWithoutRetiredReceiptUnits(params.reservedPrincipalBasis);
        }
        if (params.bridgeAdvance != 0 && params.bridgeAsset == address(0)) revert ZeroAddress();

        uint64 now_ = _now64();
        _validateFutureOrNoDeadline(now_, params.staleAt);
        _consumeExternalKey(params.venue, params.externalKey);

        ticketId = ++ticketCount;
        Ticket storage facts = _tickets[ticketId];
        facts.capabilities = params.capabilities;
        facts.state = params.immediateTerminalReceipt == 0 ? State.PENDING : State.PARTIALLY_CLAIMED;
        facts.venue = params.venue;
        facts.terminalAsset = params.terminalAsset;
        facts.intermediateAsset = params.intermediateAsset;
        facts.bridgeAsset = params.bridgeAsset;
        facts.beneficiary = params.beneficiary;
        facts.externalKey = params.externalKey;
        facts.retiredReceiptUnits = params.retiredReceiptUnits;
        facts.reservedPrincipalBasis = params.reservedPrincipalBasis;
        facts.immediateTerminalReceipt = params.immediateTerminalReceipt;
        facts.cumulativeTerminalReceipts = params.immediateTerminalReceipt;
        facts.bridgeAdvance = params.bridgeAdvance;
        facts.openedAt = now_;
        facts.lastProgressAt = now_;
        facts.staleAt = params.staleAt;
        facts.attempts = 1;

        emit TicketOpened(
            ticketId,
            params.venue,
            params.externalKey,
            params.capabilities,
            params.beneficiary,
            params.terminalAsset,
            params.intermediateAsset,
            params.bridgeAsset,
            params.retiredReceiptUnits,
            params.reservedPrincipalBasis,
            params.immediateTerminalReceipt,
            params.bridgeAdvance,
            params.staleAt
        );
    }

    function recordTerminalReceipt(uint256 ticketId, uint256 amount) external override onlyVault {
        if (amount == 0) revert ZeroReceipt();
        Ticket storage facts = _activeTicket(ticketId);
        facts.cumulativeTerminalReceipts += amount;
        facts.state = State.PARTIALLY_CLAIMED;
        facts.lastProgressAt = _now64();
        emit TerminalReceiptRecorded(ticketId, amount, facts.cumulativeTerminalReceipts);
    }

    function recordIntermediateReceipt(uint256 ticketId, uint256 amount) external override onlyVault {
        if (amount == 0) revert ZeroReceipt();
        Ticket storage facts = _activeTicket(ticketId);
        if (facts.intermediateAsset == address(0)) revert IntermediateAssetNotConfigured(ticketId);
        facts.cumulativeIntermediateReceipts += amount;
        facts.lastProgressAt = _now64();
        emit IntermediateReceiptRecorded(
            ticketId, facts.intermediateAsset, amount, facts.cumulativeIntermediateReceipts
        );
    }

    /// @notice Records a trusted-vault-attested conversion; this contract performs no swap or token movement.
    function recordIntermediateConversion(uint256 ticketId, uint256 unitsConsumed, uint256 terminalAmount)
        external
        override
        onlyVault
    {
        if (unitsConsumed == 0) revert ZeroReceipt();
        Ticket storage facts = _activeTicket(ticketId);
        if (facts.intermediateAsset == address(0)) revert IntermediateAssetNotConfigured(ticketId);
        uint256 outstanding = facts.cumulativeIntermediateReceipts - facts.cumulativeIntermediateConsumed;
        if (unitsConsumed > outstanding) {
            revert IntermediateConsumptionExceedsOutstanding(ticketId, unitsConsumed, outstanding);
        }
        facts.cumulativeIntermediateConsumed += unitsConsumed;
        facts.cumulativeTerminalReceipts += terminalAmount;
        if (terminalAmount != 0) facts.state = State.PARTIALLY_CLAIMED;
        facts.lastProgressAt = _now64();
        emit IntermediateConversionRecorded(
            ticketId,
            facts.intermediateAsset,
            unitsConsumed,
            facts.cumulativeIntermediateConsumed,
            terminalAmount,
            facts.cumulativeTerminalReceipts
        );
    }

    /// @notice Adds a raw bridge advance attested by the bound vault; no assets move here.
    function recordBridgeAdvance(uint256 ticketId, uint256 amount) external override onlyVault {
        if (amount == 0) revert ZeroReceipt();
        Ticket storage facts = _activeTicket(ticketId);
        if (facts.bridgeAsset == address(0)) revert BridgeAssetNotConfigured(ticketId);
        facts.bridgeAdvance += amount;
        emit BridgeAdvanceRecorded(ticketId, facts.bridgeAsset, amount, facts.bridgeAdvance);
    }

    function rekick(uint256 ticketId, bytes32 newExternalKey, uint64 nextStaleAt) external override onlyVault {
        Ticket storage facts = _activeTicket(ticketId);
        if (!_hasCapability(facts.capabilities, _CAP_AUCTION_REKICK)) {
            revert CapabilityNotEnabled(ticketId, Capability.AUCTION_REKICK);
        }
        uint64 now_ = _now64();
        if (facts.staleAt == 0 || now_ < facts.staleAt) {
            revert TicketNotStale(ticketId, facts.staleAt, now_);
        }
        if (newExternalKey == bytes32(0)) revert InvalidExternalKey();
        _validateFutureOrNoDeadline(now_, nextStaleAt);
        _consumeExternalKey(facts.venue, newExternalKey);

        bytes32 previousExternalKey = facts.externalKey;
        facts.externalKey = newExternalKey;
        facts.staleAt = nextStaleAt;
        facts.lastProgressAt = now_;
        facts.attempts += 1;

        emit TicketRekicked(ticketId, previousExternalKey, newExternalKey, facts.attempts, nextStaleAt);
    }

    function changeBeneficiary(uint256 ticketId, address nextBeneficiary) external override onlyVault {
        if (nextBeneficiary == address(0)) revert ZeroAddress();
        Ticket storage facts = _activeTicket(ticketId);
        address previousBeneficiary = facts.beneficiary;
        facts.beneficiary = nextBeneficiary;
        emit BeneficiaryChanged(ticketId, previousBeneficiary, nextBeneficiary);
    }

    function cancel(uint256 ticketId, uint256 returnedReceiptUnits)
        external
        override
        onlyVault
        returns (uint256 restoredPrincipalBasis, uint256 realizedYield, uint256 realizedLoss)
    {
        Ticket storage facts = _activeTicket(ticketId);
        if (!_hasCapability(facts.capabilities, _CAP_CANCELLABLE)) {
            revert CapabilityNotEnabled(ticketId, Capability.CANCELLABLE);
        }
        _requireNoOutstandingIntermediate(ticketId, facts);
        if (returnedReceiptUnits > facts.retiredReceiptUnits) {
            revert ReturnedReceiptUnitsExceedRetired(ticketId, returnedReceiptUnits, facts.retiredReceiptUnits);
        }

        if (returnedReceiptUnits == facts.retiredReceiptUnits) {
            restoredPrincipalBasis = facts.reservedPrincipalBasis;
        } else if (returnedReceiptUnits != 0) {
            restoredPrincipalBasis =
                Math.mulDiv(facts.reservedPrincipalBasis, returnedReceiptUnits, facts.retiredReceiptUnits);
        }
        uint256 fulfilledBasis = facts.reservedPrincipalBasis - restoredPrincipalBasis;
        uint256 receipts = facts.cumulativeTerminalReceipts;
        if (receipts >= fulfilledBasis) {
            realizedYield = receipts - fulfilledBasis;
        } else {
            realizedLoss = fulfilledBasis - receipts;
        }
        facts.returnedReceiptUnits = returnedReceiptUnits;
        facts.restoredPrincipalBasis = restoredPrincipalBasis;
        facts.realizedYield = realizedYield;
        facts.realizedLoss = realizedLoss;
        facts.state = State.CANCELLED;
        facts.lastProgressAt = _now64();
        emit TicketCancelled(
            ticketId, returnedReceiptUnits, restoredPrincipalBasis, fulfilledBasis, realizedYield, realizedLoss
        );
    }

    function settle(uint256 ticketId)
        external
        override
        onlyVault
        returns (uint256 realizedYield, uint256 realizedLoss)
    {
        Ticket storage facts = _activeTicket(ticketId);
        _requireNoOutstandingIntermediate(ticketId, facts);
        uint256 receipts = facts.cumulativeTerminalReceipts;
        uint256 basis = facts.reservedPrincipalBasis;
        if (receipts >= basis) {
            realizedYield = receipts - basis;
        } else {
            realizedLoss = basis - receipts;
        }

        facts.realizedYield = realizedYield;
        facts.realizedLoss = realizedLoss;
        facts.state = State.SETTLED;
        facts.lastProgressAt = _now64();
        emit TicketSettled(ticketId, realizedYield, realizedLoss);
    }

    function _ticket(uint256 ticketId) internal view returns (Ticket memory) {
        return _ticketStorage(ticketId);
    }

    function _ticketStorage(uint256 ticketId) internal view returns (Ticket storage facts) {
        facts = _tickets[ticketId];
        if (facts.state == State.NONE) revert TicketNotFound(ticketId);
    }

    function _activeTicket(uint256 ticketId) internal view returns (Ticket storage facts) {
        facts = _ticketStorage(ticketId);
        if (facts.state == State.SETTLED || facts.state == State.CANCELLED) {
            revert TerminalTicket(ticketId, facts.state);
        }
    }

    function _consumeExternalKey(address venue, bytes32 externalKey) internal {
        if (_usedExternalKeys[venue][externalKey]) revert ExternalKeyAlreadyUsed(venue, externalKey);
        _usedExternalKeys[venue][externalKey] = true;
    }

    function _checkVault() internal view {
        if (msg.sender != VAULT) revert NotVault(msg.sender);
    }

    function _requireNoOutstandingIntermediate(uint256 ticketId, Ticket storage facts) internal view {
        uint256 outstanding = facts.cumulativeIntermediateReceipts - facts.cumulativeIntermediateConsumed;
        if (outstanding != 0) revert OutstandingIntermediate(ticketId, outstanding);
    }

    function _hasCapability(uint8 capabilities, uint8 capability) internal pure returns (bool) {
        return capabilities & capability != 0;
    }

    function _validateFutureOrNoDeadline(uint64 now_, uint64 staleAt) internal pure {
        if (staleAt != 0 && staleAt <= now_) revert InvalidStaleAt(now_, staleAt);
    }

    function _now64() internal view returns (uint64 now_) {
        if (block.timestamp > type(uint64).max) revert TimestampOverflow(block.timestamp);
        now_ = uint64(block.timestamp);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
