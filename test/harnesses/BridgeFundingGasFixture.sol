// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Imported to keep the separate measured deployment in the same fresh compile packet.
import {BridgeFundingReconciler} from "../../contracts/vaults/BridgeFundingReconciler.sol";
import {BridgeRecoveryLedger} from "../../contracts/vaults/BridgeRecoveryLedger.sol";
import {BridgeRecoveryFactory, BridgeRecoveryAuthority} from "../BridgeRecoveryLedger.t.sol";

/// @notice LOCAL component measurement only; no canonical-auth or custody proof.
/// @dev Inject separately deployed dependencies; never embed their creation code.
contract BridgeFundingGasFixture {
    BridgeRecoveryLedger public immutable ledger;
    BridgeRecoveryAuthority public immutable authority;
    uint256 public immutable owners;
    uint256 public immutable positives;
    uint256 public immutable depth;
    uint256 public preCursor;
    uint256 public postCursor;
    uint256 public lotId;
    uint256 public funded;
    bytes32 public constant SOURCE = keccak256("local-component-gas-loss");

    constructor(address factory_, address authority_, address vault_, uint256 n, uint256 z, uint256 k) {
        require(n > z && n <= 512 && (k == 2 || k == 32), "matrix");
        owners = n;
        positives = n - z;
        depth = k;
        authority = BridgeRecoveryAuthority(authority_);
        ledger = BridgeRecoveryFactory(factory_).deploy(vault_, authority_);
    }

    function ownerAt(uint256 index) public pure returns (address) {
        return address(uint160(0x100000 + index));
    }

    function setupPre(uint256 expected, uint256 count) external {
        require(lotId == 0 && expected == preCursor && count > 0 && count <= 32, "pre page");
        uint256 end = expected + count;
        require(end <= 2 * owners, "pre end");
        for (uint256 j = expected; j < end; ++j) {
            uint256 i = j / 2;
            uint256 baseline = i < positives ? 1 : 0;
            _change(j, ownerAt(i), j % 2 == 0 ? baseline + 1 : baseline);
        }
        preCursor = end;
    }

    function freeze() external {
        require(lotId == 0 && preCursor == 2 * owners, "pre incomplete");
        (bool applied, uint256 id) = authority.debit(ledger, SOURCE, 2 * positives, false);
        require(applied && id == 1, "debit");
        lotId = id;
    }

    function setupPost(uint256 expected, uint256 count) external {
        require(lotId == 1 && expected == postCursor && count > 0 && count <= 32, "post page");
        uint256 end = expected + count;
        require(end <= (depth - 2) * owners, "post end");
        for (uint256 j = expected; j < end; ++j) {
            uint256 i = j / (depth - 2);
            uint256 baseline = i < positives ? 1 : 0;
            _change(2 * owners + j, ownerAt(i), j % 2 == 0 ? baseline + 1 : baseline);
        }
        postCursor = end;
    }

    function fundTo(uint256 target) external {
        require(lotId == 1 && postCursor == (depth - 2) * owners, "setup incomplete");
        require(
            (funded == 0 && target == positives + 1) || (funded == positives + 1 && target == 2 * positives),
            "fund stage"
        );
        (bool applied, uint256 amount) =
            authority.fundSource(ledger, keccak256(abi.encode(address(this), target)), SOURCE, target - funded);
        require(applied && amount == target - funded, "fund");
        funded = target;
    }

    function _change(uint256 index, address owner, uint256 next) private {
        uint256 total = ledger.currentTotalShares() + next - ledger.currentOwnerShares(owner);
        (bool applied, uint256 checkpoint) =
            authority.change(ledger, keccak256(abi.encode(address(this), index)), owner, next, total);
        require(applied && checkpoint == index + 1, "checkpoint");
    }
}
