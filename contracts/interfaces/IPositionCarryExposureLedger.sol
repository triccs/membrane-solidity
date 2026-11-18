// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IPositionCarryExposureLedger
/// @notice No-custody fact ledger that preserves the borrower-position and
///         source-vault identity of every Transmuter exposure increment.
interface IPositionCarryExposureLedger {
    struct ExposureIncrement {
        uint256 positionId;
        address sourceVault;
        uint256 originalExposure;
        uint256 retiredExposure;
    }

    struct Conservation {
        uint256 originalExposure;
        uint256 retiredExposure;
        uint256 liveExposure;
        bool conserved;
    }

    function coordinator() external view returns (address);

    function totalOriginalExposure() external view returns (uint256);
    function totalRetiredExposure() external view returns (uint256);
    /// @notice Current global exposure, derived as lifetime original minus lifetime retired exposure.
    function totalLiveExposure() external view returns (uint256);

    function originalByPositionVault(uint256 positionId, address sourceVault) external view returns (uint256);
    function retiredByPositionVault(uint256 positionId, address sourceVault) external view returns (uint256);
    /// @notice Current exposure for a position-vault pair, derived from its lifetime counters.
    function liveByPositionVault(uint256 positionId, address sourceVault) external view returns (uint256);

    function originalByPosition(uint256 positionId) external view returns (uint256);
    function retiredByPosition(uint256 positionId) external view returns (uint256);
    /// @notice Current exposure for a position, derived from its lifetime counters.
    function liveByPosition(uint256 positionId) external view returns (uint256);

    function originalByVault(address sourceVault) external view returns (uint256);
    function retiredByVault(address sourceVault) external view returns (uint256);
    /// @notice Current exposure for a source vault, derived from its lifetime counters.
    function liveByVault(address sourceVault) external view returns (uint256);

    function recordIncrement(bytes32 incrementId, uint256 positionId, address sourceVault, uint256 exposure)
        external
        returns (bool applied);

    function recordRecovery(bytes32 recoveryId, bytes32 incrementId, uint256 recoveredExposure)
        external
        returns (bool applied);

    /// @dev Unknown IDs return zero-valued facts. Callers must check
    ///      `incrementIdUsed(incrementId)` before treating the result as evidence.
    function increment(bytes32 incrementId) external view returns (ExposureIncrement memory facts, uint256 liveExposure);
    function incrementFacts(bytes32 incrementId) external view returns (bytes32);
    function recoveryFacts(bytes32 recoveryId) external view returns (bytes32);
    function incrementIdUsed(bytes32 incrementId) external view returns (bool);
    function recoveryIdUsed(bytes32 recoveryId) external view returns (bool);

    /// @dev `(0, 0, 0)` is arithmetically conserved for an unknown ID. Callers
    ///      must check `incrementIdUsed(incrementId)` before relying on this view.
    function incrementConservation(bytes32 incrementId) external view returns (Conservation memory values);
    function positionVaultConservation(uint256 positionId, address sourceVault)
        external
        view
        returns (Conservation memory values);
    function positionConservation(uint256 positionId) external view returns (Conservation memory values);
    function vaultConservation(address sourceVault) external view returns (Conservation memory values);
    function globalConservation() external view returns (Conservation memory values);
}
