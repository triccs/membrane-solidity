// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";

contract LenderYieldLedgerTest is Test {
    SacrificeLedger internal ledger;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant EVE = address(0xE0E);
    bytes32 internal constant ASSET = bytes32("USDC");
    bytes32 internal constant OTHER_ASSET = bytes32("USDT");

    uint256 internal constant SCALE = 1e36;

    function setUp() public {
        ledger = new SacrificeLedger();
        ledger.initialize(address(this), address(1));
    }

    function _set(address user, bytes32 asset, bool junior, uint256 shares) internal {
        ledger.onVtSet(user, asset, junior, shares);
    }

    function _claim(address user, bytes32 asset, bool junior)
        internal
        view
        returns (uint256 nativeClaim, uint256 remainder)
    {
        (nativeClaim, remainder,,,,) = ledger.paidLenderYieldOf(user, asset, junior);
    }

    function test_auth_paidYieldHooksAreTransmuterOnly() public {
        vm.startPrank(EVE);
        vm.expectRevert(abi.encodeWithSelector(SacrificeLedger.NotTransmuter.selector, EVE));
        ledger.recordPaidLenderYield(ASSET, false, 1);
        vm.expectRevert(abi.encodeWithSelector(SacrificeLedger.NotTransmuter.selector, EVE));
        ledger.consumePaidLenderYield(ALICE, ASSET, false, 0);
        vm.stopPrank();
    }

    function test_newLenderStartsAtCurrentIndexAndExcludesHistory() public {
        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 10);
        _set(BOB, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 20);

        (uint256 alice,) = _claim(ALICE, ASSET, false);
        (uint256 bob,) = _claim(BOB, ASSET, false);
        assertEq(alice, 20);
        assertEq(bob, 10);
    }

    function test_fullExitCrystallizesAndRetainsClaim() public {
        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 10);
        ledger.onExit(ALICE, ASSET, false, 100, 100, 100);
        (uint256 vt,,,) = ledger.userLedger(ALICE, ASSET, false);
        assertEq(vt, 0);

        ledger.recordPaidLenderYield(ASSET, false, 7);
        (uint256 claim,) = _claim(ALICE, ASSET, false);
        assertEq(claim, 10, "zero-supply history cannot follow the exiter");
    }

    function test_transferLeavesPastWithSenderAndFutureFollowsShares() public {
        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 10);
        ledger.onTransfer(ALICE, BOB, ASSET, false, 40);
        ledger.recordPaidLenderYield(ASSET, false, 10);

        (uint256 alice,) = _claim(ALICE, ASSET, false);
        (uint256 bob,) = _claim(BOB, ASSET, false);
        assertEq(alice, 16);
        assertEq(bob, 4);
    }

    function test_partialAndFullDrawBurnsRetainPaidYieldOwnership() public {
        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 10);

        (bool ok, uint256 burned,,,) = ledger.onDrawShares(ALICE, ASSET, false, 25, 100, 100);
        assertTrue(ok);
        assertEq(burned, 25);
        (uint256 vt,,,) = ledger.userLedger(ALICE, ASSET, false);
        assertEq(vt, 75);

        ledger.recordPaidLenderYield(ASSET, false, 10);
        (ok, burned,,,) = ledger.onDrawShares(ALICE, ASSET, false, 75, 75, 75);
        assertTrue(ok);
        assertEq(burned, 75);
        (vt,,,) = ledger.userLedger(ALICE, ASSET, false);
        assertEq(vt, 0);

        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        uint256 expectedScaled = 10 * SCALE + (10 * SCALE / 75) * 75;
        assertEq(claim, expectedScaled / SCALE);
        assertEq(remainder, expectedScaled % SCALE);
    }

    function test_reentryDoesNotReviveConsumedOrZeroSupplyHistory() public {
        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 10);
        ledger.onExit(ALICE, ASSET, false, 100, 100, 100);
        ledger.consumePaidLenderYield(ALICE, ASSET, false, 10);
        ledger.recordPaidLenderYield(ASSET, false, 7);

        _set(ALICE, ASSET, false, 100);
        ledger.recordPaidLenderYield(ASSET, false, 5);
        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 5);
        assertEq(remainder, 0);
    }

    function test_assetAndJuniorSeniorIsolation() public {
        _set(ALICE, ASSET, false, 10);
        _set(ALICE, ASSET, true, 10);
        _set(ALICE, OTHER_ASSET, false, 10);

        ledger.recordPaidLenderYield(ASSET, false, 3);
        ledger.recordPaidLenderYield(ASSET, true, 5);
        ledger.recordPaidLenderYield(OTHER_ASSET, false, 7);

        (uint256 senior,) = _claim(ALICE, ASSET, false);
        (uint256 junior,) = _claim(ALICE, ASSET, true);
        (uint256 other,) = _claim(ALICE, OTHER_ASSET, false);
        assertEq(senior, 3);
        assertEq(junior, 5);
        assertEq(other, 7);
    }

    function test_zeroSupplyAndDivisionResidueStayUnallocated() public {
        ledger.recordPaidLenderYield(ASSET, false, 3);
        _set(ALICE, ASSET, false, 3);
        ledger.recordPaidLenderYield(ASSET, false, 1);

        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 0);
        assertEq(remainder, SCALE - (SCALE % 3));

        (
            uint256 nativeIn,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            bool conserved
        ) = ledger.paidLenderYieldConservation(ASSET, false);
        assertEq(nativeIn, 4);
        assertEq(indexedNative, 0);
        assertEq(indexedFraction, SCALE - (SCALE % 3));
        assertEq(unallocatedNative, 3);
        assertEq(unallocatedFraction, SCALE % 3);
        assertTrue(conserved);
    }

    function test_fractionalUserRemainderCarriesAcrossRepeatedDistributions() public {
        _set(ALICE, ASSET, false, 1);
        _set(BOB, ASSET, false, 6);
        uint256 perRound = SCALE / 7;

        for (uint256 i; i < 7; ++i) {
            ledger.recordPaidLenderYield(ASSET, false, 1);
        }
        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 0);
        assertEq(remainder, SCALE - 1);

        ledger.recordPaidLenderYield(ASSET, false, 1);
        (claim, remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 1);
        assertEq(remainder, perRound - 1);

        ledger.consumePaidLenderYield(ALICE, ASSET, false, 1);
        (claim, remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 0);
        assertEq(remainder, perRound - 1, "whole-native consumption preserves fractional ownership");
    }

    function test_overConsumptionRevertsWithoutDebitingClaimOrRemainder() public {
        _set(ALICE, ASSET, false, 3);
        ledger.recordPaidLenderYield(ASSET, false, 10);
        (, uint256 remainderBefore) = _claim(ALICE, ASSET, false);

        vm.expectRevert(abi.encodeWithSelector(SacrificeLedger.PaidYieldOverConsumption.selector, 10, 9));
        ledger.consumePaidLenderYield(ALICE, ASSET, false, 10);

        (uint256 claimAfter, uint256 remainderAfter) = _claim(ALICE, ASSET, false);
        assertEq(claimAfter, 9);
        assertEq(remainderAfter, remainderBefore);
    }

    function test_fullWipeDoesNotEraseMaterializedClaimOrFractionalRemainder() public {
        _set(ALICE, ASSET, false, 1);
        _set(BOB, ASSET, false, 2);
        ledger.recordPaidLenderYield(ASSET, false, 1);
        ledger.consumePaidLenderYield(ALICE, ASSET, false, 0);
        (, uint256 remainderBefore) = _claim(ALICE, ASSET, false);

        ledger.onLoss(ASSET, false, 100, 100);
        (uint256 claimAfter, uint256 remainderAfter) = _claim(ALICE, ASSET, false);
        assertEq(claimAfter, 0);
        assertEq(remainderAfter, remainderBefore);
    }

    function test_pendingAccrualSurvivesFullWipeAndStaleEpochTouch() public {
        _set(ALICE, ASSET, false, 1);
        _set(BOB, ASSET, false, 2);
        ledger.recordPaidLenderYield(ASSET, false, 1);
        (uint256 beforeClaim, uint256 beforeRemainder) = _claim(ALICE, ASSET, false);

        ledger.onLoss(ASSET, false, 100, 100);
        ledger.onTouch(ALICE, ASSET, false);
        ledger.consumePaidLenderYield(ALICE, ASSET, false, 0);

        (uint256 afterClaim, uint256 afterRemainder) = _claim(ALICE, ASSET, false);
        assertEq(afterClaim, beforeClaim);
        assertEq(afterRemainder, beforeRemainder);
    }

    function test_maxNativeRangeHasNoScaledLifetimeCapAndOverflowRollsBack() public {
        // Seven does not divide 1e36. The first allocation therefore leaves
        // one scaled atom unallocated, and the follow-up one-atom allocation
        // can advance both split accumulators before totalInputNative itself
        // overflows. The revert proves those earlier writes roll back too.
        _set(ALICE, ASSET, false, 7);
        ledger.recordPaidLenderYield(ASSET, false, type(uint256).max);
        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, type(uint256).max - 1);
        assertEq(remainder, SCALE - 1);
        (uint256 indexWholeBefore, uint256 indexFractionBefore) = ledger.paidLenderYieldIndex(ASSET, false);

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordPaidLenderYield(ASSET, false, 1);

        (uint256 inputNative, uint256 indexedNative, uint256 indexedFraction,,, bool conserved) =
            ledger.paidLenderYieldConservation(ASSET, false);
        assertEq(inputNative, type(uint256).max);
        assertEq(indexedNative, type(uint256).max - 1);
        assertEq(indexedFraction, SCALE - 1);
        assertTrue(conserved);
        (uint256 indexWholeAfter, uint256 indexFractionAfter) = ledger.paidLenderYieldIndex(ASSET, false);
        assertEq(indexWholeAfter, indexWholeBefore);
        assertEq(indexFractionAfter, indexFractionBefore);
        (claim, remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, type(uint256).max - 1);
        assertEq(remainder, SCALE - 1);

        SacrificeLedger wide = new SacrificeLedger();
        wide.initialize(address(this), address(1));
        wide.onVtSet(ALICE, ASSET, false, type(uint256).max);
        wide.recordPaidLenderYield(ASSET, false, type(uint256).max - 1);
        (inputNative, indexedNative, indexedFraction,,, conserved) = wide.paidLenderYieldConservation(ASSET, false);
        assertEq(inputNative, type(uint256).max - 1);
        assertGt(indexedNative, 0, "full-width fractional multiplication completed");
        assertLt(indexedFraction, SCALE);
        assertTrue(conserved);
    }

    function test_ordinaryYieldMathDoesNotEnterPaidYieldIndex() public {
        _set(ALICE, ASSET, false, 100);
        ledger.onYield(ASSET, false, 25, 100);
        (uint256 claim, uint256 remainder) = _claim(ALICE, ASSET, false);
        assertEq(claim, 0);
        assertEq(remainder, 0);
        (uint256 indexWhole, uint256 indexFraction) = ledger.paidLenderYieldIndex(ASSET, false);
        assertEq(indexWhole, 0);
        assertEq(indexFraction, 0);
    }

    function testFuzz_scaledConservation(uint256 amount, uint256 supply) public {
        amount = bound(amount, 1, 1e30);
        supply = bound(supply, 1, 1e36);
        _set(ALICE, ASSET, false, supply);
        ledger.recordPaidLenderYield(ASSET, false, amount);

        (
            uint256 inputNative,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            bool conserved
        ) = ledger.paidLenderYieldConservation(ASSET, false);
        uint256 deltaFraction = (amount % supply) * SCALE / supply;
        uint256 expectedIndexedNative = amount - (amount % supply) + deltaFraction * supply / SCALE;
        uint256 expectedIndexedFraction = (deltaFraction * supply) % SCALE;
        assertEq(inputNative, amount);
        assertEq(indexedNative, expectedIndexedNative);
        assertEq(indexedFraction, expectedIndexedFraction);
        if (expectedIndexedFraction == 0) {
            assertEq(unallocatedNative, amount - expectedIndexedNative);
            assertEq(unallocatedFraction, 0);
        } else {
            assertEq(unallocatedNative, amount - expectedIndexedNative - 1);
            assertEq(unallocatedFraction, SCALE - expectedIndexedFraction);
        }
        assertTrue(conserved);
    }

    function testFuzz_multiUserLifecycleConservation(
        uint256 aliceShares,
        uint256 bobShares,
        uint256 reentryShares,
        uint256 firstPaid,
        uint256 secondPaid,
        uint256 thirdPaid,
        uint256 fourthPaid
    ) public {
        aliceShares = bound(aliceShares, 1, 1e12);
        bobShares = bound(bobShares, 1, 1e12);
        reentryShares = bound(reentryShares, 1, 1e12);
        firstPaid = bound(firstPaid, 0, 1e18);
        secondPaid = bound(secondPaid, 0, 1e18);
        thirdPaid = bound(thirdPaid, 0, 1e18);
        fourthPaid = bound(fourthPaid, 0, 1e18);

        _set(ALICE, ASSET, false, aliceShares);
        _set(BOB, ASSET, false, bobShares);
        ledger.recordPaidLenderYield(ASSET, false, firstPaid);

        uint256 moved = (aliceShares + 1) / 2;
        ledger.onTransfer(ALICE, EVE, ASSET, false, moved);
        ledger.recordPaidLenderYield(ASSET, false, secondPaid);

        uint256 bobExit = (bobShares + 1) / 2;
        uint256 supply = aliceShares + bobShares;
        ledger.onExit(BOB, ASSET, false, bobExit, supply, supply);
        ledger.recordPaidLenderYield(ASSET, false, thirdPaid);

        _set(BOB, ASSET, false, bobShares - bobExit + reentryShares);
        ledger.recordPaidLenderYield(ASSET, false, fourthPaid);

        ledger.consumePaidLenderYield(ALICE, ASSET, false, 0);
        ledger.consumePaidLenderYield(BOB, ASSET, false, 0);
        ledger.consumePaidLenderYield(EVE, ASSET, false, 0);
        (uint256 aliceClaim,) = _claim(ALICE, ASSET, false);
        uint256 consumed = aliceClaim / 2;
        ledger.consumePaidLenderYield(ALICE, ASSET, false, consumed);

        uint256 aliceRemainder;
        (aliceClaim, aliceRemainder) = _claim(ALICE, ASSET, false);
        (uint256 bobClaim, uint256 bobRemainder) = _claim(BOB, ASSET, false);
        (uint256 eveClaim, uint256 eveRemainder) = _claim(EVE, ASSET, false);
        (uint256 inputNative,,, uint256 unallocatedNative, uint256 unallocatedFraction, bool conserved) =
            ledger.paidLenderYieldConservation(ASSET, false);

        uint256 fractionSum = aliceRemainder + bobRemainder + eveRemainder + unallocatedFraction;
        uint256 ownedNative = aliceClaim + bobClaim + eveClaim + consumed + unallocatedNative;
        ownedNative += fractionSum / SCALE;
        assertEq(fractionSum % SCALE, 0);
        assertEq(ownedNative, inputNative);
        assertTrue(conserved);
    }
}
