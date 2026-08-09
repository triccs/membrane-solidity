// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Debt} from "../../contracts/Debt.sol";
import {DebtInvariants as Inv} from "../../contracts/invariants/DebtInvariants.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title DebtHandler
/// @notice Foundry handler that mirrors the action surface of `quint/organs/debt.qnt`.
///         Pranks as the CDP and exercises the Debt contract through random calls.
contract DebtHandler is Test {
    Debt internal immutable debt;
    address internal immutable cdp;
    address internal immutable gov;

    constructor(Debt debt_, address cdp_, address gov_) {
        debt = debt_;
        cdp = cdp_;
        gov = gov_;
    }

    function mintBorrow(address recipient, uint256 amount) external {
        amount = bound(amount, 1, 1e21);
        if (recipient == address(0)) recipient = address(0xCAFE);
        vm.prank(cdp);
        try debt.mintBorrow(recipient, amount) {} catch {}
    }

    /// @dev The CDP pushes the per-position discounted interest figure it
    ///      just booked onto `p.pending_interest`. There is no elapsed-based
    ///      aggregate accrual inside Debt any more.
    function recordAccruedInterest(uint256 amount) external {
        amount = bound(amount, 0, 1e24);
        vm.prank(cdp);
        try debt.recordAccruedInterest(amount) {} catch {}
    }

    /// @dev Collection: the CDP draws the ledger down when a repayment
    ///      actually pays the interest, or when a writeoff cancels it.
    ///      `onlyCdp` now — revenue is collected at the CDP, not minted to
    ///      the distributor. Deliberately unbounded relative to the ledger so
    ///      the fuzzer exercises the saturating path.
    function settleRevenue(uint256 amount) external {
        amount = bound(amount, 0, 1e24);
        vm.prank(cdp);
        try debt.settleRevenue(amount) returns (uint256) {} catch {}
    }

    function tripCircuitBreaker(bool tripped) external {
        vm.prank(gov);
        try debt.tripCircuitBreaker(tripped) {} catch {}
    }

    function rollWindowByTime(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 7 days);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

/// @title DebtInvariantsTest
/// @notice Foundry invariant suite mirroring `inv_*` from
///         `quint/organs/debt.qnt`. Each `invariant_*` reads live Debt
///         state, builds the matching `DebtInvariants.{Basket,Config}`
///         struct, and asserts the predicate.
contract DebtInvariantsTest is Test {
    Debt internal debt;
    DebtHandler internal handler;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDDD);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000_000e18,
            pending_revenue: 0,
            debt_cap: 100_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        debt = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17 /* 10%/day */ );

        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(debt));
        vm.prank(OWNER);
        debt.initialize(address(0), REVDIST);

        handler = new DebtHandler(debt, CDP, GOV);
        targetContract(address(handler));
    }

    function _liveBasket() internal view returns (Inv.Basket memory) {
        (uint256 cdt_minted,, uint256 debt_cap,,,,) = debt.basket();
        (uint64 window_start,, uint256 minted_in_window) = debt.borrowWindow();
        return Inv.Basket({
            cdt_minted: cdt_minted,
            debt_cap: debt_cap,
            minted_in_window: minted_in_window,
            window_quota: debt.windowQuota(),
            window_start: window_start,
            window_end: window_start + uint64(MembraneConstants.DAILY_WINDOW_S)
        });
    }

    function _liveConfig() internal view returns (Inv.Config memory) {
        (,,, uint256 base_interest_rate,,,) = debt.basket();
        return Inv.Config({
            owner: debt.owner(),
            governance: debt.governance(),
            interest_rate: base_interest_rate,
            borrow_limit_pct: debt.borrow_limit_pct()
        });
    }

    function invariant_debt_under_cap() public view {
        assertTrue(Inv.inv_debt_under_cap(_liveBasket()));
    }

    function invariant_interest_rate_capped() public view {
        assertTrue(Inv.inv_interest_rate_capped(_liveConfig()));
    }

    function invariant_borrow_limit_pct_capped() public view {
        assertTrue(Inv.inv_borrow_limit_pct_capped(_liveConfig()));
    }

    function invariant_minted_in_window_under_quota() public view {
        assertTrue(Inv.inv_minted_in_window_under_quota(_liveBasket()));
    }

    function invariant_window_wellformed() public view {
        assertTrue(Inv.inv_window_wellformed(_liveBasket()));
    }

    function invariant_no_unilateral_capital_loss_path() public view {
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_DBT(_liveBasket(), _liveConfig()));
    }

    function invariant_accrued_interest_formula() public pure {
        assertTrue(Inv.inv_accrued_interest_formula());
    }

    // ------------------------------------------------------------------
    // Direct unit-test invocations of the library predicates. Foundry's
    // invariant runs do not register source coverage; these tests do.
    // ------------------------------------------------------------------

    function test_predicate_debt_under_cap_branches() public pure {
        Inv.Basket memory good = Inv.Basket(50, 100, 0, 0, 0, 0);
        Inv.Basket memory bad = Inv.Basket(150, 100, 0, 0, 0, 0);
        assertTrue(Inv.inv_debt_under_cap(good));
        assertFalse(Inv.inv_debt_under_cap(bad));
    }

    function test_predicate_interest_rate_capped_branches() public pure {
        Inv.Config memory good = Inv.Config(address(1), address(2), 5e16, 0);
        Inv.Config memory bad = Inv.Config(address(1), address(2), 2e18, 0);
        assertTrue(Inv.inv_interest_rate_capped(good));
        assertFalse(Inv.inv_interest_rate_capped(bad));
    }

    function test_predicate_borrow_limit_pct_capped_branches() public pure {
        Inv.Config memory good = Inv.Config(address(1), address(2), 0, 5e17);
        Inv.Config memory bad = Inv.Config(address(1), address(2), 0, 2e18);
        assertTrue(Inv.inv_borrow_limit_pct_capped(good));
        assertFalse(Inv.inv_borrow_limit_pct_capped(bad));
    }

    function test_predicate_minted_in_window_under_quota_branches() public pure {
        Inv.Basket memory good = Inv.Basket(0, 0, 50, 100, 0, 0);
        Inv.Basket memory bad = Inv.Basket(0, 0, 150, 100, 0, 0);
        assertTrue(Inv.inv_minted_in_window_under_quota(good));
        assertFalse(Inv.inv_minted_in_window_under_quota(bad));
    }

    function test_predicate_window_wellformed_branches() public pure {
        Inv.Basket memory good = Inv.Basket(0, 0, 0, 0, 100, 200);
        Inv.Basket memory bad = Inv.Basket(0, 0, 0, 0, 200, 100);
        assertTrue(Inv.inv_window_wellformed(good));
        assertFalse(Inv.inv_window_wellformed(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_DBT() public pure {
        Inv.Basket memory b = Inv.Basket(50, 100, 0, 0, 0, 0);
        Inv.Config memory c = Inv.Config(address(1), address(2), 5e16, 5e17);
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_DBT(b, c));
    }

    function test_predicate_accrued_interest_formula() public pure {
        // Currently a stub returning true; ensure it stays callable.
        assertTrue(Inv.inv_accrued_interest_formula());
    }
}
