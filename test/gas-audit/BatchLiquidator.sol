// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ICdpLiq {
    function liquidate(uint256 positionId, address positionOwner) external;
}

/// @title  MembraneBatchLiquidator
/// @notice Minimal N-position batch wrapper, the Membrane twin of
///         `gas-audit/morpho/MorphoBatchLiquidator.sol`. Its ONLY job is to
///         loop `Cdp.liquidate`, so the measured gas of `liquidateMany` minus
///         N x the single-liquidation cost is the marginal batching saving
///         (warm account + warm-slot reuse across positions).
/// @dev    `msg.sender` inside `Cdp.liquidate` is this contract, not an EOA.
///         Any caller fee is therefore paid here; that is intentional and
///         mirrors how a real keeper bot batches.
contract MembraneBatchLiquidator {
    error LengthMismatch();

    function liquidateMany(address cdp, uint256[] calldata pids, address[] calldata owners) external {
        if (pids.length != owners.length) revert LengthMismatch();
        for (uint256 i; i < pids.length; ++i) {
            ICdpLiq(cdp).liquidate(pids[i], owners[i]);
        }
    }
}
