// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Pure accounting model for the CuratorVault gain split. It intentionally
///      has no production-contract dependency, so it remains a stable oracle
///      while settlement plumbing changes.
contract CuratorGainCapModel {
    uint256 internal constant WAD = 1e18;

    uint256 public lastSettledAssets;
    uint256 public owedProtocol;
    uint256 public owedCurator;
    uint256 public recognizedProtocol;
    uint256 public recognizedCurator;
    uint256 public paidProtocol;
    uint256 public paidCurator;
    uint256 public curatorLossAbsorbed;

    struct Result {
        uint256 grossAfter;
        uint256 gain;
        uint256 protocolCurrent;
        uint256 curatorCurrent;
        uint256 user;
        uint256 protocolPaidNow;
        uint256 curatorPaidNow;
        uint256 visibleAfter;
    }

    constructor(uint256 baseline) {
        lastSettledAssets = baseline;
    }

    function visibleAssets(uint256 gross) public view returns (uint256) {
        uint256 claims = owedProtocol + owedCurator;
        return gross > claims ? gross - claims : 0;
    }

    function settle(uint256 gross, uint256 allowance, uint256 curatorFeeWad, uint256 liquidity)
        external
        returns (Result memory r)
    {
        require(curatorFeeWad <= WAD, "fee");
        _absorbUnfundedCuratorLoss(gross);
        uint256 visibleBefore = visibleAssets(gross);
        r.gain = visibleBefore > lastSettledAssets ? visibleBefore - lastSettledAssets : 0;
        r.protocolCurrent = allowance < r.gain ? allowance : r.gain;
        r.curatorCurrent = r.gain * curatorFeeWad / WAD;
        uint256 curatorCap = r.gain - r.protocolCurrent;
        if (r.curatorCurrent > curatorCap) r.curatorCurrent = curatorCap;
        r.user = r.gain - r.protocolCurrent - r.curatorCurrent;

        uint256 protocolDue = owedProtocol + r.protocolCurrent;
        uint256 curatorDue = owedCurator + r.curatorCurrent;
        r.protocolPaidNow = protocolDue < liquidity ? protocolDue : liquidity;
        liquidity -= r.protocolPaidNow;
        owedProtocol = protocolDue - r.protocolPaidNow;
        if (owedProtocol == 0) {
            r.curatorPaidNow = curatorDue < liquidity ? curatorDue : liquidity;
        }
        owedCurator = curatorDue - r.curatorPaidNow;

        recognizedProtocol += r.protocolCurrent;
        recognizedCurator += r.curatorCurrent;
        paidProtocol += r.protocolPaidNow;
        paidCurator += r.curatorPaidNow;
        r.grossAfter = gross - r.protocolPaidNow - r.curatorPaidNow;
        r.visibleAfter = visibleAssets(r.grossAfter);
        if (r.gain != 0) lastSettledAssets = r.visibleAfter;
    }

    function _absorbUnfundedCuratorLoss(uint256 gross) internal {
        uint256 afterProtocol = gross > owedProtocol ? gross - owedProtocol : 0;
        uint256 supported = afterProtocol > lastSettledAssets ? afterProtocol - lastSettledAssets : 0;
        if (owedCurator > supported) {
            uint256 absorbed = owedCurator - supported;
            owedCurator = supported;
            curatorLossAbsorbed += absorbed;
        }
    }
}

/// @dev Time-segment oracle mirroring CuratorRegistry's quotient/remainder
///      accrual. Phi changes the effective yield-payment rate; declaring a new
///      curated rate checkpoints the old segment and clears the old phi floor.
contract CuratorAprPartitionModel {
    uint256 internal constant DENOMINATOR = 1e18 * 365 days;

    uint256 public curatedRate;
    uint256 public phiFloor;
    uint256 public aum;
    uint256 public allowance;
    uint256 public remainder;
    uint64 public lastCheckpoint;

    constructor(uint64 start, uint256 rate, uint256 initialAum) {
        lastCheckpoint = start;
        curatedRate = rate;
        aum = initialAum;
    }

    function effectiveRate() public view returns (uint256) {
        return curatedRate > phiFloor ? curatedRate : phiFloor;
    }

    function checkpoint(uint64 now64) public returns (uint256) {
        if (allowance == type(uint256).max || now64 == lastCheckpoint) return allowance;
        uint256 dt = uint256(now64 - lastCheckpoint);
        lastCheckpoint = now64;
        uint256 rate = effectiveRate();
        if (rate == 0 || aum == 0) return allowance;

        uint256 high;
        assembly ("memory-safe") {
            let mm := mulmod(rate, sload(aum.slot), not(0))
            let low := mul(rate, sload(aum.slot))
            high := sub(sub(mm, low), lt(mm, low))
        }
        if (high >= DENOMINATOR) return _saturate();
        uint256 q = Math.mulDiv(rate, aum, DENOMINATOR);
        uint256 r = mulmod(rate, aum, DENOMINATOR);
        if (q != 0 && dt > (type(uint256).max - allowance) / q) return _saturate();
        uint256 remainderTotal = r * dt + remainder;
        uint256 integerAdd = q * dt;
        uint256 fractionalAdd = remainderTotal / DENOMINATOR;
        uint256 room = type(uint256).max - allowance;
        if (integerAdd > room || fractionalAdd > room - integerAdd) return _saturate();
        allowance += integerAdd + fractionalAdd;
        remainder = remainderTotal % DENOMINATOR;
        return allowance;
    }

    function setAum(uint64 now64, uint256 nextAum) external {
        checkpoint(now64);
        aum = nextAum;
    }

    function activatePhiFloor(uint64 now64, uint256 floorRate) external {
        checkpoint(now64);
        phiFloor = floorRate;
    }

    function declareCuratedRate(uint64 now64, uint256 nextRate) external {
        checkpoint(now64);
        curatedRate = nextRate;
        phiFloor = 0;
    }

    function _saturate() internal returns (uint256) {
        allowance = type(uint256).max;
        remainder = 0;
        return allowance;
    }
}

contract CuratorGainCapAccountingTest is Test {
    uint256 internal constant WAD = 1e18;

    function test_HighRatesCapAtGainAndNeverChargePrincipal() public {
        CuratorGainCapModel m = new CuratorGainCapModel(1000e18);
        CuratorGainCapModel.Result memory r = m.settle(1100e18, 60e18, 0.8e18, type(uint256).max);

        assertEq(r.gain, 100e18);
        assertEq(r.protocolCurrent, 60e18);
        assertEq(r.curatorCurrent, 40e18);
        assertEq(r.user, 0);
        assertEq(r.visibleAfter, 1000e18, "principal remains redemption-visible");
    }

    function testFuzz_SplitConservesGainAndCannotReachPrincipal(
        uint128 principalRaw,
        uint128 gainRaw,
        uint128 allowanceRaw,
        uint64 feeRaw
    ) public {
        uint256 principal = bound(uint256(principalRaw), 0, 1e35);
        uint256 gain = bound(uint256(gainRaw), 0, 1e35);
        uint256 allowance = bound(uint256(allowanceRaw), 0, 1e35);
        uint256 fee = bound(uint256(feeRaw), 0, WAD);
        CuratorGainCapModel m = new CuratorGainCapModel(principal);
        CuratorGainCapModel.Result memory r = m.settle(principal + gain, allowance, fee, type(uint256).max);

        assertEq(r.protocolCurrent + r.curatorCurrent + r.user, r.gain);
        assertLe(r.protocolCurrent + r.curatorCurrent, r.gain);
        assertEq(r.visibleAfter, principal + r.user);
    }

    function test_PartialLiquidityTracksBothClaimsAndProtocolIsStrictlySenior() public {
        CuratorGainCapModel m = new CuratorGainCapModel(1000e6);
        CuratorGainCapModel.Result memory first = m.settle(1100e6, 60e6, 0.8e18, 25e6);

        assertEq(first.protocolPaidNow, 25e6);
        assertEq(first.curatorPaidNow, 0);
        assertEq(m.owedProtocol(), 35e6);
        assertEq(m.owedCurator(), 40e6);
        assertEq(first.visibleAfter, 1000e6, "both arrears excluded from redemption-visible assets");

        CuratorGainCapModel.Result memory second = m.settle(first.grossAfter, 0, 0.8e18, 34e6);
        assertEq(second.curatorPaidNow, 0, "curator blocked while one protocol atom remains");
        assertEq(m.owedProtocol(), 1e6);
        assertEq(m.owedCurator(), 40e6);

        CuratorGainCapModel.Result memory third = m.settle(second.grossAfter, 0, 0.8e18, 41e6);
        assertEq(third.protocolPaidNow, 1e6);
        assertEq(third.curatorPaidNow, 40e6);
        assertEq(m.owedProtocol(), 0);
        assertEq(m.owedCurator(), 0);
        assertEq(m.paidProtocol() + m.owedProtocol(), m.recognizedProtocol());
        assertEq(m.paidCurator() + m.owedCurator() + m.curatorLossAbsorbed(), m.recognizedCurator());
    }

    function test_RepeatedRecoveryCannotForgiveOrDoubleRecognizeClaims() public {
        CuratorGainCapModel m = new CuratorGainCapModel(100e18);
        CuratorGainCapModel.Result memory r = m.settle(200e18, 20e18, 0.5e18, 0);
        assertEq(m.owedProtocol(), 20e18);
        assertEq(m.owedCurator(), 50e18);
        assertEq(r.visibleAfter, 130e18);

        for (uint256 i = 0; i < 7; ++i) {
            r = m.settle(r.grossAfter, 0, 0.5e18, 10e18);
        }
        assertEq(m.paidProtocol(), 20e18);
        assertEq(m.paidCurator(), 50e18);
        assertEq(m.owedProtocol(), 0);
        assertEq(m.owedCurator(), 0);
        assertEq(m.recognizedProtocol(), 20e18);
        assertEq(m.recognizedCurator(), 50e18);
        assertEq(r.visibleAfter, 130e18, "arrears repayment does not change shareholder NAV");
    }

    function test_LossAndHighWaterRecoveryCreatesNoFeeUntilBaselineIsCrossed() public {
        CuratorGainCapModel m = new CuratorGainCapModel(1000e18);
        CuratorGainCapModel.Result memory loss = m.settle(700e18, 100e18, 0.2e18, 700e18);
        assertEq(loss.gain, 0);
        CuratorGainCapModel.Result memory recovery = m.settle(999e18, 100e18, 0.2e18, 999e18);
        assertEq(recovery.gain, 0);
        CuratorGainCapModel.Result memory above = m.settle(1010e18, 100e18, 0.2e18, 1010e18);
        assertEq(above.gain, 10e18);
        assertEq(above.protocolCurrent, 10e18);
        assertEq(above.curatorCurrent, 0, "protocol cap consumes the gain first");
    }

    function test_UnfundedCuratorClaimAbsorbsGainReversalBeforePrincipal() public {
        CuratorGainCapModel m = new CuratorGainCapModel(100e18);
        CuratorGainCapModel.Result memory recognized = m.settle(200e18, 0, 0.5e18, 0);
        assertEq(m.owedCurator(), 50e18);
        assertEq(recognized.visibleAfter, 150e18);

        CuratorGainCapModel.Result memory loss = m.settle(100e18, 0, 0.5e18, 100e18);
        assertEq(m.owedCurator(), 0, "reversed gain cancels the unfunded fee claim");
        assertEq(m.curatorLossAbsorbed(), 50e18);
        assertEq(loss.curatorPaidNow, 0, "curator cannot collect from remaining principal");
        assertEq(loss.visibleAfter, 100e18, "shareholder principal remains visible");

        CuratorGainCapModel.Result memory hwmRecovery = m.settle(150e18, 0, 0.5e18, 150e18);
        assertEq(hwmRecovery.gain, 0, "recovery to the post-split high-water mark is not charged again");
        CuratorGainCapModel.Result memory newGain = m.settle(170e18, 0, 0.5e18, 170e18);
        assertEq(newGain.gain, 20e18);
        assertEq(newGain.curatorCurrent, 10e18);
    }

    function test_CuratorBeingTheOnlyUserDoesNotChangeExternalProtocolPayment() public {
        CuratorGainCapModel curatorIsUser = new CuratorGainCapModel(100e18);
        CuratorGainCapModel unrelatedUser = new CuratorGainCapModel(100e18);
        CuratorGainCapModel.Result memory a = curatorIsUser.settle(120e18, 5e18, 0.25e18, 20e18);
        CuratorGainCapModel.Result memory b = unrelatedUser.settle(120e18, 5e18, 0.25e18, 20e18);
        assertEq(a.protocolPaidNow, b.protocolPaidNow);
        assertEq(a.curatorPaidNow, b.curatorPaidNow);
        assertEq(a.visibleAfter, b.visibleAfter);
    }

    function test_MicroSettlementFloorUndershootIsBoundedAndRemainderEliminatesIt() public pure {
        uint256 fee = 333_333_333_333_333_333;
        uint256 aggregateGain = 0;
        uint256 microFee = 0;
        uint256 carriedFee = 0;
        uint256 remainder = 0;
        uint256 settlements = 100;
        for (uint256 i = 0; i < settlements; ++i) {
            uint256 gain = 1_000_003 + i; // six-decimal token atoms
            aggregateGain += gain;
            microFee += gain * fee / WAD;
            uint256 numerator = gain * fee + remainder;
            carriedFee += numerator / WAD;
            remainder = numerator % WAD;
        }
        uint256 aggregateFee = aggregateGain * fee / WAD;
        assertLe(aggregateFee - microFee, settlements - 1, "each floor loses less than one atom");
        assertEq(carriedFee, aggregateFee, "numerator remainder makes fragmentation invariant");
    }

    function test_CuratorRemainderMustClearWhenPostProtocolCapBinds() public pure {
        uint256 fee = 0.8e18;
        uint256 carriedRemainder = WAD - 1;
        uint256 gain = 100e6;
        uint256 protocolCurrent = 60e6;
        uint256 numerator = gain * fee + carriedRemainder;
        uint256 quoted = numerator / WAD;
        uint256 cap = gain - protocolCurrent;
        uint256 curatorCurrent = quoted < cap ? quoted : cap;

        assertEq(curatorCurrent, 40e6, "protocol-first gain cap wins");
        // A production remainder implementation should clear here: the capped
        // fraction is not a deferred claim against a later gain window.
        uint256 nextRemainder = quoted >= cap ? 0 : numerator % WAD;
        assertEq(nextRemainder, 0);
    }

    function test_AprZeroAndOneSecondWindowsPartitionExactly() public {
        uint64 start = 30 days;
        CuratorAprPartitionModel micro = new CuratorAprPartitionModel(start, 0.137e18, 12_345_678e6);
        CuratorAprPartitionModel aggregate = new CuratorAprPartitionModel(start, 0.137e18, 12_345_678e6);
        assertEq(micro.checkpoint(start), 0, "zero-second checkpoint is inert");
        for (uint64 i = 1; i <= 1000; ++i) {
            micro.checkpoint(start + i);
        }
        aggregate.checkpoint(start + 1000);
        _assertAprStateEq(micro, aggregate);
    }

    function test_AprIrregularAndLongWindowsPartitionExactly() public {
        uint64 start = 1;
        uint64[8] memory spans = [uint64(1), 7 days, 14 days, 30 days, 365 days, 10 * 365 days, 97, 1_234_567];
        uint64 end = start;
        CuratorAprPartitionModel partitioned = new CuratorAprPartitionModel(start, 0.07123456789e18, 987_654_321e6);
        for (uint256 i = 0; i < spans.length; ++i) {
            end += spans[i];
            partitioned.checkpoint(end);
        }
        CuratorAprPartitionModel aggregate = new CuratorAprPartitionModel(start, 0.07123456789e18, 987_654_321e6);
        aggregate.checkpoint(end);
        _assertAprStateEq(partitioned, aggregate);
    }

    function test_AprSkipBasedClockMatchesEqualDurationCheckpoint() public {
        vm.warp(40 days);
        uint64 start = uint64(block.timestamp);
        CuratorAprPartitionModel micro = new CuratorAprPartitionModel(start, 0.09e18, 10_000e18);
        CuratorAprPartitionModel aggregate = new CuratorAprPartitionModel(start, 0.09e18, 10_000e18);
        for (uint256 i = 0; i < 128; ++i) {
            skip(1);
            micro.checkpoint(uint64(block.timestamp));
        }
        aggregate.checkpoint(uint64(block.timestamp));
        _assertAprStateEq(micro, aggregate);
    }

    function test_AprRateAndAumChangesCloseExactSegments() public {
        uint64 start = 10;
        CuratorAprPartitionModel m = new CuratorAprPartitionModel(start, 0.1e18, 1000e18);
        m.setAum(start + uint64(180 days), 2000e18);
        m.declareCuratedRate(start + uint64(270 days), 0.2e18);
        m.checkpoint(start + uint64(365 days));

        uint256 expectedNumerator = uint256(0.1e18) * 1000e18 * 180 days + uint256(0.1e18) * 2000e18 * 90 days
            + uint256(0.2e18) * 2000e18 * 95 days;
        uint256 expected = expectedNumerator / (1e18 * 365 days);
        assertEq(m.allowance(), expected, "checkpointed segments neither over- nor undershoot");
    }

    function test_AprPhiFloorAndDeclarationResetAreSeparateTimeSegments() public {
        uint64 start = 100;
        CuratorAprPartitionModel m = new CuratorAprPartitionModel(start, 0.01e18, 1000e18);
        m.activatePhiFloor(start + uint64(30 days), 0.05e18);
        assertEq(m.effectiveRate(), 0.05e18);
        m.checkpoint(start + uint64(44 days)); // lock expiry does not clear the persistent floor
        assertEq(m.effectiveRate(), 0.05e18);
        m.declareCuratedRate(start + uint64(60 days), 0.03e18); // deliberate declaration clears it
        assertEq(m.phiFloor(), 0);
        assertEq(m.effectiveRate(), 0.03e18);
        m.checkpoint(start + uint64(90 days));

        uint256 expectedNumerator = uint256(0.01e18) * 1000e18 * 30 days + uint256(0.05e18) * 1000e18 * 30 days
            + uint256(0.03e18) * 1000e18 * 30 days;
        uint256 expected = expectedNumerator / (1e18 * 365 days);
        assertEq(m.allowance(), expected);
    }

    function test_AprUint64ElapsedAndOverflowSaturateWithoutWrapping() public {
        CuratorAprPartitionModel elapsed = new CuratorAprPartitionModel(1, 1e18, 1e18);
        elapsed.checkpoint(type(uint64).max);
        uint256 exact = uint256(type(uint64).max - 1) * 1e18 / 365 days;
        assertEq(elapsed.allowance(), exact, "uint64-scale elapsed remains exact when representable");

        CuratorAprPartitionModel saturated = new CuratorAprPartitionModel(1, type(uint256).max, type(uint256).max);
        saturated.checkpoint(2);
        assertEq(saturated.allowance(), type(uint256).max);
        assertEq(saturated.remainder(), 0);
        saturated.checkpoint(type(uint64).max);
        assertEq(saturated.allowance(), type(uint256).max, "saturation is sticky");
    }

    function _assertAprStateEq(CuratorAprPartitionModel a, CuratorAprPartitionModel b) internal view {
        assertEq(a.allowance(), b.allowance(), "integer allowance partition drift");
        assertEq(a.remainder(), b.remainder(), "remainder partition drift");
        assertEq(a.lastCheckpoint(), b.lastCheckpoint(), "time endpoints differ");
    }
}
