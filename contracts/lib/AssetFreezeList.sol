// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IFiatTokenBlacklist, ITetherBlacklist} from "../interfaces/IFiatTokenBlacklist.sol";

/// @title  AssetFreezeList
/// @notice Per-ASSET capability probe for an issuer freeze list.
/// @dev    PORT NOTE: net-new, no Quint parity.
///
///         WHY A CAPABILITY CHECK: the isolation design exists because ANY
///         collateral asset may turn out to carry an issuer freeze, and which
///         one cannot be known ex ante. So the probe must be asked of the
///         asset, not assumed of USDC. An asset that does not implement the
///         surface reports NOT frozen — it must never revert, because the
///         probe sits on the liquidation path and a revert there bricks the
///         position permanently.
library AssetFreezeList {
    /// @notice True only when `asset` implements a recognised freeze-list view
    ///         AND reports `account` frozen.
    /// @dev    Deliberately a raw `staticcall` rather than `try/catch`: a
    ///         `try` whose SUCCESS-path returndata fails to ABI-decode does
    ///         NOT fall into `catch`, it reverts the caller. A token with a
    ///         permissive fallback (returns 0 bytes) would therefore brick
    ///         liquidation under `try/catch`. Requiring exactly 32 bytes back
    ///         makes "no such method" indistinguishable from "not frozen",
    ///         which is the documented intent of the probe.
    ///
    ///         RECOGNISED ABIS: Circle's `isBlacklisted(address)` (0xfe575a87)
    ///         and Tether's `isBlackListed(address)` (0xe47d6060). Frozen if
    ///         EITHER probe answers true. Assets with an unknown freeze-list
    ///         ABI report NOT frozen here; for those the seizure-transfer
    ///         failure observed in the liquidation path is the only signal.
    function isFrozen(address asset, address account) internal view returns (bool) {
        if (asset == address(0) || account == address(0)) return false;
        if (_probe(asset, abi.encodeWithSelector(IFiatTokenBlacklist.isBlacklisted.selector, account))) return true;
        return _probe(asset, abi.encodeWithSelector(ITetherBlacklist.isBlackListed.selector, account));
    }

    /// @dev One selector probe; see {isFrozen} for why this is a raw staticcall.
    function _probe(address asset, bytes memory callData) private view returns (bool) {
        (bool ok, bytes memory ret) = asset.staticcall(callData);
        if (!ok || ret.length != 32) return false;
        return abi.decode(ret, (bool));
    }
}
