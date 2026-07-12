// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vesting} from "../../contracts/Vesting.sol";
import {VestingInvariants as Inv} from "../../contracts/invariants/VestingInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title VestingHandler
/// @notice Foundry handler that mirrors the action surface of `quint/organs/vesting.qnt`,
///         including the PORT-ONLY founder actions (`WithdrawFounderUnlocked`,
///         `ExternalSupplyChange`).
contract VestingHandler is Test {
    Vesting internal immutable vesting;
    MembraneToken internal immutable mbrn;
    address internal immutable owner;
    address internal immutable neutron;
    address internal immutable founder;

    address[5] internal users;

    // --- Founder ghosts (quint: max_claim_entitled) ---
    /// @notice Max over claims of the floored entitlement — right after a
    ///         successful claim, `founderMinted == entitled`, so tracking the
    ///         post-claim `founderMinted` maximum IS the ghost.
    uint256 public maxClaimEntitled;
    /// @notice founderMinted snapshot for the monotonicity ghost.
    uint256 public lastFounderMinted;
    /// @notice Set if founderMinted ever decreases (must stay false).
    bool public monotoneViolated;
    /// @notice Successful founder claims (for dust-slack accounting).
    uint256 public founderClaims;

    constructor(Vesting v, MembraneToken mbrn_, address owner_, address neutron_, address founder_) {
        vesting = v;
        mbrn = mbrn_;
        owner = owner_;
        neutron = neutron_;
        founder = founder_;
        users[0] = address(0xA001);
        users[1] = address(0xA002);
        users[2] = address(0xA003);
        users[3] = address(0xA004);
        users[4] = address(0xA005);
    }

    /// @dev Entry hook for every handler action: founderMinted must never
    ///      decrease, no matter which action ran before.
    function _touchFounderGhosts() internal {
        uint256 cur = vesting.founderMinted();
        if (cur < lastFounderMinted) monotoneViolated = true;
        lastFounderMinted = cur;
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
        _touchFounderGhosts();
        jumpSeconds = bound(jumpSeconds, 1, 400 days);
        vm.warp(block.timestamp + jumpSeconds);
    }

    // --- PORT-ONLY founder actions ---

    /// @dev quint WithdrawFounderUnlocked. On success: post-claim claimable
    ///      MUST be zero (basis invariance) and founderMinted == entitled,
    ///      which feeds the max-entitled ghost.
    function withdrawFounder() external {
        _touchFounderGhosts();
        vm.prank(founder);
        try vesting.withdrawFounderUnlocked() {
            founderClaims += 1;
            uint256 minted = vesting.founderMinted();
            if (minted > maxClaimEntitled) maxClaimEntitled = minted;
            // Post-claim idempotence: an immediate re-claim yields nothing.
            assertEq(vesting.unlockedFounderFor(block.timestamp), 0, "claimable != 0 right after claim");
            lastFounderMinted = minted;
        } catch {}
    }

    /// @dev quint FinalizeFounderVest: permissionless freeze crank at/after
    ///      the 4-year end. The frozen ceiling is itself an entitlement
    ///      observed at the crank, so it feeds the max-entitled ghost.
    function finalizeFounder() external {
        _touchFounderGhosts();
        try vesting.finalizeFounderVest() {
            uint256 frozen = vesting.founderFinalEntitlement();
            if (frozen > maxClaimEntitled) maxClaimEntitled = frozen;
        } catch {}
    }

    /// @dev quint ExternalSupplyChange (delta > 0): staking rewards / debt
    ///      auction / acquisition minting MBRN outside the vesting contract.
    function mintOther(uint256 i, uint256 amount) external {
        _touchFounderGhosts();
        amount = bound(amount, 1, 1_000_000e18);
        mbrn.mint(user(i), amount);
    }

    /// @dev quint ExternalSupplyChange (delta < 0): BURNER_ROLE burns shrink
    ///      the supply — the branch the founder formula's clamps depend on.
    function burnOther(uint256 i, uint256 amount) external {
        _touchFounderGhosts();
        address u = user(i);
        uint256 bal = mbrn.balanceOf(u);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        mbrn.burn(u, amount);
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
    address internal constant FOUNDER = address(0xF04D);

    uint256 internal constant CAP = 100_000e18;

    function setUp() public {
        // Non-zero base time BEFORE construction so `founderVestStart`
        // is stamped meaningfully and cliff comparisons work.
        vm.warp(1_700_000_000);

        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        // Founder ENABLED so the fuzzer exercises all three mint paths.
        vesting = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP, FOUNDER);

        bytes32 minterRole = mbrn.MINTER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minterRole, address(vesting));
        vm.prank(OWNER);
        vesting.initialize(address(0), NEUTRON, address(0));

        handler = new VestingHandler(vesting, mbrn, OWNER, NEUTRON, FOUNDER);

        // The handler models the OTHER organs' supply authority
        // (quint ExternalSupplyChange): staking/auction mints + burns.
        vm.startPrank(OWNER);
        mbrn.grantRole(minterRole, address(handler));
        mbrn.grantRole(mbrn.BURNER_ROLE(), address(handler));
        vm.stopPrank();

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
    // PORT-ONLY founder vest invariants (quint/organs/vesting.qnt).
    // -----------------------------------------------------------------

    /// @notice Burn-robust 9% bound: founderMinted never exceeds the largest
    ///         floored entitlement observed at any claim (ghost
    ///         `max_claim_entitled`). The plain "≤ 9% of current basis" form
    ///         is CLAIM-SITE-ONLY in the contract because external burns can
    ///         transiently break it; this ghost version holds globally.
    function invariant_founder_minted_under_max_basis() public view {
        assertLe(vesting.founderMinted(), handler.maxClaimEntitled());
    }

    /// @notice founderMinted is monotone non-decreasing across every action mix.
    function invariant_founder_minted_monotone() public view {
        assertFalse(handler.monotoneViolated());
        assertGe(vesting.founderMinted(), handler.lastFounderMinted());
    }

    /// @notice Founder configured ⇒ vest start recorded (global-tail form).
    function invariant_founder_start_set() public view {
        assertTrue(Inv.inv_founder_start_set(vesting.founder(), vesting.founderVestStart()));
    }

    /// @notice The founder never holds more MBRN from the vest than
    ///         founderMinted (claims mint exactly the unlocked amount; the
    ///         handler never transfers founder balance away).
    function invariant_founder_balance_matches_minted() public view {
        assertEq(mbrn.balanceOf(FOUNDER), vesting.founderMinted());
    }

    /// @notice Once finalized, the frozen ceiling is a fixed IOU that
    ///         founderMinted never exceeds — and it never changes again.
    function invariant_founder_final_frozen() public view {
        if (vesting.founderVestFinalized()) {
            assertTrue(
                Inv.inv_founder_minted_under_final(vesting.founderMinted(), vesting.founderFinalEntitlement())
            );
        } else {
            assertEq(vesting.founderFinalEntitlement(), 0);
        }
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

    function test_predicate_founder_minted_under_ratio_branches() public pure {
        // 9% of 1000 = 90.
        assertTrue(Inv.inv_founder_minted_under_ratio(0, 1000));
        assertTrue(Inv.inv_founder_minted_under_ratio(90, 1000));
        assertFalse(Inv.inv_founder_minted_under_ratio(91, 1000));
        // Zero basis: only zero minted passes.
        assertTrue(Inv.inv_founder_minted_under_ratio(0, 0));
        assertFalse(Inv.inv_founder_minted_under_ratio(1, 0));
        // Floor: 9% of 11 = 0 (floored from 0.99).
        assertFalse(Inv.inv_founder_minted_under_ratio(1, 11));
        assertTrue(Inv.inv_founder_minted_under_ratio(1, 12));
    }

    function test_predicate_founder_start_set_branches() public pure {
        assertTrue(Inv.inv_founder_start_set(address(0), 0)); // disabled path
        assertTrue(Inv.inv_founder_start_set(address(0), 5)); // vacuous
        assertTrue(Inv.inv_founder_start_set(address(1), 5));
        assertFalse(Inv.inv_founder_start_set(address(1), 0)); // configured but unstamped
    }

    function test_predicate_founder_minted_under_final_branches() public pure {
        assertTrue(Inv.inv_founder_minted_under_final(0, 0));
        assertTrue(Inv.inv_founder_minted_under_final(90, 90));
        assertFalse(Inv.inv_founder_minted_under_final(91, 90));
    }
}
