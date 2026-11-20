// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPositionCustody} from "./lib/PositionCustody.sol";

/// @notice The one read this contract makes on the Cdp: who its owner is now.
///         `MembraneAccessControl.owner` is zero after `renounceOwnership`.
interface ICdpOwnerView {
    function owner() external view returns (address);
}

/// @title  ProtocolTreasury
/// @notice PORT-ONLY (no Rust analogue). The holder of custody clones that no
///         blacklist auction sold. `Cdp.routeFrozenToBadDebt` writes the
///         position's debt off into the bad-debt cascade and detaches the
///         frozen clone to `Cdp.protocolTreasury`, which is this contract.
///
///         OWNER RULING 2026-11-19 (board Q94, defect R75): "the Treasury
///         address should be created at deploy since no one owns it."
///         So this contract has NO owner, NO governance and NO upgrade path.
///         The deploy script creates it and nobody names it.
///
///         WHAT IS POSSIBLE TODAY
///         - It receives clones. `PositionCustody.detach` only records this
///           address as the clone's owner. No call is made here.
///         - Anyone can read what a clone holds (`PositionCustody.tokens`).
///
///         WHAT IS NOT POSSIBLE TODAY
///         - Nobody can move a token out of a clone it holds. `claim` and
///           `sweep` revert `SinkUnset` until a sink is attached.
///
///         THE SEAM (`setSink`)
///         Where recovered tokens should go is a design choice that the owner
///         has not made (board Q94, decision D-R75). The code has no
///         permissionless entry that takes a non-CDT token and pays the
///         parties that absorbed the write-off. So the destination is one
///         set-once slot:
///         - `setSink` works once, and only for the account that is the Cdp's
///           owner at that moment. After the launch `renounceOwnership` the
///           Cdp has no owner, so the slot can never be set or changed again.
///         - The sink must be a contract. An account that a person holds
///           would make that person the owner of this treasury.
///         - Before the renounce the Cdp owner can already point
///           `Cdp.protocolTreasury` anywhere, so this adds no trust.
///         If no sink is attached before the renounce, tokens in detached
///         clones stay there for ever. That is the state of this commit.
///
///         NOBODY CAN REDIRECT. `claim` and `sweep` take no destination. Every
///         token goes to `sink`.
/// @dev    No invariant hook and no reentrancy guard: this contract holds no
///         accounting. Its only state is `sink`, written once.
contract ProtocolTreasury {
    using SafeERC20 for IERC20;

    /// @notice The Cdp whose detached clones this contract holds. Its owner,
    ///         while it has one, may attach the sink.
    address public immutable cdp;

    /// @notice The claim module. Zero means no claim path exists yet.
    address public sink;

    error ZeroAddress();
    error NotCdpOwner();
    error SinkAlreadySet();
    error SinkUnset();
    error SinkNotAContract();

    event SinkSet(address indexed sink);
    event CloneClaimed(address indexed clone, address indexed token, address indexed sink, uint256 sent);
    event Swept(address indexed token, address indexed sink, uint256 sent);

    constructor(address cdp_) {
        if (cdp_ == address(0)) revert ZeroAddress();
        cdp = cdp_;
    }

    /// @notice Attach the claim module. One time. Launch wiring only.
    /// @dev    Caller set: the Cdp's CURRENT owner. Zero owner (renounced)
    ///         matches nobody, so this is closed for ever after the renounce.
    function setSink(address sink_) external {
        if (sink != address(0)) revert SinkAlreadySet();
        if (sink_ == address(0)) revert ZeroAddress();
        if (sink_.code.length == 0) revert SinkNotAContract();
        address cdpOwner = ICdpOwnerView(cdp).owner();
        if (cdpOwner == address(0) || msg.sender != cdpOwner) revert NotCdpOwner();
        sink = sink_;
        emit SinkSet(sink_);
    }

    /// @notice Move the whole `token` balance of a detached `clone` to the
    ///         sink. Anyone may call. Reverts while the issuer still has the
    ///         clone frozen (the transfer fails) and while no sink is set.
    /// @dev    PERMISSIONLESS BY DESIGN (`scripts/unguarded-mutators.json`).
    ///         The caller chooses neither the destination nor the amount.
    ///         A contract that only pretends to be a clone can do nothing
    ///         here: this contract holds no tokens and gives no allowance.
    function claim(address clone, address token) external returns (uint256 sent) {
        address s = sink;
        if (s == address(0)) revert SinkUnset();
        uint256 bal = IERC20(token).balanceOf(clone);
        sent = IPositionCustody(clone).claim(token, s, bal);
        emit CloneClaimed(clone, token, s, sent);
    }

    /// @notice Move any `token` that was sent to this contract itself to the
    ///         sink. Anyone may call. Same rule: no destination, no amount.
    /// @dev    PERMISSIONLESS BY DESIGN (`scripts/unguarded-mutators.json`).
    function sweep(address token) external returns (uint256 sent) {
        address s = sink;
        if (s == address(0)) revert SinkUnset();
        sent = IERC20(token).balanceOf(address(this));
        if (sent != 0) IERC20(token).safeTransfer(s, sent);
        emit Swept(token, s, sent);
    }
}
