// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Policy-neutral accounting for one vault's asynchronous venue exits.
/// @dev Amounts remain in each venue asset's native units. The ledger never
///      custodies tokens or calls a venue; the bound vault attests every fact.
interface IAsyncExitLedger {
    /// @dev `capabilities` is a bitset: `1 << uint8(Capability.X)`.
    enum Capability {
        REQUEST_CLAIM,
        COOLDOWN,
        CANCELLABLE,
        AUCTION_REKICK,
        PUSH
    }

    enum State {
        NONE,
        PENDING,
        PARTIALLY_CLAIMED,
        SETTLED,
        CANCELLED
    }

    /// @notice Time-aware status. STALE is soft: value facts and claim rights remain intact.
    enum Status {
        NONE,
        PENDING,
        PARTIALLY_CLAIMED,
        STALE,
        REKICKABLE,
        SETTLED,
        CANCELLED
    }

    struct OpenParams {
        uint8 capabilities;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        address beneficiary;
        bytes32 externalKey;
        uint256 retiredReceiptUnits;
        uint256 reservedPrincipalBasis;
        uint256 immediateTerminalReceipt;
        uint256 bridgeAdvance;
        uint64 staleAt;
    }

    struct Ticket {
        uint8 capabilities;
        State state;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        address beneficiary;
        bytes32 externalKey;
        uint256 retiredReceiptUnits;
        uint256 reservedPrincipalBasis;
        uint256 immediateTerminalReceipt;
        uint256 cumulativeTerminalReceipts;
        uint256 cumulativeIntermediateReceipts;
        uint256 cumulativeIntermediateConsumed;
        uint256 bridgeAdvance;
        uint256 returnedReceiptUnits;
        uint256 restoredPrincipalBasis;
        uint256 realizedYield;
        uint256 realizedLoss;
        uint64 openedAt;
        uint64 lastProgressAt;
        uint64 staleAt;
        uint256 attempts;
    }

    /// @notice Exact per-ticket value partition for every live and terminal state.
    /// @dev Active: basis = receiptPrincipal + pendingBasis.
    ///      Cancelled: basis = fulfilledBasis + restoredBasis, and
    ///      fulfilledBasis + yield = terminalReceipts + loss.
    ///      Settled: basis + yield = terminalReceipts + loss.
    struct Conservation {
        State state;
        Status status;
        uint256 reservedPrincipalBasis;
        uint256 terminalReceipts;
        uint256 receiptPrincipal;
        uint256 pendingBasis;
        uint256 fulfilledBasis;
        uint256 restoredBasis;
        uint256 unrecognizedReceiptExcess;
        uint256 realizedYield;
        uint256 realizedLoss;
    }

    function vault() external view returns (address);
    function ticketCount() external view returns (uint256);
    function ticket(uint256 ticketId) external view returns (Ticket memory);
    function status(uint256 ticketId) external view returns (Status);
    function conservation(uint256 ticketId) external view returns (Conservation memory);
    function externalKeyUsed(address venue, bytes32 externalKey) external view returns (bool);

    function open(OpenParams calldata params) external returns (uint256 ticketId);
    function recordTerminalReceipt(uint256 ticketId, uint256 amount) external;
    function recordIntermediateReceipt(uint256 ticketId, uint256 amount) external;
    /// @notice Records measured conversion output after consuming intermediate units.
    /// @dev This is a trusted-vault fact; the ledger makes no conversion call.
    function recordIntermediateConversion(uint256 ticketId, uint256 unitsConsumed, uint256 terminalAmount) external;
    function recordBridgeAdvance(uint256 ticketId, uint256 amount) external;
    function rekick(uint256 ticketId, bytes32 newExternalKey, uint64 nextStaleAt) external;
    function changeBeneficiary(uint256 ticketId, address nextBeneficiary) external;
    /// @notice Final trusted-vault cancellation attestation. Outstanding intermediate units forbid completion.
    function cancel(uint256 ticketId, uint256 returnedReceiptUnits)
        external
        returns (uint256 restoredPrincipalBasis, uint256 realizedYield, uint256 realizedLoss);
    /// @notice Final trusted-vault settlement attestation. Outstanding intermediate units forbid completion.
    function settle(uint256 ticketId) external returns (uint256 realizedYield, uint256 realizedLoss);
}
