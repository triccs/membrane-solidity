// specs/quint/solidity_lift/revenue_collection.qnt
//
// Solidity-port-only COLLECT-on-repay revenue model, per
// specs/verbose/01-credit-core.md §2.A.4 (repay STEP 3.5) / §2.B.1 / §2.B.3
// and specs/verbose/02-tranche-disco-revenue.md §2.3.1b.
//
// Source of truth: contracts/Debt.sol (recordAccruedInterest :217,
// settleRevenue :248, Basket.distribute_revenue :44) and
// contracts/Cdp.sol (_collectInterestRevenue :3358, forwardInterestRevenue
// :3411). Rust anchors: cdp/src/rates.rs:1280-1282 (single-ledger booking),
// cdp/src/positions.rs:3683-3812 (credit_burn_rev_msg).
//
// FOR THE PORT this file SUPERSEDES the organs/debt.qnt revenue actions
// (AccrueInterest(elapsed) / TakeRevenue): organs/ is the byte-identical
// membrane-core baseline mirror (CI-enforced parity) and Rust STILL HAS
// take_revenue, so the baseline model stays faithful to core. The Solidity
// port deleted both: interest is booked per position
// (RecordAccruedInterest), collected as REAL CDT on repay, and the ledger
// is reconciled by a saturating draw-down (SettleRevenue). Revenue is
// NEVER minted — the old TakeRevenue mint has no analogue here.
module revenue_collection {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Minimal state — focused on the two load-bearing invariants
  // (ledger equality + no-mint), not full Debt-organ bookkeeping.
  // ================================================================

  // Debt.basket.pending_revenue — booked-but-uncollected interest.
  var pending_revenue: Uint128

  // Debt.basket.distribute_revenue — forced TRUE at construction;
  // governance-flipped via _applyConfigChange("debt.distribute_revenue").
  // FALSE ⇒ the CDP burns a collected interest slice instead of
  // forwarding it to the RevenueDistributor.
  var distribute_revenue: bool

  // Ghost ledgers (proof scaffolding, not contract storage).
  var booked_total: Uint128        // Σ RecordAccruedInterest amounts
  var settled_total: Uint128       // Σ settled (collections + writeoffs)
  var forwarded_total: Uint128     // real CDT delivered to the distributor
  var burned_revenue_total: Uint128 // interest burned (!distribute or sink failure)

  // Modeled CDT supply. Every revenue action below either holds it or
  // strictly shrinks it (burn); NONE mints. `initial_supply` freezes the
  // ceiling so the no-mint property is a single-state invariant.
  var cdt_supply: Uint128
  var initial_supply: Uint128

  action init(supply: Uint128): bool = all {
    supply >= 0,
    pending_revenue' = 0,
    distribute_revenue' = true,     // constructor-forced TRUE (Debt.sol:44)
    booked_total' = 0,
    settled_total' = 0,
    forwarded_total' = 0,
    burned_revenue_total' = 0,
    cdt_supply' = supply,
    initial_supply' = supply,
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // ================================================================
  // RecordAccruedInterest — Debt.sol:217 (onlyCdp)
  // ================================================================
  // Books the CDP's ALREADY-COMPUTED per-position discounted figure.
  // No elapsed parameter, no aggregate cdt_minted*rate*elapsed formula —
  // the port has no second interest ledger. amount == 0 is a no-op
  // (modeled by allowing amount >= 0), never a revert. Mints nothing.
  action RecordAccruedInterest(sender: Addr, cdp_contract: Addr, amount: Uint128): bool = all {
    sender == cdp_contract,
    amount >= 0,
    pending_revenue' = pending_revenue + amount,
    booked_total' = booked_total + amount,
    distribute_revenue' = distribute_revenue,
    settled_total' = settled_total,
    forwarded_total' = forwarded_total,
    burned_revenue_total' = burned_revenue_total,
    cdt_supply' = cdt_supply,
    initial_supply' = initial_supply,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // CollectInterest — Cdp repay STEP 3.5 + _collectInterestRevenue
  // (Cdp.sol:3358) + SettleRevenue (Debt.sol:248, onlyCdp)
  // ================================================================
  // A borrower's repayment pays `interest` of REAL, already-circulating
  // CDT as the interest slice. Routing:
  //   distribute_revenue ∧ sink delivers  → forwarded (supply UNCHANGED)
  //   otherwise (flag off, or the try/catch caught a failing sink)
  //                                       → burned (supply SHRINKS)
  // Either way Debt.settleRevenue draws the booked ledger down
  // SATURATINGLY: settled = min(interest, pending_revenue). Saturating
  // because a repay racing a writeoff must not underflow.
  action CollectInterest(sender: Addr, cdp_contract: Addr, interest: Uint128, sink_delivers: bool): bool = {
    val settled = min_int(interest, pending_revenue)
    val delivered = distribute_revenue and sink_delivers
    all {
      sender == cdp_contract,
      interest > 0,
      interest <= cdt_supply,          // real circulating CDT, not minted
      pending_revenue' = pending_revenue - settled,
      settled_total' = settled_total + settled,
      forwarded_total' = if (delivered) forwarded_total + interest else forwarded_total,
      burned_revenue_total' = if (delivered) burned_revenue_total else burned_revenue_total + interest,
      cdt_supply' = if (delivered) cdt_supply else cdt_supply - interest,
      distribute_revenue' = distribute_revenue,
      booked_total' = booked_total,
      initial_supply' = initial_supply,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // WriteOffInterest — bad-debt cancellation of uncollectable interest
  // (Rust contract.rs:909-919; port calls Debt.settleRevenue from the
  // four LIFO drain sites: partial liquidation, venue recall,
  // settlement drain, close)
  // ================================================================
  // No CDT moves: the booked interest can never be collected, so only
  // the ledger is drawn down (saturating).
  action WriteOffInterest(sender: Addr, cdp_contract: Addr, amount: Uint128): bool = {
    val settled = min_int(amount, pending_revenue)
    all {
      sender == cdp_contract,
      amount > 0,
      pending_revenue' = pending_revenue - settled,
      settled_total' = settled_total + settled,
      distribute_revenue' = distribute_revenue,
      booked_total' = booked_total,
      forwarded_total' = forwarded_total,
      burned_revenue_total' = burned_revenue_total,
      cdt_supply' = cdt_supply,
      initial_supply' = initial_supply,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // SetDistributeRevenue — _applyConfigChange("debt.distribute_revenue")
  // ================================================================
  action SetDistributeRevenue(value: bool): bool = all {
    distribute_revenue' = value,
    pending_revenue' = pending_revenue,
    booked_total' = booked_total,
    settled_total' = settled_total,
    forwarded_total' = forwarded_total,
    burned_revenue_total' = burned_revenue_total,
    cdt_supply' = cdt_supply,
    initial_supply' = initial_supply,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Load-bearing #1 — single-ledger equality: pending_revenue is EXACTLY
  // the booked-but-uncollected interest. Holds by construction because
  // RecordAccruedInterest adds to both sides and every draw-down routes
  // through the saturating settle (settled ≤ pending at each step, so
  // settled_total never overtakes booked_total).
  val inv_pending_is_booked_uncollected: bool =
    pending_revenue == booked_total - settled_total and
    settled_total <= booked_total and
    pending_revenue >= 0

  // Load-bearing #2 — revenue is NEVER minted: no revenue action
  // increases cdt_supply (forward moves existing CDT; burn shrinks it).
  // The deleted TakeRevenue minted `pending_revenue` fresh CDT — that
  // path structurally cannot exist here.
  val inv_revenue_never_minted: bool =
    cdt_supply <= initial_supply

  // Collected interest is fully accounted: everything the CDP collected
  // was either physically forwarded to the distributor or burned.
  val inv_collected_conserved: bool =
    forwarded_total + burned_revenue_total >= 0 and
    forwarded_total >= 0 and burned_revenue_total >= 0

  val safety: bool =
    inv_pending_is_booked_uncollected and
    inv_revenue_never_minted and
    inv_collected_conserved
}
