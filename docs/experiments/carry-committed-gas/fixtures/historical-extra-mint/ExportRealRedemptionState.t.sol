// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {CarryRedemptionGasHarnessBase} from "./CarryRedemptionGasHarness.t.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";

/// @dev Exports existing fixture state only. Neither dump nor fixture-test gas is measured.
contract ExportRealRedemptionStateTest is CarryRedemptionGasHarnessBase {
    function test_ExportCommittedRealRedemptionState() public {
        (CuratorVault vault,,) = _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        cdt.mint(LENDER, 1_000_000e18); // Same lender funding as the unchanged gas fixture.
        assertGe(cdt.balanceOf(LENDER), PER_CHILD, "exported lender CDT funding");
        vm.prank(LENDER);
        cdt.approve(address(draw), type(uint256).max);
        vm.deal(LENDER, 100 ether);
        assertTrue(cvFactory.isFactoryVault(address(vault)));
        address carry = cvFactory.carryLedgerOf(address(vault));
        assertEq(registry.redemptionExposure(address(vault)), PER_CHILD);
        string memory object = "real";
        vm.serializeAddress(object, "harness", address(this));
        vm.serializeAddress(object, "sender", LENDER);
        vm.serializeAddress(object, "target", address(draw));
        vm.serializeAddress(object, "registry", address(registry));
        vm.serializeAddress(object, "vault", address(vault));
        vm.serializeAddress(object, "carry", carry);
        vm.serializeAddress(object, "factory", address(cvFactory));
        vm.serializeAddress(object, "engine", address(engine));
        vm.serializeAddress(object, "paired", address(paired));
        vm.serializeAddress(object, "cdt", address(cdt));
        vm.serializeUint(object, "exposure", PER_CHILD);
        string memory json = vm.serializeUint(object, "timestamp", vm.getBlockTimestamp());
        vm.writeJson(json, "./exports/real-meta.json");
        vm.dumpState("./exports/real-alloc.json");
    }
}
