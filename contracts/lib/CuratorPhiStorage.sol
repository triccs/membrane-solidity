// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title CuratorPhiStorage
/// @notice ERC-7201 namespaced storage for the vault-scoped phi trip state.
/// @dev The namespace isolates delegatecalled facet state from CuratorRegistry's
///      legacy layout. The slot is
///      `keccak256(abi.encode(uint256(keccak256("membrane.storage.CuratorPhi")) - 1)) & ~bytes32(uint256(0xff))`.
library CuratorPhiStorage {
    bytes32 internal constant STORAGE_SLOT = 0xa25683b2b6e25846c195cc5daa12fb9990845c3f2709a83e99a220c020bc7a00;

    struct Layout {
        mapping(address vault => uint256 rateWad) phiRankRate;
        mapping(address vault => uint64 timestamp) phiLockUntil;
        mapping(address vault => uint256 amount) owedPhi;
        mapping(address vault => uint256 version) declarationVersion;
        /// @dev False is the owner-confirmed default: lazily clear the rank
        ///      override at the first checkpoint on/after `phiLockUntil`.
        mapping(address vault => bool enabled) stickyPhiRank;
        /// @dev Monotone identity for separately chargeable incidents. A
        ///      declaration version alone is insufficient because the same
        ///      rate can fail again after the fixed twelve-hour window.
        mapping(address vault => uint256 nonce) incidentNonce;
        /// @dev Vault-scoped delayed protocol-rate increase. This state follows
        ///      the vault across curator succession; the role holder is not the
        ///      economic identity of the pending user notice.
        mapping(address vault => uint256 rateWad) pendingDeclaredRate;
        mapping(address vault => uint64 timestamp) pendingDeclaredRateValidAt;
        /// @dev End of the open miss incident and the largest part missed in it.
        ///      It also stays open while `owedPhi` is unpaid. A worse miss in it pays only the difference, so a
        ///      small miss cannot buy immunity for a large one (Q288, Q294).
        mapping(address vault => uint64 timestamp) missWindowUntil;
        mapping(address vault => uint256 shareWad) missWindowShare;
    }

    function layout() internal pure returns (Layout storage state) {
        bytes32 slot = STORAGE_SLOT;
        assembly ("memory-safe") {
            state.slot := slot
        }
    }
}
