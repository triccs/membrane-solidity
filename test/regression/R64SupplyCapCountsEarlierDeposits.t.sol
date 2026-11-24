// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Cdp} from "../../contracts/Cdp.sol";
import {DiscoCapVoting} from "../../contracts/DiscoCapVoting.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {AutonomousCollateralWiringFixture} from "../AutonomousCollateralWiring.t.sol";

/// @title  R64_SupplyCapCountsEarlierDeposits
/// @notice INSTANCE REGRESSION for board defect R64 (Q80, 2026-11-13).
///
///         An asset onboarded after launch has no supply-cap entry until the
///         first Disco cap vote lands (owner, 2026-11-15: "no minimum cap; the
///         first vote sets it"). `Cdp._writeSupplyCap` created that entry with
///         `current = 0` and `debt_total = 0`. Every deposit and every borrow
///         made before the vote was then missing from the count for ever, so
///         the voted cap admitted `cap + (deposits before the vote)`.
///
///         The fix: a NEW entry starts from the two ledgers the Cdp keeps for
///         every asset whether or not a cap exists —
///         `collateralRateAssurance[denom]` and
///         `totalBorrowedAgainstAsset[denom]`. Each is written at the same
///         sites, with the same amounts, as `current` and `debt_total`.
///
///         Real Cdp, Collateral, LtvDisco, Transmuter and DiscoCapVoting. The
///         cap arrives through the real vote (`castVote` then `applyCap`), not
///         a prank as the voter.
contract R64SupplyCapCountsEarlierDepositsTest is AutonomousCollateralWiringFixture {
    DiscoCapVoting internal capVoting;
    address internal constant STAKER = address(0x57A4E);
    address internal constant BOB = address(0xB0B2);

    function setUp() public override {
        _deployRealSystem();

        // The production cap writer, wired before the owner renounces
        // (`DeployFullSystem._wireCapVoting`).
        capVoting = new DiscoCapVoting(address(disco), address(cdp));
        vm.prank(OWNER);
        cdp.setSupplyCapVoter(address(capVoting));
        // R136: the LtvDisco reports deposit changes to the vote.
        vm.prank(OWNER);
        disco.setCapVoteHook(address(capVoting));

        // The rest is `AutonomousCollateralWiringFixture.setUp`.
        newAsset = new MembraneToken("New Asset", "NEW", OWNER);
        newDenom = bytes32(uint256(uint160(address(newAsset))));
        oracle.setPrice(newDenom, 1e18);
        vm.startPrank(OWNER);
        newAsset.grantRole(newAsset.MINTER_ROLE(), OWNER);
        newAsset.mint(ALICE, 1000e18);
        newAsset.mint(BOB, 1000e18);
        cdp.renounceOwnership();
        liqQueue.renounceOwnership();
        engine.renounceOwnership();
        vm.stopPrank();
        vm.prank(ALICE);
        newAsset.approve(address(cdp), type(uint256).max);
        vm.prank(BOB);
        newAsset.approve(address(cdp), type(uint256).max);
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(newDenom);
    }

    /// @dev N10 direction: a depositor wants `current` to read LOW, so more
    ///      collateral than the stakers voted for can enter. A count that
    ///      read HIGH would block deposits the vote allows. Both are pinned:
    ///      `current` must EQUAL the collateral the Cdp holds.
    function test_R64_FirstVotedCap_CountsDepositsAndDebtMadeBeforeIt() public {
        assertEq(cdp.supplyCapIndex(newDenom), 0, "no cap entry at onboarding");

        // Before any vote: Alice deposits 100 and borrows 10.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));
        _seedJuniorTranche(newDenom, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, newDenom, 10e18);
        assertEq(newAsset.balanceOf(address(cdp)), 100e18, "the Cdp holds 100");

        // A Disco staker of the asset votes a cap of 150 (absolute, 18 dec).
        vm.prank(OWNER);
        mbrn.mint(STAKER, 1000e18);
        vm.startPrank(STAKER);
        mbrn.approve(address(disco), type(uint256).max);
        disco.submitDeposit(newDenom, 20, 1000e18, STAKER, address(0));
        vm.stopPrank();
        skip(14 days + 1); // the vote needs a 14-day-old deposit
        vm.prank(STAKER);
        capVoting.castVote(newDenom, 150e18);
        capVoting.applyCap(newDenom);

        uint256 idx = cdp.supplyCapIndex(newDenom);
        assertGt(idx, 0, "the first vote created the entry");
        (, uint256 cap, uint256 current, uint256 debtTotal) = cdp.supplyCaps(idx - 1);
        assertEq(cap, 150e18, "the first vote sets the cap");
        assertEq(current, 100e18, "the entry counts the collateral deposited before it");
        assertEq(current, newAsset.balanceOf(address(cdp)), "count equals custody");
        assertEq(debtTotal, 10e18, "the entry counts the debt drawn before it");
        assertEq(debtTotal, cdp.totalBorrowedAgainstAsset(newDenom), "debt count equals the debt ledger");

        // 100 are in. 60 more would make 160 > 150.
        uint256 bobBefore = newAsset.balanceOf(BOB);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Cdp.SupplyCapExceeded.selector, newDenom, 160e18, 150e18));
        cdp.deposit(0, BOB, _funds(newDenom, 60e18));
        assertEq(newAsset.balanceOf(BOB), bobBefore, "no token left Bob");
        assertEq(newAsset.balanceOf(address(cdp)), 100e18, "custody unchanged");

        // 50 more make exactly 150: admitted, and counted.
        vm.prank(BOB);
        cdp.deposit(0, BOB, _funds(newDenom, 50e18));
        (,, current,) = cdp.supplyCaps(idx - 1);
        assertEq(current, 150e18, "count after the admitted deposit");
        assertEq(newAsset.balanceOf(address(cdp)), 150e18, "custody after the admitted deposit");
    }
}
