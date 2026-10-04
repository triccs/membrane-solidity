// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IMorphoVaultV2Marker} from "../interfaces/IMorphoVaultV2Marker.sol";

/// @title  VenueAdmission
/// @notice Admission-time checks for an external ERC-4626 yield venue.
/// @dev    B2: the recall/exit probes read the venue's `maxWithdraw`. A venue
///         that hard-codes it to 0 (Morpho Vault V2) reads as permanently
///         illiquid: a DeploymentVault over it never recalls, and a
///         CuratorVault that supplies it (CuratorVault supplies without a
///         `maxDeposit` check) locks the capital — no exit, no recall, no
///         reallocation can pull it back. Refused at the two admission points:
///         `DeploymentVault4626.initialize` and `CuratorVault.submitCap`.
library VenueAdmission {
    /// @dev Gas cap on the marker probe — an admission path must not be
    ///      griefable by a venue that burns gas on unknown selectors.
    uint256 internal constant MARKER_PROBE_GAS = 30_000;

    /// @notice True iff `venue` answers Morpho Vault V2's `liquidityAdapter()`
    ///         with exactly one ABI word. Returndata is never copied (no
    ///         return-bomb). An EOA, or a contract without the selector,
    ///         answers false.
    function isMorphoVaultV2(address venue) internal view returns (bool isV2) {
        bytes4 sel = IMorphoVaultV2Marker.liquidityAdapter.selector;
        uint256 gasCap = MARKER_PROBE_GAS;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, sel)
            let ok := staticcall(gasCap, venue, ptr, 4, 0, 0)
            isV2 := and(ok, eq(returndatasize(), 32))
        }
    }
}
