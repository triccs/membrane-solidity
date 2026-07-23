// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ILqPot} from "./LqProfileRegistry.sol";

/// @title  TranchePotAdapter
/// @notice The HP-51 escrow-pot seam between the LiquidationQueue's virtual bid
///         accounting (contracts/LqProfileRegistry.sol) and the Transmuter's
///         tranche CDT "pot". Virtual bids are backed by CDT that STAYS in the
///         transmuter (it uses the capital more — swaps, exits — the double-dip
///         HP-49 intends); this adapter reports the currently-available pot CDT
///         so the registry can value transmuter-backed depth conservatively as
///         `min(commitments, usableCdt × usableFraction)`, re-queried at fill.
///
/// @dev    PORT-ONLY (N4) — no Rust analogue; a honey-pot-redesign seam
///         (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A9 HP-51, and the W6
///         design of record docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md).
///
///         Kept as a THIN external adapter (not a method on the Transmuter) on
///         purpose: the Transmuter is in the EIP-170 known-red trio, so adding
///         bytecode to it is avoided — the adapter reads the raw ERC20 balance
///         (`cdt.balanceOf(transmuter)`) with no Transmuter change. The 80%
///         HP-47 usable-fraction haircut is applied by the REGISTRY consumer
///         (LqProfileRegistry `_potUsable`, USABLE_NUM/USABLE_DEN), not here —
///         `usableCdt()` returns the raw available number, and the registry's
///         min-of + re-query-at-fill makes a swap-drained pot deflate bids
///         gracefully (understatement is the safe direction).
contract TranchePotAdapter is ILqPot {
    IERC20 public immutable cdt;
    address public immutable transmuter;

    error ZeroAddress();

    constructor(address cdt_, address transmuter_) {
        if (cdt_ == address(0) || transmuter_ == address(0)) revert ZeroAddress();
        cdt = IERC20(cdt_);
        transmuter = transmuter_;
    }

    /// @inheritdoc ILqPot
    /// @notice Raw CDT the transmuter pot currently holds. The registry clamps
    ///         this by the HP-47 usable fraction and re-queries at each fill, so
    ///         a pot drained by swaps/exits between advertisement and fill simply
    ///         deflates the fill (partial, never a phantom fill).
    function usableCdt() external view override returns (uint256) {
        return cdt.balanceOf(transmuter);
    }
}
