# Membrane: App — integration notes from the protocol side

Queued items for the App session (owner, 2026-08-20). Source of truth for
every surface named here is the contract code on
`feat/points-emissions-affiliates`; cite-check before building UI.

## 1. Sacrifice-ratio controls (owner-requested UI)

Users elect, per class, to give up a ratio `r` of their fees for `(1+r)x`
points (`r = 1e18` ⇒ 100% fees forgone ⇒ 2x points).

- **Contract surface**: `PointsSystem.setSacrifice(Class, ratioWad)` —
  self-service, immediate, reversible, per class
  (`Class.Borrower / Lender / RiskManager`). Read back via
  `sacrificeRatioWad(user, Class)`.
- **Where the UI goes (owner)**: (a) the DEPOSIT flow — offer the election
  alongside the deposit so one session sets both; note it is a SEPARATE
  transaction to a different contract (PointsSystem, not the venue) —
  bundle via multicall UX or a two-step flow; (b) the PORTFOLIO page —
  show current ratios per class and allow changes.
- **Display the trade honestly**: fees received become `(1−r)·fee`; points
  weight becomes `(1+r)·fee-value`; forgone fees boost the payer's own
  pool (LtvDisco revenue pool / protocol revenue / curator-vault share
  price / tranche share rate).
- **Transmuter nuance**: the tranche layer caches the ratio at each user
  touch — a ratio change takes effect on the user's next
  deposit/exit/settlement there, not instantly. Show "pending on next
  action" state if the cached and live ratios differ (cached value is
  readable from the Transmuter once the keeper-free redesign lands).

## 2. Boost-rate calculations in the lens (add if needed)

The raw ingredients are all on-chain (`pendingReward(epoch, class, user)`,
`classWeight`, `userWeight`, `EMISSIONS_PER_EPOCH`, `EPOCH_DURATION_S`,
`sacrificeRatioWad`). If client-side composition proves error-prone, add
to `FrontendLens`:

- a per-user "effective APR components" view: base yield inputs + points
  APR at current class weights + the user's sacrifice deltas
  ("your APR if r=0 / your APR at your current r / at r=1e18");
- a per-venue boost summary: current pending sacrifice value per tranche
  (post-redesign this is an O(1) read from the two aggregates).

Decide once the App's display needs are concrete — the lens has no size
pressure (8.7 KB), so adding views is cheap.

## 3. Curated-vault risk disclosure (owner, 2026-08-23)

Curated (discretionary) vaults carry an unsolved principal-agent problem:
the curator earns a share of realized gains with bounded downside (bond
slash only on payment+redemption failure), a convex payoff that predicts
**risk profiles ratcheting higher over time** to grow the fee base. The
App must say this plainly:

- Label discretionary vaults with a standing disclosure: "curated vaults
  tend to push their risk profile higher over time to earn more."
- Show each vault's STRATEGY-CHANGE HISTORY (reallocation events, venue
  cap raises, queue reorderings — all on-chain events) so drift is
  visible, not just current allocation.
- Contrast with AUTOMATED rule-based vaults (W7/HP-55 templates: the
  rule IS the curator, audited once, cannot ratchet) as the
  lower-agency-risk tier — surface the automated/discretionary
  distinction prominently in vault lists.
- Points-based incentive fixes (skin-ratio multipliers, deferred/
  forfeitable weight, stability rewards) are under protocol research;
  UI hooks may follow.

## 4. App lens guide (to write)

A short integrator guide (`docs/APP-LENS-GUIDE.md`) covering:

- `FrontendLens.previewClaimRevenue(disco, user, asset)` — the ONLY
  correct way to show LtvDisco claimable amounts (gross → manager fees →
  affiliate fees → user payout → sacrificed total; wei-exact vs the real
  claim). Never re-implement the split client-side.
- `FrontendLens.venueVaultNetRedeem(vault, shares)` — withdrawable net
  of unsettled protocol+curator legs; read its four documented
  conservative divergences before displaying.
- `Transmuter.previewSettledBalance(user, asset, junior)` — size full
  exits to `vtBalance`, display `stakeValue` as withdrawable.
- `PointsSystem.pendingReward(epoch, class, user)` + constants — points
  APR; note open-epoch numbers shrink as others accrue weight.
- Event-indexing requirements: LtvDisco unstake request keys are only
  discoverable from logs (no on-chain enumeration; `pendingUnstakeVt`
  gives aggregates only); sacrifice settlements emit `SacrificeSettled`.
  A request key cannot be computed off-chain: since R139 it hashes a
  private counter. Take it from the return value of `requestUnstake` or
  from `UnstakeRequested`. Two requests on one deposit in one block are
  two keys.
- Keeper guidance: NONE NEEDED. The tithe ledger (SacrificeLedger) makes
  sacrifice boosts land the instant revenue arrives — no settlements, no
  pokes, no keeper, at any user count. A sacrificer's pending points
  flush automatically at their next deposit/exit/touch; nothing in the
  UI needs a crank button. Quote rates via the Transmuter's views (they
  already return the tithe-adjusted rate ρ and net claims).
