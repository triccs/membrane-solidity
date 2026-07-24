// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title  PassiveVenue4626  (W7 — deploy-support venue)
/// @notice A plain, standards-compliant ERC-4626 holding venue over a single
///         asset. Yield accrues the ordinary 4626 way — any asset transferred
///         to the vault raises the share rate (`convertToAssets`). Used at
///         deploy as the two flagship rotation venues a `RotationStrategist`
///         allocates between. No admin, no hooks, no yield source of its own —
///         it is a transparent capital-holding wrapper. PORT-ONLY (N4).
contract PassiveVenue4626 is ERC4626 {
    constructor(IERC20 asset_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC4626(asset_)
    {}
}
