// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IFiatTokenBlacklist
/// @notice Minimal slice of Circle's FiatToken (USDC) blacklist surface.
///         USDC's `blacklist(address)` makes every transfer to/from the
///         blacklisted address revert; `isBlacklisted` is the public view.
/// @dev    PORT NOTE: net-new, no Quint parity. Used by the CDP and the
///         Auction to detect that a per-position USDC custody clone has been
///         frozen by Circle so the blacklist auction / bad-debt route can
///         take over. Always invoke behind a gas-metered try/catch — a
///         non-conforming token (no such method) must be treated as
///         "not blacklisted", never as a revert that bricks liquidation.
interface IFiatTokenBlacklist {
    function isBlacklisted(address account) external view returns (bool);
}

/// @title  ITetherBlacklist
/// @notice Minimal slice of Tether's (USDT) blacklist surface. Same semantics
///         as Circle's, different casing: `isBlackListed(address)` (selector
///         0xe47d6060). Tether can additionally `destroyBlackFunds`, zeroing a
///         frozen balance outright — callers must tolerate a frozen custody
///         balance dropping to zero at any time.
/// @dev    PORT NOTE: net-new, no Quint parity. Probed by AssetFreezeList
///         alongside the Circle shape.
interface ITetherBlacklist {
    function isBlackListed(address account) external view returns (bool);
}
