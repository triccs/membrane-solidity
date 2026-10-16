// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {CarryRedemptionGasHarnessBase} from "./CarryRedemptionGasHarness.t.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";

/// @notice Diagnostic attribution only; recorder instrumentation is not a gas benchmark.
/// @dev Reuses the unchanged healthy-one-child fixture, cooling and service route.
///      No storage seeding, production edit, maturity/history/cohort pruning or policy change.
contract CarryExposureWriteAttributionTest is CarryRedemptionGasHarnessBase {
    struct Write {
        bytes32 slot;
        bytes32 previousValue;
        bytes32 newValue;
    }

    event ExposureFrame(uint256 indexed accessIndex, uint64 depth, uint256 beforeExposure, uint256 afterExposure);
    event ExposureWrite(
        uint256 indexed frameIndex,
        uint256 sequence,
        uint256 accessIndex,
        uint256 storageIndex,
        bytes32 slot,
        bytes32 previousValue,
        bytes32 newValue
    );
    event ExposureSlotSummary(uint256 indexed frameIndex, bytes32 slot, uint256 writes, uint256 changedWrites);

    function test_Diagnostic_HealthyOneChildExposureCheckpointWrites() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false, GAS_SCENARIO_RATE_WAD);
        address carry = cvFactory.carryLedgerOf(address(vault));
        CuratorCarryLedger ledger = CuratorCarryLedger(carry);
        assertTrue(cvFactory.isFactoryVault(address(vault)), "real factory vault required");
        assertEq(ledger.vault(), address(vault), "Carry clone must bind the real vault");
        assertEq(ledger.liveExposure(), PER_CHILD, "original healthy exposure");
        (uint256 liveBefore, uint256 matureBefore, uint256 maturingBefore,) =
            ledger.maturityStateAt(uint64(block.timestamp));
        assertEq(liveBefore, PER_CHILD);
        assertEq(matureBefore, PER_CHILD, "unchanged fixture must reach matured interval");
        assertEq(maturingBefore, 0);
        uint256 lenderBefore = paired.balanceOf(LENDER);

        vm.startStateDiffRecording();
        (uint256 served, uint256 unused,) = _engineRedeem(vault, dvs, venues, PER_CHILD, true);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        assertEq(served, PER_CHILD, "completed one-child redemption");
        assertEq(unused, 0, "no deferred CDT");
        assertEq(paired.balanceOf(LENDER) - lenderBefore, PER_CHILD, "physical lender payout");
        assertEq(vault.venueRedemptionRetryAt(address(dvs[0])), 0, "healthy child not timed out");
        assertEq(registry.redemptionExposure(address(vault)), 0, "registry exposure retired");
        assertEq(ledger.liveExposure(), 0, "Carry exposure retired");
        (uint256 liveAfter, uint256 matureAfter, uint256 maturingAfter, uint256 eligibleAfter) =
            ledger.maturityStateAt(uint64(block.timestamp));
        assertEq(liveAfter, 0);
        assertEq(matureAfter, 0);
        assertEq(maturingAfter, 0);
        assertEq(eligibleAfter, 0);

        _reportCheckpointWrites(accesses, carry);
    }

    function _reportCheckpointWrites(Vm.AccountAccess[] memory accesses, address carry) internal {
        uint256 frames;
        uint256 closeFrames;
        uint256 writes;
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory entry = accesses[i];
            if (
                entry.kind != VmSafe.AccountAccessKind.Call || entry.account != carry
                    || entry.accessor != address(registry) || entry.reverted || entry.data.length != 68
                    || bytes4(entry.data) != CuratorCarryLedger.recordExposureCheckpoint.selector
            ) continue;
            ++frames;
            bytes memory data = entry.data;
            uint256 beforeExposure;
            uint256 afterExposure;
            assembly ("memory-safe") {
                beforeExposure := mload(add(data, 36))
                afterExposure := mload(add(data, 68))
            }
            if (beforeExposure == PER_CHILD && afterExposure == 0) ++closeFrames;
            emit ExposureFrame(i, entry.depth, beforeExposure, afterExposure);
            emit log(string.concat(
                    "exposure frame=",
                    vm.toString(i),
                    " depth=",
                    vm.toString(uint256(entry.depth)),
                    " before=",
                    vm.toString(beforeExposure),
                    " after=",
                    vm.toString(afterExposure)
                ));
            writes += _reportFrame(accesses, i, carry);
        }
        assertGt(frames, 0, "recorder must find actual registry-to-Carry checkpoint CALL");
        assertEq(closeFrames, 1, "must observe the completed healthy full-close checkpoint");
        assertGt(writes, 0, "must observe successful Carry checkpoint storage writes");
        emit log_named_uint("successful exposure checkpoint frames", frames);
        emit log_named_uint("successful exposure checkpoint writes", writes);
    }

    function _reportFrame(Vm.AccountAccess[] memory accesses, uint256 root, address carry)
        internal
        returns (uint256 count)
    {
        uint256 end = root + 1;
        uint64 rootDepth = accesses[root].depth;
        // Include descendants and a Resume of this exact clone at root depth.
        // A lower depth, a sibling call, or another account's same-depth Resume
        // ends the frame. Same-depth BALANCE/EXTCODE observations do not end it.
        for (; end < accesses.length; ++end) {
            Vm.AccountAccess memory next = accesses[end];
            if (next.depth < rootDepth) break;
            if (next.depth == rootDepth) {
                if (next.kind == VmSafe.AccountAccessKind.Resume) {
                    if (next.account != carry) break;
                } else if (_entersFrame(next.kind)) {
                    break;
                }
            }
        }
        uint256 capacity;
        for (uint256 i = root; i < end; ++i) {
            capacity += accesses[i].storageAccesses.length;
        }
        Write[] memory selected = new Write[](capacity);
        for (uint256 i = root; i < end; ++i) {
            if (accesses[i].reverted) continue;
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory access = accesses[i].storageAccesses[j];
                // Delegatecall's callee may be implementation code; the storage
                // account must still be this real factory-bound Carry clone.
                if (!access.isWrite || access.reverted || access.account != carry) continue;
                selected[count] = Write(access.slot, access.previousValue, access.newValue);
                emit ExposureWrite(root, count, i, j, access.slot, access.previousValue, access.newValue);
                emit log(string.concat(
                        "write frame=",
                        vm.toString(root),
                        " seq=",
                        vm.toString(count),
                        " access=",
                        vm.toString(i),
                        " storageIndex=",
                        vm.toString(j),
                        " slot=",
                        vm.toString(access.slot),
                        " old=",
                        vm.toString(access.previousValue),
                        " new=",
                        vm.toString(access.newValue)
                    ));
                ++count;
            }
        }
        for (uint256 i; i < count; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (selected[j].slot == selected[i].slot) seen = true;
            }
            if (seen) continue;
            uint256 repeats;
            uint256 changed;
            for (uint256 j = i; j < count; ++j) {
                if (selected[j].slot != selected[i].slot) continue;
                ++repeats;
                if (selected[j].previousValue != selected[j].newValue) ++changed;
            }
            emit ExposureSlotSummary(root, selected[i].slot, repeats, changed);
            emit log(string.concat(
                    "slot summary frame=",
                    vm.toString(root),
                    " slot=",
                    vm.toString(selected[i].slot),
                    " writes=",
                    vm.toString(repeats),
                    " changed=",
                    vm.toString(changed)
                ));
        }
    }

    function _entersFrame(VmSafe.AccountAccessKind kind) internal pure returns (bool) {
        return kind == VmSafe.AccountAccessKind.Call || kind == VmSafe.AccountAccessKind.DelegateCall
            || kind == VmSafe.AccountAccessKind.StaticCall || kind == VmSafe.AccountAccessKind.CallCode
            || kind == VmSafe.AccountAccessKind.Create;
    }
}
