// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {CdpInternal} from "./lib/CdpInternal.sol";
import {DebtInvariants} from "./invariants/DebtInvariants.sol";
/// @title  Debt
/// @notice Solidity port of `specs/quint/organs/debt.qnt`. System-wide CDT
///         debt accounting, pending_revenue accumulation from interest
///         accrual, the daily borrow-flow window (Amendment 5), and the
///         circuit breaker.
/// @dev    Sole CDT minter for the protocol's borrow path. Holds the CDT
///         token's `MINTER_ROLE`. Called only by the CDP contract — the
///         `onlyCdp` modifier gates every state-changing entrypoint.
///         Per the port plan's runtime-invariant model, this contract has
///         no rate-assurance check (Debt holds no vault), so `DebtInvariants`
///         is invoked only from the Foundry handler at
///         `test/invariants/DebtInvariants.t.sol`. The contract's
///         function-local preconditions (`require`-style checks) are what
///         keep the invariants holding at runtime.
contract Debt is MembraneAccessControl {
    // -----------------------------------------------------------------
    // State (mirrors quint/organs/debt.qnt:17-39)
    // -----------------------------------------------------------------

    struct Basket {
        uint256 cdt_minted; // outstanding borrowed CDT principal
        uint256 pending_revenue; // accrued interest, not yet sent to RevDist
        uint256 debt_cap; // governance-tunable ceiling on cdt_minted
        uint256 base_interest_rate; // DECIMAL_FRACTIONAL/yr; ≤ MAX_INTEREST_RATE_BPS
        uint64 last_accrued; // last time AccrueInterest ran
        bool circuit_breaker; // governance trip — read by external callers
        /// @dev Mirrors Rust `Basket.distribute_revenue`
        ///      (membrane-core contracts/cdp/src/state.rs). When TRUE, the
        ///      interest portion of a repayment is forwarded to the
        ///      RevenueDistributor as REAL CDT; when FALSE it is burned
        ///      outright (Rust `credit_burn_rev_msg`, positions.rs:3683-3812).
        ///      Forced TRUE at construction; governance flips it through
        ///      `_applyConfigChange(bytes32("debt.distribute_revenue"))`.
        bool distribute_revenue;
    }

    struct BorrowWindow {
        uint64 window_start; // 0 means "fresh" — first MintBorrow rolls the window
        uint256 minted_at_window_start; // basket.cdt_minted at window roll
        // R92: NET growth of `cdt_minted` since the window roll, as of the
        // last mint. It was the gross sum of mints. `windowNetMinted()` is the
        // live value (a repayment lowers it without a write here).
        uint256 minted_in_window;
    }

    /// @dev GAS (N3a) — PACKED STORAGE IMAGE of `Basket` plus the former
    ///      top-level `borrow_limit_pct`. Same values, same semantics, fewer
    ///      slots: `base_interest_rate`, `last_accrued`, `borrow_limit_pct`
    ///      and the two flags share ONE slot (26 of 32 bytes), so the
    ///      `_checkInvariants()` config snapshot costs 1 cold SLOAD instead
    ///      of 3.
    ///
    ///      BOTH narrowings are already guaranteed by a PRE-EXISTING cap, so
    ///      no accepted input range moves:
    ///        * `base_interest_rate <= MAX_INTEREST_RATE_BPS` (1e18 < 2^64) —
    ///          checked in the constructor and in
    ///          `_applyConfigChange("debt.base_interest_rate")`;
    ///        * `borrow_limit_pct  <= MAX_DAILY_BORROW_PCT` (1e17 < 2^64) —
    ///          checked in the constructor and in
    ///          `_applyConfigChange("debt.borrow_limit_pct")`.
    ///      Both entrypoints still TAKE and DECODE a full `uint256` and still
    ///      revert on exactly the same inputs; the `uint64` cast happens only
    ///      after the cap check has passed.
    ///
    ///      The EXTERNAL SURFACE is unchanged: `basket()` and
    ///      `borrow_limit_pct()` below are hand-written getters with exactly
    ///      the signatures (names, types, order, mutability) that the
    ///      auto-getters of `Basket public basket` / `uint256 public
    ///      borrow_limit_pct` had. `Basket` itself is UNTOUCHED because it is
    ///      also the constructor's argument type.
    struct BasketStore {
        uint256 cdt_minted;
        uint256 pending_revenue;
        uint256 debt_cap;
        uint64 base_interest_rate;
        uint64 last_accrued;
        // Static daily borrow-flow limit per spec amendment 5.
        // `<= MAX_DAILY_BORROW_PCT`. Enforced both at config-write and runtime.
        uint64 borrow_limit_pct;
        bool circuit_breaker;
        bool distribute_revenue;
    }

    BasketStore internal _basket;
    BorrowWindow public borrowWindow;

    /// @notice The debt basket. ABI-identical to the auto-getter it replaces.
    function basket()
        external
        view
        returns (
            uint256 cdt_minted,
            uint256 pending_revenue,
            uint256 debt_cap,
            uint256 base_interest_rate,
            uint64 last_accrued,
            bool circuit_breaker,
            bool distribute_revenue
        )
    {
        BasketStore storage b = _basket;
        return (
            b.cdt_minted,
            b.pending_revenue,
            b.debt_cap,
            b.base_interest_rate,
            b.last_accrued,
            b.circuit_breaker,
            b.distribute_revenue
        );
    }

    /// @notice Static daily borrow-flow limit per spec amendment 5.
    /// @dev    ABI-identical to the auto-getter it replaces.
    function borrow_limit_pct() external view returns (uint256) {
        return _basket.borrow_limit_pct;
    }

    /// @notice The CDP contract. Sole authorized caller of state-changing entrypoints.
    address public immutable cdpContract;

    /// @notice The CDT ERC20. This contract holds MINTER_ROLE on it.
    IERC20 public immutable cdt;

    /// @notice T3: the genesis (deploy-time) `cdt_minted` baseline — CDT
    ///         outstanding at construction that is NOT backed by any live CDP
    ///         position (migration/seed). Constant for the contract's life
    ///         (`cdt_minted` only moves via position borrow/retire afterwards).
    ///         `positionDebtOutstanding()` nets it out so position-only debt
    ///         (== Rust `total_all_debt()`) can be read for the fixed-rate cap
    ///         and the differential `credit_minted` view. Production deploys
    ///         seed `cdt_minted = 0`, so this is 0 there and everything collapses
    ///         to a single value.
    uint256 public immutable genesisCdtMinted;

    /// @notice The Revenue Distributor address. Wiring/reference only — this
    ///         contract no longer mints to it (the CDP forwards the real
    ///         repaid CDT directly; see `settleRevenue`).
    address public revenueDistributor;

    /// @notice REMEDIATION (A-D-09): the Auction contract — the only address
    ///         authorised to call `burnAgainstBadDebt`. Default `address(0)`
    ///         disables the forward-to-debt-burn path; in that mode the
    ///         Auction continues to hold the applied CDT (legacy behaviour,
    ///         pre-A-D-09). Set via `setAuction(address)`.
    address public auctionContract;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotCdp();
    error NotAuction();
    error ZeroAmount();
    error ZeroElapsed();
    error DebtCapExceeded(uint256 attempted, uint256 cap);
    error DailyQuotaExceeded(uint256 attempted, uint256 quota);
    error InterestRateAboveCap(uint256 attempted, uint256 cap);
    error BorrowLimitAboveCap(uint256 attempted, uint256 cap);
    error CircuitBreakerTripped();
    error UnknownConfigField(bytes32 fieldId);
    error RevenueDistributorNotSet();
    error NotRevenueDistributor();
    error AuctionNotSet();

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_debt_under_cap();
    error InvariantViolation_inv_interest_rate_capped();
    error InvariantViolation_inv_borrow_limit_pct_capped();
    error InvariantViolation_inv_minted_in_window_under_quota();
    error InvariantViolation_inv_window_wellformed();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_DBT();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    /// @notice A per-position interest accrual has been booked into
    ///         `basket.pending_revenue` by the CDP.
    event InterestAccrued(uint256 amount, uint256 pendingRevenue);
    /// @notice Revenue collected from a real repayment has been drawn down
    ///         off `basket.pending_revenue`. `requested` may exceed `settled`
    ///         when the ledger has already been drained (saturating).
    event RevenueSettled(uint256 requested, uint256 settled, uint256 pendingRevenue);
    event BorrowMinted(address indexed recipient, uint256 amount);
    event WindowRolled(uint64 windowStart, uint256 mintedAtWindowStart);
    event CircuitBreakerSet(bool tripped);
    event DistributeRevenueSet(bool distribute);
    event RevenueDistributorUpdated(address previous, address current);
    event AuctionUpdated(address previous, address current);
    /// @notice REMEDIATION (A-D-09): emitted whenever the Auction forwards
    ///         applied CDT here to be burned against `cdt_minted`. Indexed by
    ///         the asset key so subscribers can correlate the burn back to the
    ///         specific bad-debt allocation.
    event BadDebtBurned(uint256 amount);

    /// @notice T3 (single-source-of-truth): emitted when Cdp retires outstanding
    ///         principal (repay / close / liquidation settlement / bad-debt
    ///         writeoff). `cdt_minted` is the sole debt counter; `Cdp.creditMinted()`
    ///         is a view over it, so this is the one write for a debt reduction.
    event DebtRetired(uint256 amount, uint256 newOutstanding);

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    modifier onlyCdp() {
        if (msg.sender != cdpContract) revert NotCdp();
        _;
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(
        address owner_,
        address governance_,
        address cdpContract_,
        IERC20 cdt_,
        Basket memory initial,
        uint256 limitPct
    ) {
        _initAccessControl(owner_, governance_);
        if (cdpContract_ == address(0)) revert ZeroAmount();
        if (address(cdt_) == address(0)) revert ZeroAmount();
        if (limitPct > MembraneConstants.MAX_DAILY_BORROW_PCT) {
            revert BorrowLimitAboveCap(limitPct, MembraneConstants.MAX_DAILY_BORROW_PCT);
        }
        if (initial.base_interest_rate > MembraneConstants.MAX_INTEREST_RATE_BPS) {
            revert InterestRateAboveCap(initial.base_interest_rate, MembraneConstants.MAX_INTEREST_RATE_BPS);
        }

        cdpContract = cdpContract_;
        cdt = cdt_;
        genesisCdtMinted = initial.cdt_minted;
        // Field-by-field because storage is the packed `BasketStore` image of
        // the `Basket` the deployer passes. Same final state as the former
        // `basket = initial;`.
        _basket.cdt_minted = initial.cdt_minted;
        _basket.pending_revenue = initial.pending_revenue;
        _basket.debt_cap = initial.debt_cap;
        // Safe: the cap check above already rejected anything above 1e18.
        _basket.base_interest_rate = uint64(initial.base_interest_rate);
        _basket.last_accrued = initial.last_accrued;
        _basket.circuit_breaker = initial.circuit_breaker;
        // `distribute_revenue` defaults TRUE regardless of what the deployer
        // passed in `initial` — the Rust instantiate hard-codes it on
        // (membrane-core contracts/cdp/src/contract.rs, basket construction),
        // and a FALSE deploy would silently burn all interest revenue.
        // Governance can flip it afterwards via `debt.distribute_revenue`.
        _basket.distribute_revenue = true;
        // Safe: the cap check above already rejected anything above 1e17.
        _basket.borrow_limit_pct = uint64(limitPct);
        borrowWindow = BorrowWindow({
            window_start: uint64(block.timestamp),
            minted_at_window_start: initial.cdt_minted,
            minted_in_window: 0
        });
    }

    // -----------------------------------------------------------------
    // CDP-only state-changing entrypoints
    // -----------------------------------------------------------------

    /// @notice Book `amount` of ALREADY-COMPUTED per-position interest into
    ///         `basket.pending_revenue`.
    /// @dev    SINGLE-LEDGER RECONCILIATION. The prior aggregate form
    ///         (`accrueInterest(elapsed)`, which recomputed
    ///         `cdt_minted * base_rate * elapsed` here) was a SECOND,
    ///         independent interest ledger: it had no relationship to the
    ///         per-position `pending_interest` borrowers actually repay, and
    ///         `takeRevenue` MINTED fresh CDT against it. Rust books both
    ///         sides off the same per-position figure in one loop
    ///         (membrane-core contracts/cdp/src/rates.rs:1280
    ///         `total_pending += new_interest`, :1282
    ///         `position.pending_interest += new_interest`), so the CDP now
    ///         pushes exactly the per-position `discounted` value here and
    ///         `pending_revenue == Σ pending_interest` holds by construction.
    /// @dev    Zero `amount` is a NO-OP, not a revert: a position with no rate
    ///         segments (or a fully-discounted one) accrues nothing, and the
    ///         CDP must be able to walk it without reverting the whole accrual.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function recordAccruedInterest(uint256 amount) external onlyCdp {
        if (amount == 0) return;
        _basket.pending_revenue += amount;
        _basket.last_accrued = uint64(block.timestamp);
        emit InterestAccrued(amount, _basket.pending_revenue);
        // NO `_checkInvariants()` here — deliberate, and not a coverage gap.
        // The Debt invariants read `cdt_minted`, `debt_cap`, the borrow
        // window, `base_interest_rate` and `borrow_limit_pct`; NONE of them
        // read `pending_revenue`. This function touches only
        // `pending_revenue` + `last_accrued`, so the check is provably
        // incapable of firing here. It matters because the CDP calls this
        // once PER POSITION inside `accrue(owner, ids[])` — a per-position
        // invariant sweep would be pure gas for zero detection. Every
        // function that does move invariant-bearing state still checks.
    }

    /// @notice Draw `amount` down off `basket.pending_revenue` — the
    ///         "revenue collected" hook. Called by the CDP when a borrower's
    ///         repayment actually pays the interest portion of their debt
    ///         (the CDT is forwarded to the RevenueDistributor or burned by
    ///         the CDP), and when bad-debt writeoff cancels `pending_interest`
    ///         that can now never be collected.
    /// @dev    Mirrors Rust `credit_burn_rev_msg`
    ///         (membrane-core contracts/cdp/src/positions.rs:3683-3812,
    ///         decrement at :3783) and the bad-debt cancellation at
    ///         contracts/cdp/src/contract.rs:909-919. Revenue is never MINTED
    ///         any more — it arrives at the distributor as real repaid CDT.
    /// @dev    Saturating: a repay racing a writeoff (both draining the same
    ///         booked interest) must not underflow.
    /// @return settled the amount actually taken off the ledger.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function settleRevenue(uint256 amount) external onlyCdp returns (uint256 settled) {
        if (amount == 0) return 0;
        uint256 prev = _basket.pending_revenue;
        _basket.pending_revenue = CdpInternal.satSub(prev, amount);
        settled = prev - _basket.pending_revenue;
        emit RevenueSettled(amount, settled, _basket.pending_revenue);
        // No `_checkInvariants()` — same reasoning as `recordAccruedInterest`:
        // `pending_revenue` is not an input to any Debt invariant.
    }

    /// @notice Mint `amount` CDT for `recipient` against the daily quota.
    /// @dev    Window rolls if expired; daily cap enforced;
    ///         `cdt_minted + amount ≤ debt_cap` enforced.
    /// @dev    R92 (board RESULT Q87; owner 2026-11-19: the daily mint limit
    ///         stays): the window is NET. The bound is
    ///         `cdt_minted + amount <= minted_at_window_start + quota`.
    ///         It was gross (`Σ mints in the window <= quota`), so one
    ///         transaction that borrowed the quota and repaid it closed
    ///         minting for everyone until the window rolled, at the cost of
    ///         gas. A mint that is repaid now uses nothing.
    ///         The upper side is unchanged: outstanding debt can never be more
    ///         than `minted_at_window_start + quota` inside one window.
    ///         KNOWN PROPERTY of a net bound: debt that others retire in the
    ///         window (repayment, liquidation, bad-debt write-off) gives the
    ///         same room back. The window bounds the growth of outstanding
    ///         debt. It does not bound the gross amount minted in a day.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function mintBorrow(address recipient, uint256 amount) external onlyCdp {
        if (amount == 0) revert ZeroAmount();
        if (_basket.circuit_breaker) revert CircuitBreakerTripped();

        // Roll the window if expired.
        if (block.timestamp >= uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S) {
            borrowWindow = BorrowWindow({
                window_start: uint64(block.timestamp),
                minted_at_window_start: _basket.cdt_minted,
                minted_in_window: 0
            });
            emit WindowRolled(borrowWindow.window_start, borrowWindow.minted_at_window_start);
        }

        uint256 quota = _windowQuota();
        uint256 newMinted = _basket.cdt_minted + amount;
        // R92: net growth of outstanding debt since the window opened.
        uint256 newWindow = _netSince(newMinted, borrowWindow.minted_at_window_start);
        if (newWindow > quota) revert DailyQuotaExceeded(newWindow, quota);

        if (newMinted > _basket.debt_cap) revert DebtCapExceeded(newMinted, _basket.debt_cap);

        _basket.cdt_minted = newMinted;
        borrowWindow.minted_in_window = newWindow;

        Tokenfactory.mint(cdt, recipient, amount);
        emit BorrowMinted(recipient, amount);
        _checkInvariants();
    }

    // NOTE: `takeRevenue()` DELETED. It minted fresh CDT to the
    //       RevenueDistributor against the notional `pending_revenue`
    //       accumulator — a mint the Rust reference never performs
    //       (`take_revenue` there is a plain `BankMsg::Send` of already-held
    //       funds, membrane-core contracts/cdp/src/contract.rs:441-452).
    //       Interest revenue now reaches the distributor as REAL CDT paid by
    //       borrowers in `Cdp.repay`, and `settleRevenue` draws the ledger
    //       down to match.

    /// @notice REMEDIATION (A-D-09): burn CDT forwarded by the Auction against
    ///         outstanding `cdt_minted`. The Auction calls this from
    ///         `fulfillBadDebt` once it has gathered the applied CDT from the
    ///         payer — the CDT is pulled from `msg.sender` (the Auction),
    ///         burned, and `cdt_minted` is decremented (saturating-sub so a
    ///         residual cascade race never underflows).
    /// @dev    Auth: `msg.sender == auctionContract`. Default `address(0)`
    ///         keeps the function shut so legacy deploys (no Auction wired)
    ///         continue to hold CDT inside the Auction — pre-A-D-09
    ///         behaviour.
    /// @dev    `cdt` requires both MINTER_ROLE (for mintBorrow / takeRevenue)
    ///         AND BURNER_ROLE (for this path). Production deploys MUST grant
    ///         BURNER_ROLE on the CDT token to this contract before wiring
    ///         the auction.
    /// @custom:cite BAD_DEBT_WATERFALL.md §2.3 — applied CDT is destroyed
    ///         against outstanding principal once Disco's pool is closed.
    /// @param amount CDT amount to pull from the Auction and burn.
    // REENTRANCY: intra-protocol callback gated by onlyAuction; nonReentrant
    // would deadlock the bad-debt cascade (Auction → Debt → return → Auction).
    function burnAgainstBadDebt(uint256 amount) external {
        if (auctionContract == address(0)) revert AuctionNotSet();
        if (msg.sender != auctionContract) revert NotAuction();
        if (amount == 0) return;
        // [STEP 1: pull the applied CDT from the Auction.
        //          The Auction holds CDT on `fulfillBadDebt` settlement; this
        //          call moves it here BEFORE the burn so the burn-from is
        //          this contract (which holds the BURNER_ROLE).]
        Tokenfactory.pull(cdt, msg.sender, address(this), amount);
        // [STEP 2: burn the CDT against the system supply.
        //          The token's BURNER_ROLE is held by this contract.]
        Tokenfactory.burn(cdt, address(this), amount);
        // [STEP 3: PURE SUPPLY burn — NO `cdt_minted` decrement here.
        //          Protocol-owner ruling (2026-07-16): bad-debt principal
        //          retires at ABSORPTION time (reserve/revenue/tranche capital
        //          pays the bad debt when the position closes, via
        //          `Cdp.decreaseOutstanding`), NOT at auction recovery. This
        //          replaces the prior BAD_DEBT_WATERFALL.md §2.3 "destroy
        //          against outstanding principal at auction" model. Auction
        //          recovery here reduces CIRCULATING CDT supply but the debt was
        //          already retired at close — decrementing `cdt_minted` again
        //          would double-count against that close-time retirement.]
        emit BadDebtBurned(amount);
        _checkInvariants();
    }

    /// @notice T3 single-source-of-truth: retire `amount` of outstanding CDT
    ///         principal. `cdt_minted` is the SOLE debt counter — `mintBorrow`
    ///         is the only incrementer, this is the only decrementer, and
    ///         `Cdp.creditMinted()` is a view over it. Cdp calls this for every
    ///         debt reduction it orchestrates: repay, close, venue recall,
    ///         blacklist settlement, liquidation settlement, and bad-debt
    ///         writeoff. Fixes the pre-T3 defect where `cdt_minted` only fell on
    ///         the Auction path, so it ratcheted up and corrupted the interest
    ///         base (:167) and `debt_cap` ceiling (:315).
    /// @dev    Saturating so a repay racing a bad-debt writeoff never underflows.
    ///         R92: the daily mint window is NET (`mintBorrow`), so a
    ///         decrease here gives its room back to the window. This function
    ///         still writes nothing to `borrowWindow`: the window reads
    ///         `cdt_minted` at the next mint.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade.
    /// @dev PROPOSAL D10 (gas): NO `_checkInvariants()` here — the same
    ///      reasoning `recordAccruedInterest` and `settleRevenue` already use,
    ///      applied to the decrease-only path. This function mutates exactly
    ///      ONE field, `_basket.cdt_minted`, and only ever downwards
    ///      (`satSub`). Predicate by predicate, against
    ///      `contracts/invariants/DebtInvariants.sol`:
    ///        * `inv_debt_under_cap` (`cdt_minted <= debt_cap`) — `debt_cap` is
    ///          untouched and `cdt_minted` only falls, so a decrease moves the
    ///          predicate TOWARDS satisfaction and can never newly break it.
    ///        * `inv_interest_rate_capped` (`base_interest_rate <= 1e18`) and
    ///          `inv_borrow_limit_pct_capped` (`borrow_limit_pct <= 1e18`) —
    ///          config-only; neither field is read or written here.
    ///        * `inv_minted_in_window_under_quota`
    ///          (net growth since the window opened `<= _windowQuota()`, R92)
    ///          — the net growth is `cdt_minted - minted_at_window_start`
    ///          floored at 0, so a decrease of `cdt_minted` moves it TOWARDS
    ///          satisfaction. `_windowQuota()` reads only
    ///          `borrowWindow.minted_at_window_start`, `_basket.borrow_limit_pct`
    ///          and, on the zero-start carve-out, `_basket.debt_cap` — none of
    ///          which this function writes. `cdt_minted` is NOT an input to the
    ///          quota, so shrinking it cannot shrink the bound.
    ///        * `inv_window_wellformed`
    ///          (`window_start <= window_start + DAILY_WINDOW_S`) — depends on
    ///          `borrowWindow.window_start` only.
    ///        * `inv_no_unilateral_capital_loss_path_DBT` — the conjunction of
    ///          the first three, so it inherits their argument.
    ///      Every predicate is therefore either monotone-safe or independent of
    ///      the only field written. NONE is kept. Mint-side checks
    ///      (`mintBorrow`, `_applyConfigChange`, the admin setters) are
    ///      untouched.
    function decreaseOutstanding(uint256 amount) external onlyCdp {
        if (amount == 0) return;
        _basket.cdt_minted = CdpInternal.satSub(_basket.cdt_minted, amount);
        emit DebtRetired(amount, _basket.cdt_minted);
    }

    /// @notice T3: POSITION-ONLY outstanding debt = `cdt_minted − genesis`.
    ///         Equals the Rust `credit_asset.total_all_debt()` (segment sum, no
    ///         genesis) and reproduces the pre-T3 `Cdp.creditMinted` field
    ///         exactly (`Σ borrow − Σ retire`). Used by the fixed-rate aggregate
    ///         cap denominator and the differential `credit_minted` view so both
    ///         stay parity-correct even if `genesis > 0`. In production
    ///         (`genesis == 0`) this equals `cdt_minted`.
    function positionDebtOutstanding() external view returns (uint256) {
        return _basket.cdt_minted > genesisCdtMinted ? _basket.cdt_minted - genesisCdtMinted : 0;
    }

    // -----------------------------------------------------------------
    // Owner-only / governance-only / timelocked admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. The legacy `setRevenueDistributor` /
    ///         `setAuction` setters were deleted.
    /// @dev    Args alphabetical. REQUIRED: `revenueDistributor_`.
    ///         OPTIONAL (may be `address(0)`): `auction_` — legacy mode,
    ///         the Auction will continue to hold CDT post-`fulfillBadDebt`.
    function initialize(address auction_, address revenueDistributor_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (revenueDistributor_ == address(0)) revert ZeroAmount();

        address prevRevDist = revenueDistributor;
        revenueDistributor = revenueDistributor_;
        emit RevenueDistributorUpdated(prevRevDist, revenueDistributor_);

        address prevAuction = auctionContract;
        auctionContract = auction_;
        emit AuctionUpdated(prevAuction, auction_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    /// @notice Trip the circuit breaker. Governance-only.
    function tripCircuitBreaker(bool tripped) external onlyGovernance {
        _basket.circuit_breaker = tripped;
        emit CircuitBreakerSet(tripped);
        _checkInvariants();
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("debt.debt_cap")) {
            uint256 newCap = abi.decode(newValue, (uint256));
            // Cannot drop the cap below outstanding minted CDT — would
            // immediately violate `inv_debt_under_cap`. Reject at config-write.
            if (newCap < _basket.cdt_minted) revert DebtCapExceeded(_basket.cdt_minted, newCap);
            _basket.debt_cap = newCap;
        } else if (fieldId == bytes32("debt.base_interest_rate")) {
            uint256 r = abi.decode(newValue, (uint256));
            if (r > MembraneConstants.MAX_INTEREST_RATE_BPS) {
                revert InterestRateAboveCap(r, MembraneConstants.MAX_INTEREST_RATE_BPS);
            }
            // Safe: the cap check above already rejected anything above 1e18.
            _basket.base_interest_rate = uint64(r);
        } else if (fieldId == bytes32("debt.borrow_limit_pct")) {
            uint256 p = abi.decode(newValue, (uint256));
            if (p > MembraneConstants.MAX_DAILY_BORROW_PCT) {
                revert BorrowLimitAboveCap(p, MembraneConstants.MAX_DAILY_BORROW_PCT);
            }
            // Safe: the cap check above already rejected anything above 1e17.
            _basket.borrow_limit_pct = uint64(p);
        } else if (fieldId == bytes32("debt.distribute_revenue")) {
            // Mirrors Rust `Basket.distribute_revenue`. FALSE makes the CDP
            // burn the interest portion of every repayment outright instead
            // of forwarding it to the RevenueDistributor
            // (membrane-core contracts/cdp/src/positions.rs:3683-3812).
            bool d = abi.decode(newValue, (bool));
            _basket.distribute_revenue = d;
            emit DistributeRevenueSet(d);
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @dev Post-op runtime invariant guard. Cheap predicates only.
    ///      Called as the LAST line of every state-changing external
    ///      function per the PHASE-N1 directive. All predicates are
    ///      ≤ a few SLOADs — no iteration.
    function _checkInvariants() private view {
        DebtInvariants.Basket memory b = DebtInvariants.Basket({
            cdt_minted: _basket.cdt_minted,
            debt_cap: _basket.debt_cap,
            // R92: the LIVE net growth, not the value stored at the last mint.
            minted_in_window: _netSince(_basket.cdt_minted, borrowWindow.minted_at_window_start),
            window_quota: _windowQuota(),
            window_start: uint256(borrowWindow.window_start),
            window_end: uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S
        });
        DebtInvariants.Config memory c = DebtInvariants.Config({
            owner: owner,
            governance: governance,
            interest_rate: _basket.base_interest_rate,
            borrow_limit_pct: _basket.borrow_limit_pct
        });

        if (!DebtInvariants.inv_debt_under_cap(b)) {
            revert InvariantViolation_inv_debt_under_cap();
        }
        if (!DebtInvariants.inv_interest_rate_capped(c)) {
            revert InvariantViolation_inv_interest_rate_capped();
        }
        if (!DebtInvariants.inv_borrow_limit_pct_capped(c)) {
            revert InvariantViolation_inv_borrow_limit_pct_capped();
        }
        if (!DebtInvariants.inv_minted_in_window_under_quota(b)) {
            revert InvariantViolation_inv_minted_in_window_under_quota();
        }
        if (!DebtInvariants.inv_window_wellformed(b)) {
            revert InvariantViolation_inv_window_wellformed();
        }
        if (!DebtInvariants.inv_no_unilateral_capital_loss_path_DBT(b, c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_DBT();
        }
        // NOTE: inv_accrued_interest_formula is tagged `expensive` (replays
        // the accrual formula) — skipped per PHASE-N1 budget.
    }

    /// @notice The daily quota under the current window — `minted_at_window_start * borrow_limit_pct / 1e18`.
    function _windowQuota() internal view returns (uint256) {
        // L1: genesis carve-out. The quota is `minted_at_window_start * pct`, so
        // when the basket has zero outstanding CDT at a window boundary (fresh
        // deploy, or fully repaid exactly at a roll) the quota is 0 and EVERY
        // mint reverts forever — `cdt_minted` can never grow, so the deadlock is
        // self-sustaining with no on-chain recovery. When the window opened with
        // zero minted, fall back to `debt_cap` (mints are still hard-bounded by
        // the debt-cap check in `mintBorrow`) so borrowing can bootstrap.
        if (borrowWindow.minted_at_window_start == 0) {
            return _basket.debt_cap;
        }
        return MembraneMath.mulRatio(
            borrowWindow.minted_at_window_start, _basket.borrow_limit_pct, MembraneConstants.DECIMAL_FRACTIONAL
        );
    }

    function windowQuota() external view returns (uint256) {
        return _windowQuota();
    }

    /// @dev R92: growth of `minted` over `start`, floored at 0.
    function _netSince(uint256 minted, uint256 start) internal pure returns (uint256) {
        return minted > start ? minted - start : 0;
    }

    /// @notice R92: net growth of outstanding debt since the current window
    ///         opened, floored at 0. This is what the daily quota bounds. It
    ///         falls when debt is retired. (The window itself rolls only at a
    ///         mint, so after 24 hours this still reads the old window.)
    function windowNetMinted() external view returns (uint256) {
        return _netSince(_basket.cdt_minted, borrowWindow.minted_at_window_start);
    }

    function windowEnd() external view returns (uint64) {
        return uint64(uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S);
    }
}
