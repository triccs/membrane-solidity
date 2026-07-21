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
    }

    struct BorrowWindow {
        uint64 window_start; // 0 means "fresh" — first MintBorrow rolls the window
        uint256 minted_at_window_start; // basket.cdt_minted at window roll
        uint256 minted_in_window; // sum of mints since window roll
    }

    Basket public basket;
    BorrowWindow public borrowWindow;
    /// @notice Static daily borrow-flow limit per spec amendment 5.
    /// @dev    `<= MAX_DAILY_BORROW_PCT`. Enforced both at config-write and runtime.
    uint256 public borrow_limit_pct;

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

    /// @notice The Revenue Distributor address. Receives the freshly-minted
    ///         CDT for every accrued-interest drain.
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

    event InterestAccrued(uint256 elapsed, uint256 delta);
    event BorrowMinted(address indexed recipient, uint256 amount);
    event RevenueTaken(uint256 amount, address indexed recipient);
    event WindowRolled(uint64 windowStart, uint256 mintedAtWindowStart);
    event CircuitBreakerSet(bool tripped);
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
        basket = initial;
        borrow_limit_pct = limitPct;
        borrowWindow = BorrowWindow({
            window_start: uint64(block.timestamp),
            minted_at_window_start: initial.cdt_minted,
            minted_in_window: 0
        });
    }

    // -----------------------------------------------------------------
    // CDP-only state-changing entrypoints
    // -----------------------------------------------------------------

    /// @notice Accrue interest on outstanding CDT principal.
    /// @dev    `delta = principal * rate * elapsed / SECONDS_PER_YEAR`,
    ///         floor-rounded. Lean theorem `InterestAccrual.accrued_additive`
    ///         proves this is sub-additive over disjoint intervals.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function accrueInterest(uint256 elapsed) external onlyCdp {
        if (elapsed == 0) revert ZeroElapsed();
        uint256 delta = MembraneMath.accrueInterest(basket.cdt_minted, basket.base_interest_rate, elapsed);
        basket.pending_revenue += delta;
        basket.last_accrued = uint64(block.timestamp);
        emit InterestAccrued(elapsed, delta);
        _checkInvariants();
    }

    /// @notice Mint `amount` CDT for `recipient` against the daily quota.
    /// @dev    Window rolls if expired; daily cap enforced;
    ///         `cdt_minted + amount ≤ debt_cap` enforced.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function mintBorrow(address recipient, uint256 amount) external onlyCdp {
        if (amount == 0) revert ZeroAmount();
        if (basket.circuit_breaker) revert CircuitBreakerTripped();

        // Roll the window if expired.
        if (block.timestamp >= uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S) {
            borrowWindow = BorrowWindow({
                window_start: uint64(block.timestamp),
                minted_at_window_start: basket.cdt_minted,
                minted_in_window: 0
            });
            emit WindowRolled(borrowWindow.window_start, borrowWindow.minted_at_window_start);
        }

        uint256 quota = _windowQuota();
        uint256 newWindow = borrowWindow.minted_in_window + amount;
        if (newWindow > quota) revert DailyQuotaExceeded(newWindow, quota);

        uint256 newMinted = basket.cdt_minted + amount;
        if (newMinted > basket.debt_cap) revert DebtCapExceeded(newMinted, basket.debt_cap);

        basket.cdt_minted = newMinted;
        borrowWindow.minted_in_window = newWindow;

        Tokenfactory.mint(cdt, recipient, amount);
        emit BorrowMinted(recipient, amount);
        _checkInvariants();
    }

    /// @notice Drain accrued interest; mint that CDT to RevDist.
    /// @dev    Mirrors Quint TakeRevenue. The `pending_revenue` is notional
    ///         (interest accrual increments the bookkeeping but no CDT is
    ///         minted at accrual time); this function realizes the mint.
    ///
    ///         AUTH — RevenueDistributor, NOT the CDP. The Rust source
    ///         (contracts/cdp/src/contract.rs:411-457) validates
    ///         `info.sender == config.revenue_distributor`; the pull side is
    ///         the auto-pull at the top of `RevenueDistributor.distribute`
    ///         (mirroring Rust's distribution flow, which calls
    ///         take_revenue_from_basket internally — there is no standalone
    ///         pull entrypoint by protocol-owner ruling 2026-07-12, no
    ///         governing DAO). The original port shipped `onlyCdp` here,
    ///         which — with no CDP call site — orphaned the whole
    ///         interest-revenue path (RDP-15 escalation, fixed 2026-07-12).
    /// @return drained amount of CDT minted to RevDist
    // REENTRANCY: intra-protocol callback gated to the RevenueDistributor; nonReentrant would deadlock the cascade
    function takeRevenue() external returns (uint256 drained) {
        if (revenueDistributor == address(0)) revert RevenueDistributorNotSet();
        if (msg.sender != revenueDistributor) revert NotRevenueDistributor();
        drained = basket.pending_revenue;
        basket.pending_revenue = 0;
        if (drained > 0) {
            Tokenfactory.mint(cdt, revenueDistributor, drained);
        }
        emit RevenueTaken(drained, revenueDistributor);
        _checkInvariants();
    }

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
    ///         Does NOT touch the daily mint window (that quota is an
    ///         intentionally-gross anti-mint-exploit bound).
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade.
    function decreaseOutstanding(uint256 amount) external onlyCdp {
        if (amount == 0) return;
        basket.cdt_minted = CdpInternal.satSub(basket.cdt_minted, amount);
        emit DebtRetired(amount, basket.cdt_minted);
        _checkInvariants();
    }

    /// @notice T3: POSITION-ONLY outstanding debt = `cdt_minted − genesis`.
    ///         Equals the Rust `credit_asset.total_all_debt()` (segment sum, no
    ///         genesis) and reproduces the pre-T3 `Cdp.creditMinted` field
    ///         exactly (`Σ borrow − Σ retire`). Used by the fixed-rate aggregate
    ///         cap denominator and the differential `credit_minted` view so both
    ///         stay parity-correct even if `genesis > 0`. In production
    ///         (`genesis == 0`) this equals `cdt_minted`.
    function positionDebtOutstanding() external view returns (uint256) {
        return basket.cdt_minted > genesisCdtMinted ? basket.cdt_minted - genesisCdtMinted : 0;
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
        basket.circuit_breaker = tripped;
        emit CircuitBreakerSet(tripped);
        _checkInvariants();
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("debt.debt_cap")) {
            uint256 newCap = abi.decode(newValue, (uint256));
            // Cannot drop the cap below outstanding minted CDT — would
            // immediately violate `inv_debt_under_cap`. Reject at config-write.
            if (newCap < basket.cdt_minted) revert DebtCapExceeded(basket.cdt_minted, newCap);
            basket.debt_cap = newCap;
        } else if (fieldId == bytes32("debt.base_interest_rate")) {
            uint256 r = abi.decode(newValue, (uint256));
            if (r > MembraneConstants.MAX_INTEREST_RATE_BPS) {
                revert InterestRateAboveCap(r, MembraneConstants.MAX_INTEREST_RATE_BPS);
            }
            basket.base_interest_rate = r;
        } else if (fieldId == bytes32("debt.borrow_limit_pct")) {
            uint256 p = abi.decode(newValue, (uint256));
            if (p > MembraneConstants.MAX_DAILY_BORROW_PCT) {
                revert BorrowLimitAboveCap(p, MembraneConstants.MAX_DAILY_BORROW_PCT);
            }
            borrow_limit_pct = p;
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
            cdt_minted: basket.cdt_minted,
            debt_cap: basket.debt_cap,
            minted_in_window: borrowWindow.minted_in_window,
            window_quota: _windowQuota(),
            window_start: uint256(borrowWindow.window_start),
            window_end: uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S
        });
        DebtInvariants.Config memory c = DebtInvariants.Config({
            owner: owner,
            governance: governance,
            interest_rate: basket.base_interest_rate,
            borrow_limit_pct: borrow_limit_pct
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
            return basket.debt_cap;
        }
        return MembraneMath.mulRatio(
            borrowWindow.minted_at_window_start, borrow_limit_pct, MembraneConstants.DECIMAL_FRACTIONAL
        );
    }

    function windowQuota() external view returns (uint256) {
        return _windowQuota();
    }

    function windowEnd() external view returns (uint64) {
        return uint64(uint256(borrowWindow.window_start) + MembraneConstants.DAILY_WINDOW_S);
    }
}
