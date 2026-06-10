// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vesting} from "../../contracts/Vesting.sol";
import {VestingInvariants as Inv} from "../../contracts/invariants/VestingInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title VestingHandler
/// @notice Foundry handler that mirrors the action surface of `quint/organs/vesting.qnt`.
contract VestingHandler is Test {
    Vesting internal immutable vesting;
    address internal immutable owner;
    address internal immutable neutron;

    address[5] internal users;

    constructor(Vesting v, address owner_, address neutron_) {
        vesting = v;
        owner = owner_;
        neutron = neutron_;
        users[0] = address(0xA001);
        users[1] = address(0xA002);
        users[2] = address(0xA003);
        users[3] = address(0xA004);
        users[4] = address(0xA005);
    }

    function user(uint256 idx) public view returns (address) {
        return users[idx % users.length];
    }

    function addRecipient(uint256 i) external {
        address u = user(i);
        vm.prank(owner);
        try vesting.addRecipient(u) {} catch {}
    }

    function addAllocation(uint256 i, uint256 amount, uint64 cliffDays, uint64 linearDays) external {
        amount = bound(amount, 1, 1_000e18);
        cliffDays = uint64(bound(cliffDays, 0, 30));
        linearDays = uint64(bound(linearDays, 0, 365));
        address u = user(i);
        Vesting.VestingPeriod memory vp = Vesting.VestingPeriod({cliff_days: cliffDays, linear_days: linearDays});
        vm.prank(owner);
        try vesting.addAllocation(u, amount, true, vp) {} catch {}
    }

    function withdrawUnlocked(uint256 i) external {
        address u = user(i);
        vm.prank(u);
        try vesting.withdrawUnlocked() {} catch {}
    }

    function addVestedTransmutation(uint256 i, uint256 amount, uint64 cliffDays, uint64 linearDays) external {
        amount = bound(amount, 1, 1_000e18);
        cliffDays = uint64(bound(cliffDays, 0, 30));
        linearDays = uint64(bound(linearDays, 1, 365));
        address u = user(i);
        Vesting.VestingPeriod memory vp = Vesting.VestingPeriod({cliff_days: cliffDays, linear_days: linearDays});
        vm.prank(neutron);
        try vesting.addVestedTransmutation(u, amount, vp) {} catch {}
    }

    function withdrawVestedUnlocked(uint256 i) external {
        address u = user(i);
        vm.prank(u);
        try vesting.withdrawVestedUnlocked() {} catch {}
    }

    function jumpTime(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 30 days);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

/// @title VestingInvariantsTest
contract VestingInvariantsTest is Test {
    Vesting internal vesting;
    VestingHandler internal handler;
    MembraneToken internal mbrn;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant NEUTRON = address(0xCAFE);

    uint256 internal constant CAP = 100_000e18;

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        vesting = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);

        bytes32 minterRole = mbrn.MINTER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minterRole, address(vesting));
        vm.prank(OWNER);
        vesting.initialize(address(0), NEUTRON, address(0));

        // Non-zero base time so cliff comparisons are meaningful.
        vm.warp(1_700_000_000);

        handler = new VestingHandler(vesting, OWNER, NEUTRON);
        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // Live-state probes used by `invariant_*`.
    // -----------------------------------------------------------------

    function _liveConfig() internal view returns (Inv.Config memory) {
        return Inv.Config({
            owner: vesting.owner(),
            governance: vesting.governance(),
            total_allocation_cap: vesting.total_allocation_cap()
        });
    }

    function _liveTransmutation() internal view returns (Inv.Transmutation memory) {
        return Inv.Transmutation({
            old_mbrn_received: vesting.oldMbrnReceived(),
            minted_mbrn: vesting.mintedMbrn(),
            total_old_mbrn: vesting.totalOldMbrn()
        });
    }

    function _liveAllocations() internal view returns (Inv.Allocation[] memory out) {
        uint256 n = vesting.recipientCount();
        out = new Inv.Allocation[](n);
        for (uint256 i = 0; i < n; ++i) {
            address u = vesting.recipients(i);
            Vesting.Allocation memory a = vesting.getAllocation(u);
            out[i] = Inv.Allocation({amount: a.amount, amount_withdrawn: a.amount_withdrawn, exists: a.exists});
        }
    }

    function _liveSchedules() internal view returns (Inv.Schedule[] memory out) {
        // Aggregate every (recipient, week) pair into a flat array.
        uint256 total = 0;
        uint256 n = vesting.recipientCount();
        // First pass: count entries.
        for (uint256 i = 0; i < n; ++i) {
            total += vesting.getScheduleWeeks(vesting.recipients(i)).length;
        }
        out = new Inv.Schedule[](total);
        uint256 cursor = 0;
        for (uint256 i = 0; i < n; ++i) {
            address u = vesting.recipients(i);
            uint64[] memory weeks_ = vesting.getScheduleWeeks(u);
            for (uint256 j = 0; j < weeks_.length; ++j) {
                Vesting.VestingSchedule memory s = vesting.getSchedule(u, weeks_[j]);
                out[cursor++] = Inv.Schedule({
                    mbrn_to_mint: s.mbrn_to_mint,
                    amount_withdrawn: s.amount_withdrawn,
                    exists: s.exists
                });
            }
        }
    }

    // -----------------------------------------------------------------
    // Invariants (run by Foundry invariant harness).
    // -----------------------------------------------------------------

    function invariant_total_allocation_under_cap() public view {
        assertTrue(Inv.inv_total_allocation_under_cap(vesting.totalAllocated(), _liveConfig()));
    }

    function invariant_amount_withdrawn_under_amount() public view {
        assertTrue(Inv.inv_amount_withdrawn_under_amount(_liveAllocations()));
    }

    function invariant_schedule_withdrawn_under_total() public view {
        assertTrue(Inv.inv_schedule_withdrawn_under_total(_liveSchedules()));
    }

    function invariant_transmutation_balance() public view {
        assertTrue(Inv.inv_transmutation_balance(_liveTransmutation()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Inv.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_no_unilateral_capital_loss_path_VS() public view {
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_VS(vesting.totalAllocated(), _liveConfig()));
    }

    // -----------------------------------------------------------------
    // Direct unit-test invocations of the library predicates. Foundry's
    // invariant runs do not register source coverage; these tests do.
    // -----------------------------------------------------------------

    function test_predicate_total_allocation_under_cap_branches() public pure {
        Inv.Config memory c = Inv.Config(address(1), address(2), 100);
        assertTrue(Inv.inv_total_allocation_under_cap(50, c));
        assertTrue(Inv.inv_total_allocation_under_cap(100, c));
        assertFalse(Inv.inv_total_allocation_under_cap(101, c));
    }

    function test_predicate_amount_withdrawn_under_amount_branches() public pure {
        Inv.Allocation[] memory good = new Inv.Allocation[](2);
        good[0] = Inv.Allocation(100, 50, true);
        good[1] = Inv.Allocation(0, 0, false); // skipped
        assertTrue(Inv.inv_amount_withdrawn_under_amount(good));

        Inv.Allocation[] memory bad = new Inv.Allocation[](2);
        bad[0] = Inv.Allocation(100, 50, true);
        bad[1] = Inv.Allocation(50, 100, true); // withdrawn > amount
        assertFalse(Inv.inv_amount_withdrawn_under_amount(bad));

        Inv.Allocation[] memory empty = new Inv.Allocation[](0);
        assertTrue(Inv.inv_amount_withdrawn_under_amount(empty));
    }

    function test_predicate_schedule_withdrawn_under_total_branches() public pure {
        Inv.Schedule[] memory good = new Inv.Schedule[](2);
        good[0] = Inv.Schedule(100, 50, true);
        good[1] = Inv.Schedule(0, 0, false); // skipped
        assertTrue(Inv.inv_schedule_withdrawn_under_total(good));

        Inv.Schedule[] memory bad = new Inv.Schedule[](2);
        bad[0] = Inv.Schedule(100, 50, true);
        bad[1] = Inv.Schedule(50, 100, true);
        assertFalse(Inv.inv_schedule_withdrawn_under_total(bad));

        Inv.Schedule[] memory empty = new Inv.Schedule[](0);
        assertTrue(Inv.inv_schedule_withdrawn_under_total(empty));
    }

    function test_predicate_transmutation_balance_branches() public pure {
        Inv.Transmutation memory good = Inv.Transmutation(100, 30, 70);
        assertTrue(Inv.inv_transmutation_balance(good));

        Inv.Transmutation memory bad_underflow = Inv.Transmutation(30, 100, 0);
        assertFalse(Inv.inv_transmutation_balance(bad_underflow));

        Inv.Transmutation memory bad_eq = Inv.Transmutation(100, 30, 71);
        assertFalse(Inv.inv_transmutation_balance(bad_eq));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        Inv.Config memory good = Inv.Config(address(1), address(2), 0);
        assertTrue(Inv.inv_owner_governance_distinct(good));
        Inv.Config memory bad = Inv.Config(address(1), address(1), 0);
        assertFalse(Inv.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_VS_branches() public pure {
        Inv.Config memory good = Inv.Config(address(1), address(2), 100);
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_VS(50, good));

        Inv.Config memory bad_collision = Inv.Config(address(1), address(1), 100);
        assertFalse(Inv.inv_no_unilateral_capital_loss_path_VS(50, bad_collision));

        Inv.Config memory good_distinct = Inv.Config(address(1), address(2), 100);
        assertFalse(Inv.inv_no_unilateral_capital_loss_path_VS(101, good_distinct));
    }
}
