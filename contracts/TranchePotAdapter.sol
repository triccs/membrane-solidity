// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ILqPot} from "./LqProfileRegistry.sol";

/// @dev The Transmuter's RESERVED CDT obligations. `seniorRefillEscrow` is CDT
///      already promised to senior-refill claimants — it sits in the same ERC20
///      balance but is NOT free to spend.
interface ITransmuterReserved {
    function seniorRefillEscrow() external view returns (uint256);
}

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
///         bytecode to it is avoided — the adapter reads the ERC20 balance
///         (`cdt.balanceOf(transmuter)`) and nets off the Transmuter's reserved
///         `seniorRefillEscrow`, with no Transmuter change. The 80% HP-47
///         usable-fraction haircut is applied by the REGISTRY consumer
///         (LqProfileRegistry `_potUsable`, USABLE_NUM/USABLE_DEN), not here —
///         `usableCdt()` returns the FREE (unreserved) number, and the
///         registry's min-of + re-query-at-fill makes a swap-drained pot deflate
///         bids gracefully (understatement is the safe direction).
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
    /// @notice FREE CDT the transmuter pot currently holds — the raw balance
    ///         MINUS reserved obligations. The registry clamps this by the HP-47
    ///         usable fraction and re-queries at each fill, so a pot drained by
    ///         swaps/exits between advertisement and fill simply deflates the
    ///         fill (partial, never a phantom fill).
    ///
    /// @dev    The `- seniorRefillEscrow` deduction is LOAD-BEARING, not
    ///         cosmetic. `seniorRefillEscrow` is CDT already promised to
    ///         senior-refill claimants but held in the same ERC20 balance.
    ///         Reporting the RAW balance overstated the pot: the registry's 80%
    ///         haircut is applied to whatever this returns, and 80% of the raw
    ///         balance can still exceed `balance - escrow`, so a virtual fill
    ///         could draw straight through the escrow and leave a later
    ///         `claimRefill` unbacked. Caught by `invariant_escrow_is_backed`
    ///         (C6) after the W6 draw path made the pot spendable. This mirrors
    ///         the Transmuter's OWN definition of free CDT — it computes exactly
    ///         `cdtBal > reserved ? cdtBal - reserved : 0` at Transmuter.sol:1509,
    ///         1530, 1550 and 1739. The never-overstate guarantee is only as
    ///         honest as this input.
    function usableCdt() external view override returns (uint256) {
        uint256 bal = cdt.balanceOf(transmuter);
        uint256 reserved = ITransmuterReserved(transmuter).seniorRefillEscrow();
        return bal > reserved ? bal - reserved : 0;
    }
}
