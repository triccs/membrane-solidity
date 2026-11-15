// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";

/// @notice Derives a K2 source fact from an already committed positive Carry withdrawal observation.
/// @dev This is a view-only provenance check. It does not recognize a fee, fund a reserve, or move assets.
library KeeperCarrySourceReceipt {
    bytes32 internal constant LOT_DOMAIN = keccak256("membrane.k2.carry.source-lot.v1");
    bytes32 internal constant RECOGNITION_DOMAIN = keccak256("membrane.k2.carry.recognition.v1");

    struct SourceFact {
        bytes32 lotId;
        bytes32 recognitionId;
        address venue;
        /// @notice Carry `asset()` that denominates `grossYieldNative`.
        address asset;
        /// @notice Raw Carry-asset units, not paired-asset units or a fee allowance.
        uint256 grossYieldNative;
        uint64 observedAt;
    }

    error WrongCarryVault(address actual, address expected);
    error WrongCarryAddress(address actual, address expected);
    error InvalidRawObservationLot(address carry, uint256 lotIndex);

    /// @notice Verify an exact raw-lot index and complete receipt before deriving stable K2 identities.
    /// @dev The Carry ledger commits the full receipt hash and batch coordinates. The address is part of
    ///      both identities so identical receipts on distinct Carry ledgers cannot alias.
    function verify(
        ICuratorCarryLedger carry,
        address trustedCarry,
        address expectedVault,
        uint256 lotIndex,
        ICuratorCarryLedger.WithdrawalReceipt calldata receipt
    ) internal view returns (SourceFact memory fact) {
        // The caller must supply an independently pinned Carry address. A vault getter
        // on a caller-supplied lookalike does not establish factory provenance.
        if (address(carry) != trustedCarry || trustedCarry == address(0)) {
            revert WrongCarryAddress(address(carry), trustedCarry);
        }
        address actualVault = carry.vault();
        if (actualVault != expectedVault || expectedVault == address(0)) {
            revert WrongCarryVault(actualVault, expectedVault);
        }
        if (receipt.realizedYield == 0 || !carry.verifyRawObservationLot(lotIndex, receipt)) {
            revert InvalidRawObservationLot(address(carry), lotIndex);
        }

        ICuratorCarryLedger.RawObservationLot memory lot = carry.rawObservationLotAt(lotIndex);
        // Recheck the positive amount and full hash locally as a defensive boundary against
        // noncanonical implementations of the interface supplied as `carry`.
        if (
            lot.amountNative == 0 || lot.amountNative != receipt.realizedYield
                || lot.receiptHash != keccak256(abi.encode(receipt))
        ) {
            revert InvalidRawObservationLot(address(carry), lotIndex);
        }
        bytes32 coordinates =
            keccak256(abi.encode(address(carry), lot.withdrawalBatchId, lot.batchEntryIndex, lot.receiptHash));
        fact = SourceFact({
            lotId: keccak256(abi.encode(LOT_DOMAIN, coordinates)),
            recognitionId: keccak256(abi.encode(RECOGNITION_DOMAIN, coordinates)),
            venue: lot.venue,
            asset: carry.asset(),
            grossYieldNative: lot.amountNative,
            observedAt: lot.observationTo
        });
    }
}
