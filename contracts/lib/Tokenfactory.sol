// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// @title  IMintableBurnableERC20
/// @notice Minimal mint/burn API for protocol-controlled ERC20s. The
///         Solidity port uses concrete ERC20 contracts with OZ AccessControl
///         roles in place of CosmWasm tokenfactory denom-string keying.
/// @dev    `Msg_Tokenfactory_Mint({ denom, to, amount })` from the Quint
///         spec maps to `IMintableBurnableERC20.mint(to, amount)`.
///         `Msg_Tokenfactory_Burn({ denom, from, amount })` maps to
///         `IMintableBurnableERC20.burn(from, amount)`.
interface IMintableBurnableERC20 is IERC20 {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
}

/// @title  MembraneToken
/// @notice Concrete ERC20 with role-gated mint + burn. Deploy one per denom
///         that the Quint spec creates via `Msg_Tokenfactory_CreateDenom`.
///         Protocol contracts (CDP, Vesting, Acquisition, Auction) are
///         granted `MINTER_ROLE` and `BURNER_ROLE` at deploy time per the
///         per-denom authority table in the Solidity port plan.
/// @dev    Two-role-per-action mirrors how the Rust spec's denom admin field
///         was used: any contract holding the role can mint/burn arbitrary
///         amounts. The role grant itself is governance-only via the
///         inherited OZ DEFAULT_ADMIN_ROLE.
/// @dev    PORT-ONLY addition (ERC-2612) — no Rust counterpart; excluded from
///         parity audits. Flagged for its own security review pass. The
///         `ERC20Permit` mixin adds gasless approvals (permit) plus the
///         `nonces`/`DOMAIN_SEPARATOR` surface; it introduces no new
///         mint/burn/role behavior.
contract MembraneToken is ERC20, ERC20Permit, AccessControl, IMintableBurnableERC20 {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");

    constructor(string memory name_, string memory symbol_, address admin)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
    {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyRole(BURNER_ROLE) {
        _burn(from, amount);
    }
}

/// @title  Tokenfactory
/// @notice Library of safe mint/burn helpers used by Vesting, Acquisition,
///         CDP, and Auction. Centralizes the cast from `IERC20` to
///         `IMintableBurnableERC20` so callers don't sprinkle the cast.
/// @dev    Use this library — do NOT call `IMintableBurnableERC20.mint`
///         directly. Keeping the cast here makes the mint/burn surface
///         a single auditable touchpoint.
library Tokenfactory {
    using SafeERC20 for IERC20;

    error MintAmountZero();
    error BurnAmountZero();

    /// @notice Mint `amount` of `token` to `to`. Caller must hold MINTER_ROLE
    ///         on the token.
    function mint(IERC20 token, address to, uint256 amount) internal {
        if (amount == 0) revert MintAmountZero();
        IMintableBurnableERC20(address(token)).mint(to, amount);
    }

    /// @notice Burn `amount` of `token` from `from`. Caller must hold
    ///         BURNER_ROLE on the token.
    function burn(IERC20 token, address from, uint256 amount) internal {
        if (amount == 0) revert BurnAmountZero();
        IMintableBurnableERC20(address(token)).burn(from, amount);
    }

    /// @notice Transfer convenience that uses SafeERC20. Mirrors the
    ///         `Msg_BankSend` queue path from the Quint spec.
    function send(IERC20 token, address to, uint256 amount) internal {
        if (amount == 0) return;
        token.safeTransfer(to, amount);
    }

    /// @notice Pull convenience: SafeERC20 transferFrom.
    function pull(IERC20 token, address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        token.safeTransferFrom(from, to, amount);
    }
}
