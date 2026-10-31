// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {BridgeRecoveryFactory, BridgeRecoveryAuthority, BridgeRecoveryVault} from "./BridgeRecoveryLedger.t.sol";

/// @dev Uses the existing factory helper to initialize real production ledger clones.
contract R46HistoricalOwnerIndexTest is Test {
    address internal constant A = address(0xA11CE);
    address internal constant B = address(0xB0B);
    address internal constant C = address(0xCAFE);
    BridgeRecoveryFactory internal factory;
    BridgeRecoveryAuthority internal authority;
    BridgeRecoveryVault internal vault;
    BridgeRecoveryLedger internal ledger;

    function setUp() public {
        factory = new BridgeRecoveryFactory(address(new BridgeRecoveryLedger()));
        authority = new BridgeRecoveryAuthority();
        vault = new BridgeRecoveryVault();
        ledger = factory.deploy(address(vault), address(authority));
    }

    function test_UniquePositiveOwnersBurnsAndReturningOwners() public {
        assertEq(ledger.historicalOwnerCount(), 0);
        _change("a", A, 60, 60);
        _change("b", B, 40, 100);
        _change("a-add", A, 70, 110);
        _change("a-exit", A, 0, 40);
        _change("a-return", A, 30, 70);
        assertEq(ledger.historicalOwnerCount(), 2);
        assertEq(ledger.historicalOwnerAt(0), A);
        assertEq(ledger.historicalOwnerAt(1), B);
        (, uint256 lot) = authority.debit(ledger, "after-return", 7, false);
        assertEq(ledger.lotHistoricalOwnerCount(lot), 2);
        _assertComplete(lot);
    }

    function test_ZeroNoOpInvalidConflictAndUnauthorizedCannotAppend() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.InvalidOwnershipDelta.selector, uint256(0), uint256(0), uint256(0), uint256(0)
            )
        );
        authority.change(ledger, "zero", C, 0, 0);
        assertEq(ledger.historicalOwnerCount(), 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordBridgeOwnershipChange("unauthorized", C, 1, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.InvalidOwnershipDelta.selector, uint256(0), uint256(1), uint256(0), uint256(2)
            )
        );
        authority.change(ledger, "invalid", C, 1, 2);
        assertEq(ledger.historicalOwnerCount(), 0);
        assertEq(ledger.ownershipCheckpointCount(), 0);
        _change("a", A, 60, 60);
        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.InvalidOwnershipDelta.selector, uint256(60), uint256(60), uint256(60), uint256(60)
            )
        );
        authority.change(ledger, "noop", A, 60, 60);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.OwnershipMutationConflict.selector, bytes32("a")));
        authority.change(ledger, "a", C, 1, 61);
        assertEq(ledger.historicalOwnerCount(), 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordBridgeDebit("unauthorized-debit", 1, false);
        assertEq(ledger.lotCount(), 0);
        vm.expectRevert(IBridgeRecoveryLedger.ZeroDebitCannotCloseEpoch.selector);
        authority.debit(ledger, "invalid-close", 0, true);
        assertEq(ledger.lotCount(), 0);
        assertEq(ledger.historicalOwnerCount(), 1);
        // Failed/no-op identities were not consumed and may later record valid positive shares.
        _change("zero", C, 1, 61);
        assertEq(ledger.historicalOwnerCount(), 2);
    }

    function test_EpochDepletionAndWithdrawalClosureRetainUniqueHistory() public {
        _change("a", A, 60, 60);
        _change("b", B, 40, 100);
        (, uint256 oldLot) = authority.debit(ledger, "depletion", 100, true);
        assertEq(ledger.ownershipEpoch(), 2);
        assertEq(ledger.historicalOwnerCount(), 2);
        _change("successor", C, 20, 20);
        _change("a-new-epoch", A, 10, 30);
        (, uint256 nextLot) = authority.debit(ledger, "next", 10, false);
        assertEq(ledger.historicalOwnerCount(), 3);
        assertEq(ledger.lotHistoricalOwnerCount(oldLot), 2);
        assertEq(ledger.lotHistoricalOwnerCount(nextLot), 3);
        assertEq(ledger.ownerSharesAtLot(oldLot, C), 0);
        assertEq(ledger.ownerSharesAtLot(nextLot, B), 0);
        _change("c-exit", C, 0, 10);
        _change("a-exit", A, 0, 0);
        assertEq(ledger.ownershipEpoch(), 3);
        assertEq(ledger.historicalOwnerCount(), 3);
        _assertComplete(oldLot);
        _assertComplete(nextLot);
    }

    function test_OldLotPrefixAndOwnershipSourceReplaysRemainImmutable() public {
        _change("a", A, 60, 60);
        (, uint256 oldLot) = authority.debit(ledger, "old", 10, false);
        _change("b", B, 40, 100);
        (bool applied, uint256 checkpoint) = authority.change(ledger, "a", A, 60, 60);
        assertFalse(applied);
        assertEq(checkpoint, 1);
        (applied, checkpoint) = authority.debit(ledger, "old", 10, false);
        assertFalse(applied);
        assertEq(checkpoint, oldLot);
        assertEq(ledger.lotHistoricalOwnerCount(oldLot), 1);
        assertEq(ledger.historicalOwnerCount(), 2);
        (, uint256 freshLot) = authority.debit(ledger, "fresh", 10, false);
        assertEq(ledger.lotHistoricalOwnerCount(freshLot), 2);
        _assertComplete(oldLot);
        _assertComplete(freshLot);
    }

    function test_ZeroDebitAndFundingDoNotChangeRegistryOrOldPrefix() public {
        (bool applied, uint256 zeroLot) = authority.debit(ledger, "zero", 0, false);
        assertTrue(applied);
        assertEq(zeroLot, 0);
        assertEq(ledger.historicalOwnerCount(), 0);
        _change("a", A, 60, 60);
        (, uint256 lot) = authority.debit(ledger, "loss", 10, false);
        authority.fundSource(ledger, "repayment", "loss", 10);
        _change("b", B, 40, 100);
        (applied, zeroLot) = authority.debit(ledger, "zero", 0, false);
        assertFalse(applied);
        assertEq(zeroLot, 0);
        assertEq(ledger.historicalOwnerCount(), 2);
        assertEq(ledger.lotHistoricalOwnerCount(lot), 1);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 10);
        _assertComplete(lot);
    }

    function test_UnknownLotAndOwnerIndexRejectClearly() public {
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidHistoricalOwnerIndex.selector, 0, 0));
        ledger.historicalOwnerAt(0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 0));
        ledger.lotHistoricalOwnerCount(0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 1));
        ledger.lotHistoricalOwnerCount(1);
        _change("a", A, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidHistoricalOwnerIndex.selector, 1, 1));
        ledger.historicalOwnerAt(1);
    }

    function testFuzz_EveryLotPrefixExactlyCoversHistoricalShareDenominator(uint256 seed, uint8 stepsSeed) public {
        uint256 steps = bound(uint256(stepsSeed), 1, 16);
        uint256[] memory prefixes = new uint256[](steps + 1);
        for (uint256 i; i < steps; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address owner = address(uint160(0x1000 + seed % 8));
            uint256 oldShares = ledger.currentOwnerShares(owner);
            uint256 nextShares = (seed >> 8) % 101;
            if (nextShares == oldShares) nextShares = oldShares == 0 ? 1 : 0;
            uint256 nextTotal = ledger.currentTotalShares() - oldShares + nextShares;
            authority.change(ledger, bytes32(i + 1), owner, nextShares, nextTotal);
            if (nextTotal != 0) {
                (, uint256 lot) = authority.debit(ledger, bytes32(i + 1), 1 + (seed >> 16) % 100, (seed & 1) != 0);
                prefixes[lot] = ledger.lotHistoricalOwnerCount(lot);
            }
            assertLe(ledger.historicalOwnerCount(), 8);
            for (uint256 lot = 1; lot <= ledger.lotCount(); ++lot) {
                assertEq(ledger.lotHistoricalOwnerCount(lot), prefixes[lot]);
                _assertComplete(lot);
            }
        }
    }

    function _change(bytes32 key, address owner, uint256 shares, uint256 total) internal {
        (bool applied,) = authority.change(ledger, key, owner, shares, total);
        assertTrue(applied);
    }

    function _assertComplete(uint256 lot) internal view {
        uint256 prefix = ledger.lotHistoricalOwnerCount(lot);
        assertLe(prefix, ledger.historicalOwnerCount());
        uint256 sum;
        for (uint256 i; i < prefix; ++i) {
            address owner = ledger.historicalOwnerAt(i);
            assertTrue(owner != address(0));
            for (uint256 j; j < i; ++j) {
                assertTrue(ledger.historicalOwnerAt(j) != owner);
            }
            sum += ledger.ownerSharesAtLot(lot, owner);
        }
        assertEq(sum, ledger.recoveryLot(lot).totalSharesAtCheckpoint);
    }
}
