// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @dev A minimal concrete to exercise the abstract base. Records every
///      applied change in a public log so tests can assert correctness.
contract AccessControlHarness is MembraneAccessControl {
    bytes32 public lastFieldId;
    bytes public lastValue;

    constructor(address owner_, address governance_) {
        _initAccessControl(owner_, governance_);
    }

    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        lastFieldId = fieldId;
        lastValue = newValue;
    }

    function exposeGovOrTimelock(bytes32 fieldId) external view returns (bool) {
        return _govOrTimelock(fieldId);
    }

    /// @dev Concrete probe for the `onlyOwnerOrGovernance` modifier.
    function onlyOwnerOrGovernanceProbe() external onlyOwnerOrGovernance returns (bool) {
        return true;
    }
}

contract MembraneAccessControlTest is Test {
    AccessControlHarness internal ac;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);

    bytes32 internal constant FIELD = bytes32("transmuter.usage_fee");

    function setUp() public {
        ac = new AccessControlHarness(OWNER, GOV);
    }

    // ---------------------------------------------------------------
    // inv_owner_governance_distinct
    // ---------------------------------------------------------------

    function test_Init_RejectsCollision() public {
        vm.expectRevert(MembraneAccessControl.OwnerGovernanceCollision.selector);
        new AccessControlHarness(OWNER, OWNER);
    }

    function test_Init_RejectsZeroOwner() public {
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        new AccessControlHarness(address(0), GOV);
    }

    function test_Init_RejectsZeroGovernance() public {
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        new AccessControlHarness(OWNER, address(0));
    }

    function test_OwnerGovernanceDistinct_OnInit() public view {
        assertEq(ac.owner(), OWNER);
        assertEq(ac.governance(), GOV);
        assertTrue(ac.owner() != ac.governance());
    }

    // ---------------------------------------------------------------
    // 2-step owner transfer
    // ---------------------------------------------------------------

    function test_OwnerTransfer_Roundtrip() public {
        vm.prank(OWNER);
        ac.proposeOwnerTransfer(ALICE);
        assertEq(ac.pendingOwner(), ALICE);
        assertEq(ac.owner(), OWNER);

        vm.prank(ALICE);
        ac.acceptOwnerTransfer();
        assertEq(ac.owner(), ALICE);
        assertEq(ac.pendingOwner(), address(0));
    }

    function test_OwnerTransfer_RejectsNonPendingAccept() public {
        vm.prank(OWNER);
        ac.proposeOwnerTransfer(ALICE);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotPendingOwner.selector);
        ac.acceptOwnerTransfer();
    }

    function test_OwnerTransfer_RejectsCollisionWithGovernance() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.OwnerGovernanceCollision.selector);
        ac.proposeOwnerTransfer(GOV);
    }

    function test_OwnerTransfer_Cancel() public {
        vm.prank(OWNER);
        ac.proposeOwnerTransfer(ALICE);
        vm.prank(OWNER);
        ac.cancelOwnerTransfer();
        assertEq(ac.pendingOwner(), address(0));

        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.NotPendingOwner.selector);
        ac.acceptOwnerTransfer();
    }

    // ---------------------------------------------------------------
    // Governance update
    // ---------------------------------------------------------------

    function test_GovernanceUpdate_OnlyGovernance() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotGovernance.selector);
        ac.updateGovernance(ALICE);

        vm.prank(GOV);
        ac.updateGovernance(ALICE);
        assertEq(ac.governance(), ALICE);
    }

    function test_GovernanceUpdate_PreservesDistinct() public {
        vm.prank(GOV);
        vm.expectRevert(MembraneAccessControl.OwnerGovernanceCollision.selector);
        ac.updateGovernance(OWNER);
    }

    // ---------------------------------------------------------------
    // Timelock window — 14d + 2d
    // ---------------------------------------------------------------

    function test_Timelock_WindowMatchesConstants() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));

        (,,, uint64 createdAt, uint64 unlockTime, uint64 expireTime) = ac.pendingChanges(FIELD);
        assertEq(unlockTime - createdAt, MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        assertEq(expireTime - unlockTime, MembraneConstants.DEFAULT_TIMELOCK_EXECUTE_S);
    }

    function test_Timelock_RejectsEarlyExecute() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));

        vm.expectRevert();
        ac.executeConfigChange(FIELD);
    }

    function test_Timelock_AcceptsInWindow() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));

        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        // Permissionless execute.
        vm.prank(BOB);
        ac.executeConfigChange(FIELD);

        assertEq(ac.lastFieldId(), FIELD);
        assertEq(ac.lastValue(), abi.encode(uint256(1e16)));
        // Pending cleared.
        (,,, uint64 createdAt,,) = ac.pendingChanges(FIELD);
        assertEq(createdAt, 0);
    }

    function test_Timelock_RejectsAfterExpire() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));

        vm.warp(
            block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S
                + MembraneConstants.DEFAULT_TIMELOCK_EXECUTE_S + 1
        );
        vm.expectRevert();
        ac.executeConfigChange(FIELD);
    }

    function test_Timelock_RejectsDuplicatePending() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(MembraneAccessControl.ChangeAlreadyPending.selector, FIELD));
        ac.requestConfigChange(FIELD, abi.encode(uint256(2e16)));
    }

    function test_Timelock_Cancel() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
        vm.prank(OWNER);
        ac.cancelConfigChange(FIELD);

        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert(abi.encodeWithSelector(MembraneAccessControl.NoPendingChange.selector, FIELD));
        ac.executeConfigChange(FIELD);
    }

    function test_RequestConfigChange_OnlyOwner() public {
        vm.prank(GOV);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
    }

    // ---------------------------------------------------------------
    // gov_or_timelock_satisfied predicate
    // ---------------------------------------------------------------

    function test_GovOrTimelock_GovImmediate() public {
        vm.prank(GOV);
        assertTrue(ac.exposeGovOrTimelock(FIELD));
    }

    function test_GovOrTimelock_NoPending_NotGov_False() public {
        vm.prank(BOB);
        assertFalse(ac.exposeGovOrTimelock(FIELD));
    }

    function test_GovOrTimelock_PendingButLocked_False() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
        vm.prank(BOB);
        assertFalse(ac.exposeGovOrTimelock(FIELD));
    }

    function test_GovOrTimelock_PendingUnlocked_True() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.prank(BOB);
        assertTrue(ac.exposeGovOrTimelock(FIELD));
    }

    // ---------------------------------------------------------------
    // Coverage gap fillers
    // ---------------------------------------------------------------

    function test_OnlyOwnerOrGovernance_AcceptsOwner() public {
        vm.prank(OWNER);
        assertTrue(ac.onlyOwnerOrGovernanceProbe());
    }

    function test_OnlyOwnerOrGovernance_AcceptsGovernance() public {
        vm.prank(GOV);
        assertTrue(ac.onlyOwnerOrGovernanceProbe());
    }

    function test_OnlyOwnerOrGovernance_RejectsOther() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwnerOrGovernance.selector);
        ac.onlyOwnerOrGovernanceProbe();
    }

    function test_ProposeOwnerTransfer_RejectsZero() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        ac.proposeOwnerTransfer(address(0));
    }

    function test_UpdateGovernance_RejectsZero() public {
        vm.prank(GOV);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        ac.updateGovernance(address(0));
    }

    function test_CancelConfigChange_RejectsNoPending() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(MembraneAccessControl.NoPendingChange.selector, FIELD));
        ac.cancelConfigChange(FIELD);
    }

    function test_CancelConfigChange_OnlyOwner() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        ac.cancelConfigChange(FIELD);
    }

    function test_CancelOwnerTransfer_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        ac.cancelOwnerTransfer();
    }

    function test_AcceptOwnerTransfer_RejectsCollisionAfterGovUpdate() public {
        // Owner proposes ALICE; then governance updates to ALICE — collision
        // should prevent ALICE from accepting.
        vm.prank(OWNER);
        ac.proposeOwnerTransfer(ALICE);
        vm.prank(GOV);
        ac.updateGovernance(ALICE);

        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.OwnerGovernanceCollision.selector);
        ac.acceptOwnerTransfer();
    }

    function test_GovOrTimelock_PendingExpired_False() public {
        vm.prank(OWNER);
        ac.requestConfigChange(FIELD, abi.encode(uint256(1e16)));
        vm.warp(
            block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S
                + MembraneConstants.DEFAULT_TIMELOCK_EXECUTE_S + 1
        );
        vm.prank(BOB);
        assertFalse(ac.exposeGovOrTimelock(FIELD));
    }
}
