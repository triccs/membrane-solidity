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

    // R92 ghosts. A mint that fits the NET room of the window must not be
    // refused for the quota. `quotaRevertsWithRoom` counts every such refusal.
    uint256 public quotaRevertsWithRoom;
    uint256 public mintsLanded;
    uint256 public quotaReverts;
    uint256 public retires;

    function mintBorrow(address recipient, uint256 amount) external {
        // Up to 40 % of the 100,000e18 quota of this suite, so the quota binds
        // inside one run. (With the former 1e21 bound it could never bind.)
        amount = bound(amount, 1, 4e22);
        if (recipient == address(0)) recipient = address(0xCAFE);

        // The room this mint has, by the ruled bound
        // `outstanding <= outstanding at window start + quota`.
        (uint256 minted,, uint256 cap,,,,) = debt.basket();
        (uint64 ws, uint256 start,) = debt.borrowWindow();
        uint256 quota = debt.windowQuota();
        if (block.timestamp >= uint256(ws) + MembraneConstants.DAILY_WINDOW_S) {
            // The mint rolls the window first.
            start = minted;
            quota = start == 0 ? cap : start * debt.borrow_limit_pct() / 1e18;
        }
        bool hasRoom = minted + amount <= start + quota;

        vm.prank(cdp);
        try debt.mintBorrow(recipient, amount) {
            ++mintsLanded;
        } catch (bytes memory err) {
            if (bytes4(err) == Debt.DailyQuotaExceeded.selector) {
                ++quotaReverts;
                if (hasRoom) ++quotaRevertsWithRoom;
            }
        }
    }

    /// @dev R92: every debt reduction the CDP orchestrates (repay, close,
    ///      liquidation, write-off). Without this action the suite could not
    ///      reach a state where minted debt had been repaid.
    function decreaseOutstanding(uint256 amount) external {
        amount = bound(amount, 0, 4e22);
        vm.prank(cdp);
        debt.decreaseOutstanding(amount);
        ++retires;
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

    /// @dev R92, two-sided (N10).
    ///      Upper side. Attacker direction: outstanding debt above
    ///      start + quota inside one window (a mint bug that outruns the limit).
    ///      Lower side. Attacker direction: a full window for free, so that an
    ///      honest mint with net room is refused (the flash-loan grief).
    function invariant_R92_net_window_two_sided() public view {
        (uint256 cdt_minted,,,,,,) = debt.basket();
        (, uint256 start,) = debt.borrowWindow();
        assertLe(cdt_minted, start + debt.windowQuota(), "outstanding above window start + quota");
        assertEq(handler.quotaRevertsWithRoom(), 0, "a mint with net room was refused for the quota");
    }

    /// @dev Landing rates, so a green run can be told from a run that never
    ///      reached the quota (validation-and-qa 7.4).
    function afterInvariant() public {
        emit log_named_uint("R92 mints landed", handler.mintsLanded());
        emit log_named_uint("R92 quota reverts (no net room)", handler.quotaReverts());
        emit log_named_uint("R92 retire calls", handler.retires());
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
