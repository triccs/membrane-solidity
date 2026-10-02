// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Dormant accounting facts for one vault's keeper work. No assets are held or paid.
interface IKeeperWorkRootLedger {
    /// @dev Routes classify the destination of source-derived credits.
    ///      CURATOR_RESERVE includes both rootless prefunding and root-bound credits.
    enum SourceRoute {
        KEEPER_FIRST_ESCROW,
        CURATOR_RESERVE,
        DIRECT_YIELD_REWARD
    }
    enum Stage {
        START,
        FINALIZE,
        PROGRESS,
        REKICK
    }

    function vault() external view returns (address);
    function actionKey(bytes32 rootId, Stage stage, uint256 index) external view returns (bytes32);
    function createRoot(bytes32 rootId, uint256 feeCeiling, uint256[4] calldata stageMaximums)
        external
        returns (bool applied);
    function recordSourceLot(
        bytes32 lotId,
        address venue,
        bytes32 recognitionId,
        uint256 grossYield,
        uint64 recognizedAt
    ) external returns (bool applied);
    /// @notice Record a source-derived credit assigned to an existing work root and stage.
    /// @dev This route remains bound to a root even when route is CURATOR_RESERVE.
    function fundSourceCredit(
        bytes32 creditId,
        bytes32 lotId,
        bytes32 rootId,
        Stage stage,
        uint256 index,
        uint256 amount,
        SourceRoute route
    ) external returns (bool applied);
    /// @notice Record source-tagged ordinary reserve prefunding without assigning a work root or stage.
    /// @dev The bound vault must atomically record actual reserve funding; this journal holds no assets.
    function recordRootlessReserveContribution(bytes32 contributionId, bytes32 lotId, uint256 amount)
        external
        returns (bool applied);
    function sourceRouteTotal(bytes32 lotId, SourceRoute route) external view returns (uint256);
    function rootRouteTotal(bytes32 rootId, SourceRoute route) external view returns (uint256);
    function fundVoluntaryBase(bytes32 creditId, bytes32 rootId, Stage stage, uint256 index, uint256 amount)
        external
        returns (bool applied);
    function fundSupplement(bytes32 creditId, bytes32 rootId, Stage stage, uint256 index, uint256 amount)
        external
        returns (bool applied);
    function lockFinalize(bytes32 rootId) external returns (bool applied);
    function recordPayment(
        bytes32 rootId,
        Stage stage,
        uint256 index,
        uint256 baseAmount,
        uint256 supplementAmount,
        uint256 quoteVersion
    ) external returns (bool applied);
}
