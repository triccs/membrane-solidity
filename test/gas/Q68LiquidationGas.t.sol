// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Q68E2EFixture} from "./Q68Fixture.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";

/// @title  Q68 — gas of one liquidation call, end to end, with the work cap.
/// @notice Real Cdp -> LiquidationEngine -> LiqQueue -> escrow / registry ->
///         Transmuter. Every adversarial fill must keep ONE call under
///         8,000,000 gas (half the EIP-7825 per-transaction cap) and the
///         liquidation must still complete over several calls.
///         Reported numbers come from `forge test --isolate`; without it the
///         fixture cools every organ before the measured call.
contract Q68LiquidationGasTest is Q68E2EFixture {
    uint256 internal constant LINE = 8_000_000;

    /// The built grid: 10 bp steps below 1 %, then 1 % steps. 30 % is slot 39.
    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
    }

    /// 1,144k ATOM, 772.2k CDT debt, price 0.93: the repay target is ~179.9k CDT.
    function _pos() internal returns (uint256) {
        return _openUnderwater(1_144_000e18, 772_200e18, 93e16);
    }

    /// Run the liquidation to its end. `exact` = the queue's depth is at a low
    /// premium, so the position must heal with the as-built repay (179,920 CDT).
    /// With depth only at a high premium (H6) the premium takes collateral the
    /// target did not plan for and later calls repay more: only a floor holds.
    function _run(string memory name, uint256 maxCalls, bool exact) internal returns (uint256 calls, uint256 maxGas) {
        uint256 pid = _pos();
        uint256 repaid;
        (calls, maxGas, repaid,) = _liqToEnd(pid, maxCalls);
        _log(name, maxGas, calls);
        _log(string.concat(name, "_repaid"), repaid / 1e18, 0);
        assertLe(maxGas, LINE, "one call over the 8M line");
        assertFalse(engine.hasArmedTimer(ALICE, pid), "liquidation did not finish");
        if (exact) {
            // Finished means solvent: a further call must not liquidate.
            vm.prank(LIQ);
            vm.expectRevert();
            cdp.liquidate(pid, ALICE);
            // Within 1 % of the as-built single-call repay (179,920 CDT).
            assertApproxEqRel(repaid, 179_920e18, 1e16, "total repay drifted");
        } else {
            assertGe(repaid, 179_000e18, "repaid less than the as-built target");
        }
    }

    function _run(string memory name, uint256 maxCalls) internal returns (uint256 calls, uint256 maxGas) {
        return _run(name, maxCalls, true);
    }

    /// Typical liquidations finish in one call and cost no more than as built
    /// (ef15d94, `--isolate`: S1 2,072,663 gas, S0 1,347,955 gas).
    function test_gas_S1_oneCall() public {
        _deployAll();
        _setupS1();
        (uint256 calls, uint256 g) = _run("S1", 1);
        assertEq(calls, 1);
        assertLe(g, 2_072_663, "S1 costs more than as built");
    }

    function test_gas_S0_oneCall() public {
        _deployAll();
        _escrowBid(_slot(300), 900_000e18);
        (uint256 calls, uint256 g) = _run("S0", 1);
        assertEq(calls, 1);
        assertLe(g, 1_347_955, "S0 costs more than as built");
    }

    function test_gas_W2_topSlot() public {
        _deployAll();
        _escrowBid(_maxSlot(), 900_000e18);
        _run("W2", 20, false);
    }

    /// R55: every slot holds one escrowed bid, one VIRT leg, one PHY leg.
    function test_gas_R55_multiCall() public {
        _deployAll();
        _setupR55();
        _run("R55", 80, false);
    }

    /// W3: the lowest slot at the leg caps, every principal with 8 legs.
    function test_gas_W3_legCaps() public {
        _deployAll();
        for (uint256 j = 0; j < 32; ++j) {
            _virtLeg(0, MIN_BID, 8);
            _phyLeg(0, MIN_BID, 8);
        }
        _escrowBid(_maxSlot(), 900_000e18);
        _run("W3", 80, false);
    }

    /// W4: 300 dust bids in the lowest slot.
    function test_gas_W4_dustBids() public {
        _deployAll();
        for (uint256 j = 0; j < 300; ++j) _escrowBid(0, MIN_BID);
        _escrowBid(_maxSlot(), 900_000e18);
        _run("W4", 80, false);
    }

    /// W5: a waiting-bid flood. The threshold is lowered so bids wait.
    function test_gas_W5_waitingFlood() public {
        _deployAll();
        vm.prank(OWNER);
        queue.updateQueue(ATOM, false, 0, true, 10e18);
        for (uint256 p = 0; p < 3; ++p) {
            for (uint256 j = 0; j < 100; ++j) _escrowBid(p, MIN_BID);
        }
        vm.prank(OWNER);
        queue.updateQueue(ATOM, false, 0, true, 1e24);
        _escrowBid(_maxSlot(), 900_000e18);
        _run("W5", 80, false);
    }

    /// W6: R55 and a waiting-bid flood together. Each call promotes waiting
    /// bids on top of a full work budget.
    function test_gas_W6_R55PlusWaiting() public {
        _deployAll();
        vm.prank(OWNER);
        queue.updateQueue(ATOM, false, 0, true, 10e18);
        for (uint256 j = 0; j < 40; ++j) _escrowBid(0, MIN_BID);
        vm.prank(OWNER);
        queue.updateQueue(ATOM, false, 0, true, 1e24);
        _setupR55();
        _run("W6", 80, false);
    }

    // ------------------------------------------------------------------ the caller fee over a capped sequence

    function _feeRun(bool dust) internal returns (uint256 calls, uint256 repaid, uint256 fee) {
        _deployAll();
        vm.fee(1 gwei); // gas stipend = 20 CDT x 1 gwei / 5 gwei = 4 CDT per call
        if (dust) {
            // 13 slots x (escrowed + VIRT + PHY) at the minimum bid: more than one call's budget.
            for (uint256 p = 0; p < 13; ++p) {
                _escrowBid(p, MIN_BID);
                _virtLeg(p, MIN_BID, 1);
                _phyLeg(p, MIN_BID, 1);
            }
        }
        _escrowBid(_slot(300), 900_000e18);
        uint256 pid = _pos();
        (calls,, repaid, fee) = _liqToEnd(pid, 20);
        assertFalse(engine.hasArmedTimer(ALICE, pid));
    }

    /// The Dutch ramp fee is charged once on each repaid CDT. A capped sequence
    /// may cost the borrower at most one extra gas stipend per forced call
    /// (prereg B4: single-call fee + 1.25 x forced calls x stipend).
    /// Attacker direction: a caller who forces extra calls wants the ramp fee
    /// paid again on the same debt.
    function test_fee_rampNotChargedTwiceOverACappedSequence() public {
        uint256 snap = vm.snapshotState();
        (uint256 calls0, uint256 repaid0, uint256 fee0) = _feeRun(false);
        vm.revertToState(snap);
        (uint256 calls1, uint256 repaid1, uint256 fee1) = _feeRun(true);
        assertEq(calls0, 1, "no dust: one call");
        assertGt(calls1, 1, "dust: the sequence is capped at least once");
        uint256 stipendAtom = uint256(4e18) * 1e18 / 93e16; // 4 CDT of ATOM at 0.93
        _log("fee_single", fee0 / 1e15, repaid0 / 1e18);
        _log("fee_sequence", fee1 / 1e15, repaid1 / 1e18);
        _log("fee_calls", calls1, stipendAtom / 1e15);
        assertLe(fee1, fee0 + (calls1 - calls0) * stipendAtom * 125 / 100, "the capped sequence paid the ramp twice");
        assertApproxEqRel(repaid1, repaid0, 2e16, "the capped sequence repaid a different amount");
    }
}
