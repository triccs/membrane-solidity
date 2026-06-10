// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICdp
/// @notice Stub interface mirroring the Quint `cdp` action surface used by
///         `test/differential/CdpTraceReplay.t.sol`. The Solidity port is
///         expected to satisfy this shape; until then, a mock implementation
///         lives in the test itself.
interface ICdp {
    struct CollateralAsset {
        string denom;
        uint256 amount;
    }

    function deposit(address from, address positionOwner, CollateralAsset[] calldata assets) external;
    function increaseDebt(address from, uint256 positionId, uint256 amount) external;
    function repay(address from, uint256 positionId, address debtor, uint256 amount) external;
    function liquidate(address liquidator, uint256 positionId, address positionOwner) external;
    function fulfillBadDebt(address from, uint256 amount) external;
    function setAffiliate(address from, uint256 positionId, address affiliate, uint256 fee) external;
    function updateConfig(address from, uint256 newLiqFee) external;
    function closePosition(address from, uint256 positionId) external;

    // Read surface used by `_stateHash`.
    function basketCreditMinted() external view returns (uint256);
    function basketPendingRevenue() external view returns (uint256);
    function basketPendingBadDebt() external view returns (uint256);
    function basketCurrentPositionId() external view returns (uint256);
    function liqFee() external view returns (uint256);
}
