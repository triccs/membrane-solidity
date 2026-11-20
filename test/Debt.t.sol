// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Debt} from "../contracts/Debt.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract DebtTest is Test {
    Debt internal debt;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);

    function setUp() public {
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);

        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 0,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16, // 5%/yr
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        debt = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17 /* 10%/day */ );

        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(debt));

        // Phase O Stream 3.A — fold setRevenueDistributor / setAuction into
        // a single `initialize`. The Auction slot is optional (legacy mode).
        vm.prank(OWNER);
        debt.initialize(address(0), REVDIST);
    }

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    function test_Constructor_RejectsAboveRateCap() public {
        Debt.Basket memory bad;
        bad.base_interest_rate = MembraneConstants.MAX_INTEREST_RATE_BPS + 1;
        vm.expectRevert();
        new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), bad, 1e17);
    }

    function test_Constructor_RejectsAboveLimitCap() public {
        Debt.Basket memory ok;
        vm.expectRevert();
        new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), ok, MembraneConstants.MAX_DAILY_BORROW_PCT + 1);
    }

    function test_Constructor_RejectsZeroCdp() public {
        Debt.Basket memory ok;
        vm.expectRevert();
        new Debt(OWNER, GOV, address(0), IERC20(address(cdt)), ok, 1e17);
    }

    function test_Constructor_RejectsZeroCdt() public {
        Debt.Basket memory ok;
        vm.expectRevert();
        new Debt(OWNER, GOV, CDP, IERC20(address(0)), ok, 1e17);
    }

    // ---------------------------------------------------------------
    // mintBorrow
    // ---------------------------------------------------------------

    function test_MintBorrow_HappyPath() public {
        // Quota at start: minted_at_window_start = 0 → quota = 0.
        // We need an initial cdt_minted > 0 OR a window roll once cdt_minted > 0.
        // Test the first-mint constraint: with empty basket the quota is 0 so even
        // the first mint must fail by the daily quota — borrowers need an initial
        // basket seed via constructor.
        // Re-deploy with a non-zero seed for the happy path.
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));

        // 10% daily quota of 1000e18 = 100e18.
        vm.prank(CDP);
        seeded.mintBorrow(ALICE, 50e18);
        assertEq(cdt.balanceOf(ALICE), 50e18);
        (uint256 cdt_minted,,,,,,) = seeded.basket();
        assertEq(cdt_minted, 1_050e18);
    }

    function test_MintBorrow_OnlyCdp() public {
        vm.prank(BOB);
        vm.expectRevert(Debt.NotCdp.selector);
        debt.mintBorrow(ALICE, 1e18);
    }

    function test_MintBorrow_RejectsZero() public {
        vm.prank(CDP);
        vm.expectRevert(Debt.ZeroAmount.selector);
        debt.mintBorrow(ALICE, 0);
    }

    function test_MintBorrow_RejectsAboveDailyQuota() public {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));

        vm.prank(CDP);
        vm.expectRevert();
        seeded.mintBorrow(ALICE, 101e18); // exceeds 10% of 1000
    }

    function test_MintBorrow_RejectsAboveDebtCap() public {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 99e18,
            pending_revenue: 0,
            debt_cap: 100e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        // limit_pct = 10% (max). Window quota = 9.9e18. Mint 2 < 9.9 (passes
        // window check) but 99+2 > 100 (fails debt cap).
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));

        vm.prank(CDP);
        vm.expectRevert(abi.encodeWithSelector(Debt.DebtCapExceeded.selector, uint256(101e18), uint256(100e18)));
        seeded.mintBorrow(ALICE, 2e18);
    }

    function test_MintBorrow_RejectsCircuitBreaker() public {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));

        vm.prank(GOV);
        seeded.tripCircuitBreaker(true);

        vm.prank(CDP);
        vm.expectRevert(Debt.CircuitBreakerTripped.selector);
        seeded.mintBorrow(ALICE, 1e18);
    }

    function test_MintBorrow_RollsWindowAfter24h() public {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));

        // Use up the quota.
        vm.prank(CDP);
        seeded.mintBorrow(ALICE, 100e18);

        // Same window — second mint reverts.
        vm.prank(CDP);
        vm.expectRevert();
        seeded.mintBorrow(ALICE, 1e18);

        // Roll past 24h — quota refreshes against new minted_at_window_start.
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(CDP);
        seeded.mintBorrow(ALICE, 100e18);
    }

    // R92 — the daily mint window is NET (board RESULT Q87; register row R92).
    // Bound: cdt_minted <= minted_at_window_start + quota.

    function _seededDebt() internal returns (Debt seeded) {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));
    }

    /// A mint that is repaid uses nothing. Attacker direction: a griefer
    /// wants the window full for free. Before the fix the second mint
    /// reverted `DailyQuotaExceeded(200e18, 100e18)`.
    function test_R92_MintBorrow_RepaidMintFreesTheWindow() public {
        Debt seeded = _seededDebt();
        vm.startPrank(CDP);
        seeded.mintBorrow(ALICE, 100e18); // the whole quota (10 % of 1000)
        assertEq(seeded.windowNetMinted(), 100e18, "window full");
        vm.expectRevert(abi.encodeWithSelector(Debt.DailyQuotaExceeded.selector, 100e18 + 1, 100e18));
        seeded.mintBorrow(ALICE, 1);

        seeded.decreaseOutstanding(100e18); // the same debt is repaid
        assertEq(seeded.windowNetMinted(), 0, "the window is empty again");

        uint256 before = cdt.balanceOf(BOB);
        seeded.mintBorrow(BOB, 100e18);
        vm.stopPrank();
        assertEq(cdt.balanceOf(BOB) - before, 100e18, "the next borrower minted");
    }

    /// The other side. Attacker direction: outstanding debt above
    /// start + quota inside one window. Mint and repay in any order never
    /// opens more than the quota above the window's start.
    function test_R92_MintBorrow_OutstandingNeverAboveStartPlusQuota() public {
        Debt seeded = _seededDebt();
        vm.startPrank(CDP);
        for (uint256 i = 0; i < 5; ++i) {
            seeded.mintBorrow(ALICE, 100e18);
            (uint256 minted,,,,,,) = seeded.basket();
            assertEq(minted, 1_100e18, "at the bound, never above it");
            vm.expectRevert(abi.encodeWithSelector(Debt.DailyQuotaExceeded.selector, 100e18 + 1, 100e18));
            seeded.mintBorrow(ALICE, 1);
            seeded.decreaseOutstanding(100e18);
        }
        vm.stopPrank();
    }

    /// The known property of a net bound: debt from BEFORE the window that
    /// is retired in the window gives the same room back. Outstanding still
    /// cannot pass start + quota.
    function test_R92_MintBorrow_RetiredOldDebtGivesItsRoomBack() public {
        Debt seeded = _seededDebt();
        vm.startPrank(CDP);
        seeded.decreaseOutstanding(300e18); // 1000 -> 700, below the window start
        assertEq(seeded.windowNetMinted(), 0, "floored at zero");
        seeded.mintBorrow(ALICE, 400e18); // back to 1100 = start + quota
        (uint256 minted,,,,,,) = seeded.basket();
        assertEq(minted, 1_100e18, "start + quota");
        vm.expectRevert(abi.encodeWithSelector(Debt.DailyQuotaExceeded.selector, 100e18 + 1, 100e18));
        seeded.mintBorrow(ALICE, 1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // recordAccruedInterest
    //
    // REMEDIATION (single-ledger reconciliation): `accrueInterest(elapsed)`
    // is DELETED and replaced by `recordAccruedInterest(amount)`. The old
    // form recomputed `cdt_minted * base_rate * elapsed` INSIDE Debt — a
    // second, independent interest ledger with no relationship to the
    // per-position `pending_interest` borrowers actually repay. The CDP now
    // pushes the already-discounted per-position figure, mirroring Rust
    // booking both sides off one number in a single loop
    // (membrane-core contracts/cdp/src/rates.rs:1280 `total_pending +=
    // new_interest`, :1282 `position.pending_interest += new_interest`).
    //
    // DELETED with the old surface, not migrated:
    //   - `test_AccrueInterest_OneYearAtFivePercent` — asserted the deleted
    //     aggregate `principal × rate × elapsed` formula. Debt no longer
    //     computes interest at all; that math is now exercised where it
    //     lives, in `test/Math.t.sol` and the CDP accrual tests.
    //   - `test_AccrueInterest_RejectsZero` — `ZeroElapsed` is unreachable:
    //     there is no `elapsed` parameter, and a zero `amount` is a
    //     deliberate NO-OP (a fully-discounted position must be walkable
    //     without reverting the whole accrual). Replaced by
    //     `test_RecordAccruedInterest_ZeroIsNoOp`.
    //   - `test_AccrueInterest_SubAdditive` — sub-additivity is a property
    //     of the deleted elapsed-based formula. `MembraneMath.accrueInterest`
    //     still owns it (`test/Math.t.sol:70`).
    // ---------------------------------------------------------------

    function test_RecordAccruedInterest_BooksIntoPendingRevenue() public {
        vm.prank(CDP);
        debt.recordAccruedInterest(50e18);

        (, uint256 pending_revenue,,,,,) = debt.basket();
        assertEq(pending_revenue, 50e18, "pending_revenue takes the per-position figure verbatim");
    }

    /// @dev `pending_revenue == Σ pending_interest` holds by construction now,
    ///      so repeated per-position bookings must sum, never re-derive.
    function test_RecordAccruedInterest_Accumulates() public {
        vm.startPrank(CDP);
        debt.recordAccruedInterest(10e18);
        debt.recordAccruedInterest(15e18);
        debt.recordAccruedInterest(25e18);
        vm.stopPrank();

        (, uint256 pending_revenue,,,,,) = debt.basket();
        assertEq(pending_revenue, 50e18, "each per-position slice adds to the ledger");
    }

    function test_RecordAccruedInterest_OnlyCdp() public {
        vm.prank(BOB);
        vm.expectRevert(Debt.NotCdp.selector);
        debt.recordAccruedInterest(1);
    }

    /// @dev A position with no rate segments (or a fully-discounted one)
    ///      accrues nothing; the CDP must be able to walk it without
    ///      reverting the whole accrual. Zero is a NO-OP, not a revert.
    function test_RecordAccruedInterest_ZeroIsNoOp() public {
        uint64 lastBefore;
        (,,,, lastBefore,,) = debt.basket();

        vm.warp(block.timestamp + 1 days);
        vm.prank(CDP);
        debt.recordAccruedInterest(0);

        (, uint256 pending_revenue,,, uint64 lastAfter,,) = debt.basket();
        assertEq(pending_revenue, 0, "zero books nothing");
        assertEq(lastAfter, lastBefore, "zero does not stamp last_accrued");
    }

    /// @dev Revenue is never MINTED. `recordAccruedInterest` is pure
    ///      bookkeeping — the CDT only ever appears when a borrower repays.
    function test_RecordAccruedInterest_NeverMints() public {
        uint256 supplyBefore = cdt.totalSupply();
        vm.prank(CDP);
        debt.recordAccruedInterest(50e18);
        assertEq(cdt.totalSupply(), supplyBefore, "accrual must not mint CDT");
    }

    // ---------------------------------------------------------------
    // settleRevenue
    //
    // REMEDIATION (collect-on-repay): `takeRevenue()` is DELETED. It MINTED
    // fresh CDT to the RevenueDistributor against the notional
    // `pending_revenue`. Revenue is now COLLECTED: `Cdp.repay` forwards the
    // real repaid CDT and calls `settleRevenue` to draw the ledger down
    // (Rust `credit_burn_rev_msg`, membrane-core
    // contracts/cdp/src/positions.rs:3683-3812, decrement at :3783).
    //
    // DELETED with the old surface, not migrated:
    //   - `test_TakeRevenue_MintsToRevDist` — the mint IS the bug. Its
    //     replacement is `test_SettleRevenue_NeverMints` plus the
    //     supply-conservation assertion in
    //     `test/integration/RevenueDistributionIntegration.t.sol`.
    //   - `test_TakeRevenue_OnlyRevenueDistributor` — `NotRevenueDistributor`
    //     is no longer reachable on this path: the CDP is now the ONLY
    //     caller (`onlyCdp`), because the CDP is where the collection
    //     actually happens. See `test_SettleRevenue_OnlyCdp`.
    //   - `test_TakeRevenue_NoOpOnZeroPending` — replaced by
    //     `test_SettleRevenue_SaturatesOnOverdraw` (zero pending is just the
    //     degenerate case of the saturating draw).
    //   - `test_TakeRevenue_RevertsIfRevDistUnset` — `RevenueDistributorNotSet`
    //     was raised because the old path had to mint TO the distributor.
    //     `settleRevenue` touches no address; the distributor wiring is now
    //     the CDP's concern (`Cdp._collectInterestRevenue` falls back to
    //     burning when the sink is unwired).
    // ---------------------------------------------------------------

    function test_SettleRevenue_DrawsDownPendingRevenue() public {
        vm.startPrank(CDP);
        debt.recordAccruedInterest(50e18);
        uint256 settled = debt.settleRevenue(20e18);
        vm.stopPrank();

        assertEq(settled, 20e18, "settled == requested while the ledger covers it");
        (, uint256 pending_revenue,,,,,) = debt.basket();
        assertEq(pending_revenue, 30e18, "ledger tracks UNCOLLECTED interest only");
    }

    /// @dev Saturating by design: a repay racing a bad-debt writeoff (both
    ///      draining the same booked interest) must not underflow.
    function test_SettleRevenue_SaturatesOnOverdraw() public {
        vm.startPrank(CDP);
        debt.recordAccruedInterest(10e18);
        uint256 settled = debt.settleRevenue(50e18);
        vm.stopPrank();

        assertEq(settled, 10e18, "settled is clamped to what the ledger held");
        (, uint256 pending_revenue,,,,,) = debt.basket();
        assertEq(pending_revenue, 0, "ledger floors at zero");

        // Degenerate case: nothing pending at all.
        vm.prank(CDP);
        assertEq(debt.settleRevenue(1e18), 0, "empty ledger settles zero");
    }

    function test_SettleRevenue_ZeroIsNoOp() public {
        vm.startPrank(CDP);
        debt.recordAccruedInterest(50e18);
        assertEq(debt.settleRevenue(0), 0, "zero settles zero");
        vm.stopPrank();

        (, uint256 pending_revenue,,,,,) = debt.basket();
        assertEq(pending_revenue, 50e18, "zero leaves the ledger untouched");
    }

    function test_SettleRevenue_OnlyCdp() public {
        vm.prank(BOB);
        vm.expectRevert(Debt.NotCdp.selector);
        debt.settleRevenue(1e18);

        // The RevenueDistributor is NOT authorized any more — pre-fix it was
        // the only caller of the deleted `takeRevenue`.
        vm.prank(REVDIST);
        vm.expectRevert(Debt.NotCdp.selector);
        debt.settleRevenue(1e18);
    }

    /// @dev THE regression guard for the mint-vs-collect class. Settling the
    ///      ledger must move ZERO tokens — the CDT reaching the distributor
    ///      is the borrower's repayment, forwarded by `Cdp.repay`.
    function test_SettleRevenue_NeverMints() public {
        vm.prank(CDP);
        debt.recordAccruedInterest(50e18);

        uint256 supplyBefore = cdt.totalSupply();
        uint256 revdistBefore = cdt.balanceOf(REVDIST);

        vm.prank(CDP);
        debt.settleRevenue(50e18);

        assertEq(cdt.totalSupply(), supplyBefore, "settleRevenue must not mint CDT");
        assertEq(cdt.balanceOf(REVDIST), revdistBefore, "settleRevenue must not move CDT");
    }

    // ---------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------

    function test_TripCircuitBreaker_OnlyGov() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotGovernance.selector);
        debt.tripCircuitBreaker(true);

        vm.prank(GOV);
        debt.tripCircuitBreaker(true);
        // Basket gained a trailing `distribute_revenue` field — `circuit_breaker`
        // is now the 6th slot, not the 7th. Reading the 7th here silently
        // asserted `distribute_revenue` (constructor-forced true) instead.
        (,,,,, bool tripped,) = debt.basket();
        assertTrue(tripped);
    }

    function test_Initialize_OnlyOwner() public {
        Debt fresh = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), _emptyBasket(), 1e17);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        fresh.initialize(address(0), address(0x9999));
    }

    function test_Initialize_RejectsZeroRevDist() public {
        Debt fresh = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), _emptyBasket(), 1e17);
        vm.prank(OWNER);
        vm.expectRevert(Debt.ZeroAmount.selector);
        fresh.initialize(address(0), address(0));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        debt.initialize(address(0), REVDIST);
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        debt.renounceOwnership();
        assertEq(debt.owner(), address(0));
    }

    function _emptyBasket() internal pure returns (Debt.Basket memory b) {
        b.base_interest_rate = 1e16;
        b.last_accrued = 0;
    }

    // ---------------------------------------------------------------
    // Timelocked config changes
    // ---------------------------------------------------------------

    function test_ApplyConfig_DebtCap() public {
        bytes32 fid = bytes32("debt.debt_cap");
        bytes memory newVal = abi.encode(uint256(2_000_000e18));
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        debt.executeConfigChange(fid);
        (,, uint256 cap,,,,) = debt.basket();
        assertEq(cap, 2_000_000e18);
    }

    function test_ApplyConfig_InterestRate_RejectsAboveCap() public {
        bytes32 fid = bytes32("debt.base_interest_rate");
        bytes memory newVal = abi.encode(MembraneConstants.MAX_INTEREST_RATE_BPS + 1);
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        debt.executeConfigChange(fid);
    }

    function test_ApplyConfig_BorrowLimitPct_RejectsAboveCap() public {
        bytes32 fid = bytes32("debt.borrow_limit_pct");
        bytes memory newVal = abi.encode(MembraneConstants.MAX_DAILY_BORROW_PCT + 1);
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        debt.executeConfigChange(fid);
    }

    function test_ApplyConfig_UnknownField() public {
        bytes32 fid = bytes32("debt.bogus");
        bytes memory newVal = abi.encode(uint256(1));
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        debt.executeConfigChange(fid);
    }

    function test_ApplyConfig_BaseInterestRate_HappyPath() public {
        bytes32 fid = bytes32("debt.base_interest_rate");
        bytes memory newVal = abi.encode(uint256(8e16));
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        debt.executeConfigChange(fid);
        (,,, uint256 rate,,,) = debt.basket();
        assertEq(rate, 8e16);
    }

    function test_ApplyConfig_DebtCap_RejectsBelowMinted() public {
        // Seed cdt_minted to 1000, then try to lower cap to 500.
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 fid = bytes32("debt.debt_cap");
        bytes memory newVal = abi.encode(uint256(500e18));
        vm.prank(OWNER);
        seeded.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert(abi.encodeWithSelector(Debt.DebtCapExceeded.selector, uint256(1_000e18), uint256(500e18)));
        seeded.executeConfigChange(fid);
    }

    function test_ApplyConfig_BorrowLimitPct_HappyPath() public {
        bytes32 fid = bytes32("debt.borrow_limit_pct");
        bytes memory newVal = abi.encode(uint256(5e16));
        vm.prank(OWNER);
        debt.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        debt.executeConfigChange(fid);
        assertEq(debt.borrow_limit_pct(), 5e16);
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function test_WindowEnd_Computes() public view {
        // window_start was set at construction.
        (uint64 ws,,) = debt.borrowWindow();
        assertEq(debt.windowEnd(), ws + 86_400);
    }

    function test_WindowQuota_OnFreshBasket() public view {
        // L1: genesis carve-out. A fresh basket (minted_at_window_start == 0)
        // now reports the debt cap as the quota so the first mint can bootstrap;
        // previously the quota was 0, which bricked ALL minting forever with no
        // on-chain recovery.
        (,, uint256 cap,,,,) = debt.basket();
        assertEq(debt.windowQuota(), cap);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (A-D-09) — burnAgainstBadDebt
    // -----------------------------------------------------------------

    /// @notice Sanity that the wired Auction can forward CDT here and that
    ///         the burn decrements `cdt_minted`.
    // T3 (owner ruling 2026-07-16): `burnAgainstBadDebt` is now a PURE supply
    // burn — bad-debt principal retires at ABSORPTION (via Cdp.decreaseOutstanding),
    // not at auction recovery, so `cdt_minted` is NOT decremented here (that would
    // double-count against the close-time retirement).
    function test_BurnAgainstBadDebt_BurnsSupply_LeavesMintedUnchanged() public {
        address AUCTION = address(0xAEC0);

        // Seed a non-zero outstanding to show it is LEFT UNCHANGED by the burn.
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(seeded));

        // Phase O Stream 3.A — wire auction + revDist via `initialize`.
        vm.prank(OWNER);
        seeded.initialize(AUCTION, REVDIST);
        assertEq(seeded.auctionContract(), AUCTION);

        // Mint CDT to the (mock) Auction and approve the Debt contract to pull.
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.mint(AUCTION, 100e18);
        vm.prank(AUCTION);
        cdt.approve(address(seeded), 100e18);

        uint256 auctionBalBefore = cdt.balanceOf(AUCTION);
        uint256 supplyBefore = cdt.totalSupply();

        vm.prank(AUCTION);
        seeded.burnAgainstBadDebt(40e18);

        // (a) CDT pulled out of the auction and total supply decremented (burn happens).
        assertEq(cdt.balanceOf(AUCTION), auctionBalBefore - 40e18);
        assertEq(cdt.totalSupply(), supplyBefore - 40e18);
        // (b) T3: `cdt_minted` is UNCHANGED — the principal was already retired at
        //     absorption; this burn only reduces circulating supply.
        (uint256 minted,,,,,,) = seeded.basket();
        assertEq(minted, 1_000e18);
    }

    function test_BurnAgainstBadDebt_RevertsWhenAuctionUnset() public {
        // `auctionContract == address(0)` on the default fixture.
        vm.expectRevert(Debt.AuctionNotSet.selector);
        debt.burnAgainstBadDebt(1);
    }

    function test_BurnAgainstBadDebt_OnlyAuction() public {
        // Phase O Stream 3.A — build a fresh Debt with the auction wired.
        address AUCTION = address(0xAEC0);
        Debt d2 = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), _emptyBasket(), 1e17);
        vm.prank(OWNER);
        d2.initialize(AUCTION, REVDIST);
        vm.prank(BOB);
        vm.expectRevert(Debt.NotAuction.selector);
        d2.burnAgainstBadDebt(1);
    }

    function test_BurnAgainstBadDebt_ZeroIsNoop() public {
        address AUCTION = address(0xAEC0);
        Debt d2 = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), _emptyBasket(), 1e17);
        vm.prank(OWNER);
        d2.initialize(AUCTION, REVDIST);
        vm.prank(AUCTION);
        d2.burnAgainstBadDebt(0);
        (uint256 minted,,,,,,) = d2.basket();
        assertEq(minted, 0);
    }

    // T3: a burn larger than `cdt_minted` no longer clamps the counter — it does
    // not touch it at all (pure supply burn). The satSub now lives in
    // `decreaseOutstanding` (see reconciliation tests).
    function test_BurnAgainstBadDebt_LargeBurn_LeavesMintedUnchanged() public {
        address AUCTION = address(0xAEC0);

        // Seed a small outstanding to show a larger burn leaves it untouched.
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 10e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        Debt seeded = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(seeded));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(seeded));
        vm.prank(OWNER);
        seeded.initialize(AUCTION, REVDIST);

        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.mint(AUCTION, 100e18);
        vm.prank(AUCTION);
        cdt.approve(address(seeded), 100e18);

        // T3: burn MORE than cdt_minted — the counter is NOT touched (pure supply
        // burn), so it stays at its seeded value regardless of burn size.
        vm.prank(AUCTION);
        seeded.burnAgainstBadDebt(50e18);
        (uint256 minted,,,,,,) = seeded.basket();
        assertEq(minted, 10e18);
    }

    // -----------------------------------------------------------------
    // T3 — decreaseOutstanding: the SOLE decrementer of `cdt_minted`
    // (mintBorrow is the sole incrementer). `Cdp.creditMinted()` is a view over
    // this counter. These pin the accounting primitive directly.
    // -----------------------------------------------------------------

    function _seededDebt(uint256 mintedSeed) internal returns (Debt d) {
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: mintedSeed,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        d = new Debt(OWNER, GOV, CDP, IERC20(address(cdt)), initial, 1e17);
        // `decreaseOutstanding` is pure bookkeeping (no mint/burn) — no roles needed.
    }

    function test_DecreaseOutstanding_DecrementsAndEmits() public {
        Debt d = _seededDebt(1_000e18);
        vm.expectEmit(false, false, false, true, address(d));
        emit Debt.DebtRetired(400e18, 600e18);
        vm.prank(CDP);
        d.decreaseOutstanding(400e18);
        (uint256 minted,,,,,,) = d.basket();
        assertEq(minted, 600e18);
    }

    function test_DecreaseOutstanding_OnlyCdp() public {
        Debt d = _seededDebt(1_000e18);
        vm.prank(BOB);
        vm.expectRevert(Debt.NotCdp.selector);
        d.decreaseOutstanding(1);
    }

    function test_DecreaseOutstanding_SaturatesOnExcess() public {
        Debt d = _seededDebt(10e18);
        vm.prank(CDP);
        d.decreaseOutstanding(50e18); // more than outstanding — clamps, no underflow
        (uint256 minted,,,,,,) = d.basket();
        assertEq(minted, 0);
    }

    function test_DecreaseOutstanding_ZeroNoop() public {
        Debt d = _seededDebt(10e18);
        vm.prank(CDP);
        d.decreaseOutstanding(0);
        (uint256 minted,,,,,,) = d.basket();
        assertEq(minted, 10e18);
    }

    // Core reconciliation: `cdt_minted` nets across repeated retirements from a
    // genesis baseline (the pre-T3 bug was that retirement never decremented it).
    function test_DecreaseOutstanding_MultiCall_NetsFromGenesis() public {
        Debt d = _seededDebt(1_000e18);
        vm.startPrank(CDP);
        d.decreaseOutstanding(100e18);
        d.decreaseOutstanding(250e18);
        d.decreaseOutstanding(50e18);
        vm.stopPrank();
        (uint256 minted,,,,,,) = d.basket();
        assertEq(minted, 1_000e18 - 400e18); // 600e18 net outstanding
    }
}
