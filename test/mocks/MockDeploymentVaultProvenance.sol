// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CuratorVaultFactory, CuratorVaultInitCodeStore} from "../../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorCarryLedger} from "../../contracts/vaults/CuratorCarryLedger.sol";
import {BridgeRecoveryLedger} from "../../contracts/vaults/BridgeRecoveryLedger.sol";
import {KeeperExecutionReserveLedger} from "../../contracts/vaults/KeeperExecutionReserveLedger.sol";

function deployCuratorIncentiveFacet() returns (address) {
    return address(new CuratorIncentiveFacet());
}

/// @dev Mirrors the production script's off-factory shard deployment.
function deployCuratorInitCodeStores() returns (address headStore, address tailStore) {
    bytes memory full = type(CuratorVault).creationCode;
    uint256 cut = (full.length + 1) / 2;
    bytes memory head = new bytes(cut);
    bytes memory tail = new bytes(full.length - cut);
    for (uint256 i; i < cut; i += 32) {
        assembly ("memory-safe") { mstore(add(add(head, 32), i), mload(add(add(full, 32), i))) }
    }
    for (uint256 i; i < tail.length; i += 32) {
        assembly ("memory-safe") { mstore(add(add(tail, 32), i), mload(add(add(full, 32), add(cut, i)))) }
    }
    headStore = address(new CuratorVaultInitCodeStore(head));
    tailStore = address(new CuratorVaultInitCodeStore(tail));
}

function deployCuratorVaultFactory(address deploymentVaultFactory) returns (CuratorVaultFactory factory) {
    (address headStore, address tailStore) = deployCuratorInitCodeStores();
    factory = new CuratorVaultFactory(
        deploymentVaultFactory,
        deployCuratorIncentiveFacet(),
        headStore,
        tailStore,
        address(new CuratorCarryLedger()),
        address(new BridgeRecoveryLedger()),
        address(new KeeperExecutionReserveLedger())
    );
}

/// @dev Test-only provenance seam for suites whose subject is not deployment
///      lineage. Dedicated provenance tests use the real factory instead.
contract MockDeploymentVaultProvenance {
    mapping(address venue => bool admitted) public isFactoryVault;

    function setFactoryVault(address venue, bool admitted) external {
        isFactoryVault[venue] = admitted;
    }

    function isCuratorVault(address) external pure returns (bool) {
        return false;
    }

    function carryLedgerOf(address) external pure returns (address) {
        return address(0);
    }
}

/// @dev Test-only allow-all seam used by legacy cap/allocation fixtures.
contract AllowAllDeploymentVaultProvenance {
    function isFactoryVault(address) external pure returns (bool) {
        return true;
    }

    function isCuratorVault(address) external pure returns (bool) {
        return false;
    }

    function carryLedgerOf(address) external pure returns (address) {
        return address(0);
    }
}

/// @dev Test-only Registry admission seam for suites that exercise the legacy
///      positionless allocator path rather than CuratorVault factory lifecycle.
contract AllowAllCuratorVaultAdmission {
    function isFactoryVault(address) external pure returns (bool) {
        return true;
    }
}
