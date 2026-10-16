// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {Test} from "forge-std/Test.sol";
import {CarryDecimalToken, CarryCloneFactoryHarness} from "./CuratorCarryLedger.t.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

/// @dev Unit branch-cost fixture. EOA registry/vault are NOT real Registry/Transmuter wiring.
contract ExportLedgerBranchStateTest is Test {
    address internal constant REGISTRY = address(0x123456);
    function test_ExportCommittedLedgerBranchState() public {
        vm.warp(30 days);
        CuratorCarryLedger implementation = new CuratorCarryLedger();
        CarryCloneFactoryHarness factory = new CarryCloneFactoryHarness(address(implementation));
        CarryDecimalToken token = new CarryDecimalToken(18);
        CuratorCarryLedger ledger = CuratorCarryLedger(factory.deploy(
            REGISTRY, address(token), REGISTRY, bytes32("committed-branch")
        ));
        vm.prank(REGISTRY);
        ledger.recordExposureCheckpoint(0, 1000e18);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.deal(REGISTRY, 100 ether);
        assertEq(ledger.registry(), REGISTRY);
        assertEq(ledger.vault(), REGISTRY);
        string memory object = "unit";
        vm.serializeAddress(object, "harness", address(this));
        vm.serializeAddress(object, "sender", REGISTRY);
        vm.serializeAddress(object, "target", address(ledger));
        vm.serializeAddress(object, "carry", address(ledger));
        vm.serializeAddress(object, "factory", address(factory));
        vm.serializeUint(object, "exposure", 1000e18);
        string memory json = vm.serializeUint(object, "timestamp", vm.getBlockTimestamp());
        vm.writeJson(json, "./exports/unit-meta.json");
        vm.dumpState("./exports/unit-alloc.json");
    }
}
