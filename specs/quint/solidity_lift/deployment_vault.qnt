// specs/quint/solidity_lift/deployment_vault.qnt
//
// AUTONOMOUS_COLLATERAL §11.8 — DeploymentVault reference implementation.
//
// Models ONE USDC-flavored vault (the conversion-capped worst case; a CDT
// vault is the degenerate model with transmuter_avail = ∞):
//   - deposit/withdraw as 4626 VALUE claims over non-transferable shares
//     (floor claims, ceil share-burns — rounding favors the pool),
//   - buffer-first routing with deploy-excess to one external venue,
//   - venue yield / loss (socialized through the rate) and venue freeze
//     (_venueLiquid() == 0),
//   - LE recall: retrievable = min(claim, cdt_buffer +
//     min(transmuter_avail, liquid deposit-token)) — mirrors the
//     Transmuter STEP 4 escrow-only bound being read in the same tx,
//   - divest: owner anytime; permissionless only after a sustained
//     venue-probe failure (DIVEST_TRIGGER_WINDOW),
//   - ghost accumulators proving exact value conservation.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §11.8.
module deployment_vault {
  type Addr = str
  type Uint128 = int

  pure val USERS: Set[Addr] = Set("alice", "bob", "carol")
  pure val AMOUNTS: Set[int] = Set(1, 5, 10, 50)
  pure val DIVEST_TRIGGER_WINDOW: int = 86400
  // Buffer target = totalAssets / BUFFER_DIV (10%).
  pure val BUFFER_DIV: int = 10

  // ================================================================
  // State
  // ================================================================
  var block_time: int
  var user_shares: Addr -> Uint128
  var total_shares: Uint128
  var idle: Uint128              // deposit-token idle ledger
  var cdt_buffer: Uint128        // pre-converted CDT slice of the buffer
  var venue_pos: Uint128         // value deployed in the external venue
  var venue_frozen: bool         // _venueLiquid() == 0 while true
  var probe_failed_since: int    // -1 ⇒ probe healthy
  var divested: bool
  var transmuter_avail: Uint128  // Transmuter instant CDT (escrow-only bound)

  // Ghost accumulators (test-only oracles)
  var g_in: Uint128
  var g_out: Uint128
  var g_yield: Uint128
  var g_loss: Uint128
  var g_deploy_after_divest: bool

  // ================================================================
  // Derived
  // ================================================================
  pure def shares_of(m: Addr -> Uint128, u: Addr): Uint128 =
    if (m.keys().contains(u)) m.get(u) else 0

  val total_assets: Uint128 = idle + cdt_buffer + venue_pos

  def claim(u: Addr): Uint128 =
    if (total_shares == 0) 0
    else (shares_of(user_shares, u) * total_assets) / total_shares

  val venue_liquid: Uint128 = if (venue_frozen) 0 else venue_pos

  // CDT deliverable for u right now, through the full conversion path.
  def retrievable(u: Addr): Uint128 = {
    val convertible = if (transmuter_avail < idle + venue_liquid)
                        transmuter_avail else idle + venue_liquid
    val liquid_cdt = cdt_buffer + convertible
    if (claim(u) < liquid_cdt) claim(u) else liquid_cdt
  }

  // ================================================================
  // Init
  // ================================================================
  action init: bool = all {
    block_time' = 0,
    user_shares' = Map(),
    total_shares' = 0,
    idle' = 0,
    cdt_buffer' = 0,
    venue_pos' = 0,
    venue_frozen' = false,
    probe_failed_since' = -1,
    divested' = false,
    transmuter_avail' = 50,
    g_in' = 0, g_out' = 0, g_yield' = 0, g_loss' = 0,
    g_deploy_after_divest' = false,
  }

  // ================================================================
  // User actions
  // ================================================================

  // Deposit routes buffer-first; excess deploys to the venue unless
  // divested or frozen. (§11.8.4)
  action Deposit(u: Addr, amt: Uint128): bool = {
    val new_shares = if (total_shares == 0) amt
                     else (amt * total_shares) / total_assets
    val post_idle = idle + amt
    val can_deploy = not(divested) and not(venue_frozen)
    val target = (total_assets + amt) / BUFFER_DIV
    val to_venue = if (can_deploy and post_idle + cdt_buffer > target)
                     post_idle + cdt_buffer - target else 0
    all {
      amt > 0,
      // dead-vault guard (full loss with live shares): no new entries
      total_shares == 0 or total_assets > 0,
      user_shares' = user_shares.put(u, shares_of(user_shares, u) + new_shares),
      total_shares' = total_shares + new_shares,
      idle' = post_idle - to_venue,
      venue_pos' = venue_pos + to_venue,
      cdt_buffer' = cdt_buffer,
      g_in' = g_in + amt,
      g_deploy_after_divest' = g_deploy_after_divest or (divested and to_venue > 0),
      g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
      venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
      divested' = divested, transmuter_avail' = transmuter_avail,
      block_time' = block_time,
    }
  }

  // Withdraw pays idle+buffer first, then venue liquidity; burns
  // ceil-shares (rounding favors the pool).
  action Withdraw(u: Addr, amt: Uint128): bool = {
    val burn = (amt * total_shares + total_assets - 1) / total_assets
    val from_liquid = if (amt < idle + cdt_buffer) amt else idle + cdt_buffer
    val from_venue = amt - from_liquid
    all {
      amt > 0,
      total_shares > 0,
      total_assets > 0,
      amt <= claim(u),
      from_venue <= venue_liquid,
      user_shares' = user_shares.put(u, shares_of(user_shares, u) - burn),
      total_shares' = total_shares - burn,
      idle' = if (from_liquid <= idle) idle - from_liquid else 0,
      cdt_buffer' = if (from_liquid <= idle) cdt_buffer
                    else cdt_buffer - (from_liquid - idle),
      venue_pos' = venue_pos - from_venue,
      g_out' = g_out + amt,
      g_in' = g_in, g_yield' = g_yield, g_loss' = g_loss,
      g_deploy_after_divest' = g_deploy_after_divest,
      venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
      divested' = divested, transmuter_avail' = transmuter_avail,
      block_time' = block_time,
    }
  }

  // ================================================================
  // Venue environment
  // ================================================================
  action VenueYield(y: Uint128): bool = all {
    y > 0,
    total_shares > 0,
    venue_pos > 0,
    venue_pos' = venue_pos + y,
    g_yield' = g_yield + y,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer,
    g_in' = g_in, g_out' = g_out, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    divested' = divested, transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  action VenueLoss(x: Uint128): bool = all {
    x > 0,
    x <= venue_pos,
    venue_pos' = venue_pos - x,
    g_loss' = g_loss + x,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    divested' = divested, transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  action FreezeVenue: bool = all {
    not(venue_frozen),
    venue_frozen' = true,
    probe_failed_since' = block_time,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer, venue_pos' = venue_pos,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    divested' = divested, transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  action UnfreezeVenue: bool = all {
    venue_frozen,
    venue_frozen' = false,
    probe_failed_since' = -1,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer, venue_pos' = venue_pos,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    divested' = divested, transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  action TransmuterDrain(x: Uint128): bool = all {
    x > 0, x <= transmuter_avail,
    transmuter_avail' = transmuter_avail - x,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer, venue_pos' = venue_pos,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    divested' = divested,
    block_time' = block_time,
  }

  action TransmuterRefill(x: Uint128): bool = all {
    x > 0,
    transmuter_avail' = transmuter_avail + x,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer, venue_pos' = venue_pos,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    divested' = divested,
    block_time' = block_time,
  }

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    user_shares' = user_shares, total_shares' = total_shares,
    idle' = idle, cdt_buffer' = cdt_buffer, venue_pos' = venue_pos,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    divested' = divested, transmuter_avail' = transmuter_avail,
  }

  // ================================================================
  // LE recall (§11.8.3) — best-effort, capped at retrievable, which is
  // read in the SAME step (mirrors same-tx consistency).
  // ================================================================
  action Recall(u: Addr, amt: Uint128): bool = {
    val sent = if (amt < retrievable(u)) amt else retrievable(u)
    val from_buffer = if (sent < cdt_buffer) sent else cdt_buffer
    val converted = sent - from_buffer            // drawn via Transmuter
    val from_idle = if (converted < idle) converted else idle
    val from_venue = converted - from_idle
    val burn = if (total_assets == 0) 0
               else (sent * total_shares + total_assets - 1) / total_assets
    val burn_capped = if (burn < shares_of(user_shares, u)) burn
                      else shares_of(user_shares, u)
    all {
      amt > 0,
      sent > 0,
      cdt_buffer' = cdt_buffer - from_buffer,
      idle' = idle - from_idle,
      venue_pos' = venue_pos - from_venue,
      transmuter_avail' = transmuter_avail - converted,
      user_shares' = user_shares.put(u, shares_of(user_shares, u) - burn_capped),
      total_shares' = total_shares - burn_capped,
      g_out' = g_out + sent,
      g_in' = g_in, g_yield' = g_yield, g_loss' = g_loss,
      g_deploy_after_divest' = g_deploy_after_divest,
      venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
      divested' = divested,
      block_time' = block_time,
    }
  }

  // ================================================================
  // Divest (§11.8.5) — pulls venue liquidity to idle, halts deploys.
  // ================================================================
  action OwnerDivest: bool = all {
    not(divested),
    divested' = true,
    idle' = idle + venue_liquid,
    venue_pos' = venue_pos - venue_liquid,
    user_shares' = user_shares, total_shares' = total_shares,
    cdt_buffer' = cdt_buffer,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  action EmergencyDivest: bool = all {
    not(divested),
    probe_failed_since >= 0,
    block_time - probe_failed_since >= DIVEST_TRIGGER_WINDOW,
    divested' = true,
    idle' = idle + venue_liquid,
    venue_pos' = venue_pos - venue_liquid,
    user_shares' = user_shares, total_shares' = total_shares,
    cdt_buffer' = cdt_buffer,
    g_in' = g_in, g_out' = g_out, g_yield' = g_yield, g_loss' = g_loss,
    g_deploy_after_divest' = g_deploy_after_divest,
    venue_frozen' = venue_frozen, probe_failed_since' = probe_failed_since,
    transmuter_avail' = transmuter_avail,
    block_time' = block_time,
  }

  // ================================================================
  // Step
  // ================================================================
  action stepDeposit = { nondet u = USERS.oneOf() nondet a = AMOUNTS.oneOf() Deposit(u, a) }
  action stepWithdraw = { nondet u = USERS.oneOf() nondet a = AMOUNTS.oneOf() Withdraw(u, a) }
  action stepRecall = { nondet u = USERS.oneOf() nondet a = AMOUNTS.oneOf() Recall(u, a) }
  action stepYield = { nondet y = AMOUNTS.oneOf() VenueYield(y) }
  action stepLoss = { nondet x = AMOUNTS.oneOf() VenueLoss(x) }
  action stepTrDrain = { nondet x = AMOUNTS.oneOf() TransmuterDrain(x) }
  action stepTrRefill = { nondet x = AMOUNTS.oneOf() TransmuterRefill(x) }
  action stepTime = { nondet by = Set(3600, 43200, 90000).oneOf() AdvanceTime(by) }

  action step = any {
    stepDeposit, stepWithdraw, stepRecall, stepYield, stepLoss,
    FreezeVenue, UnfreezeVenue, stepTrDrain, stepTrRefill,
    OwnerDivest, EmergencyDivest, stepTime,
  }

  // ================================================================
  // Invariants (§11.8.8)
  // ================================================================

  val inv_shares_conservation: bool =
    total_shares == USERS.fold(0, (acc, u) => acc + shares_of(user_shares, u))

  // Exact value conservation: everything on the books is deposits +
  // yield − losses − payouts. No mint-from-nothing, no silent burn.
  val inv_value_conservation: bool =
    total_assets == g_in + g_yield - g_loss - g_out

  // Floor claims never over-promise the pool.
  val inv_claims_covered: bool =
    USERS.fold(0, (acc, u) => acc + claim(u)) <= total_assets

  // The LE can never be promised more than the user owns.
  val inv_retrievable_le_claim: bool =
    USERS.forall(u => retrievable(u) <= claim(u))

  val inv_no_negative: bool = and {
    idle >= 0, cdt_buffer >= 0, venue_pos >= 0,
    transmuter_avail >= 0, total_shares >= 0,
    USERS.forall(u => shares_of(user_shares, u) >= 0),
  }

  val inv_divested_no_deploy: bool = not(g_deploy_after_divest)

  val safety: bool = and {
    inv_shares_conservation,
    inv_value_conservation,
    inv_claims_covered,
    inv_retrievable_le_claim,
    inv_no_negative,
    inv_divested_no_deploy,
  }
}
