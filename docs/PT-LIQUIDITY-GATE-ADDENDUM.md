# Pendle-Liquidity-Gated Onboarding — Addendum

**Date:** 2026-08-16 · **Repo:** membrane-solidity (`feat/auction-liquidation-fee-and-modes`)
**Status:** ADDENDUM — standalone note. `docs/DISCO-FAMILY-KEYING-DESIGN.md` did
not exist at the time this was written; when it lands, fold this file's
content into it as a section and delete this file. Until then this note is
self-contained and should be read alongside `docs/AUTONOMOUS-ORACLE-RISK-REGISTER.md`
(AOR-6/AOR-7/AOR-8 — PT linear-discount basis risk, underlying-credit
insolvency, and the relative-liquidation-buffer coupling) and the
`pt-liquidation-backtest` memory (Morpho stage41 backtest, 521 PT
liquidations / $39M cleared, 2026-08-16).

## Ruling

**Owner ruling direction (2026-08-16):** incorporate Pendle AMM liquidity into
PT onboarding, because the liquidation path for a listed PT clears through
Pendle venues, not through Membrane's own book (per the backtest's transfer
assumption — Morpho's per-maturity markets are frozen at maturity and the
clearing depth observed there lived in Pendle's AMM, not Morpho's). An
onboarding gate that ignores where the liquidity actually is measures the
wrong thing. This section specifies: what to read on-chain, the onboarding
gate itself, how the supply cap should be sized off measured depth, why the
gate must decay with time-to-maturity, and how it composes with per-family
LTV/stake state.

---

## 1. On-chain readables per PT

**TO-VERIFY against the actual Pendle `IPMarket`/`IPPrincipalToken` interfaces
before implementation — names below are the working assumption, not confirmed
ABI.**

| Readable | Assumed source | Purpose |
|---|---|---|
| `readTokens()` → `(SY, PT, YT)` | Pendle market contract (`IPMarket`, TO-VERIFY) | **Provenance check.** Confirms the market being bound actually trades *this* PT and not a lookalike — the onboarding tx must assert `market.readTokens().PT == ptAddress` before anything else runs. |
| `readState(router)` → pool balances incl. `totalPt`, `totalSy` (TO-VERIFY exact struct name/fields, likely `MarketState`) | Pendle market contract | **Depth in underlying units.** `totalPt`/`totalSy` (converted through the SY exchange rate) is the raw AMM depth this addendum gates on. |
| `PT.expiry()` | Pendle PT token (`IPPrincipalToken`, TO-VERIFY) | Time-to-maturity, feeds both the discount-decay term (below) and the maturity-decay term (§4). |
| Market-implied yield (TO-VERIFY: Pendle exposes this directly via `market.getMarketImpliedYield` or it is back-computed from `readState` + spot PT price, needs confirming) | Derived from `readState()` | **Feeds the oracle, not just the gate.** A TWAP of the market-implied yield × a safety multiple gives the linear-discount slope *without an owner input* — this is the same discount param AOR-6 assumes is owner-set; on Pendle-backed PTs it can instead be derived on-chain: `discount = TWAP(impliedYield) × safetyMultiple`. This closes one governance-input surface per `specs/CAPITAL_LOSS_SURFACE.md`'s row-before-handler rule. **RULED 2026-08-16 (autonomy ruling — the `safetyMultiple` is NOT governance-settable):** the multiple is a safety parameter and gets the same treatment as the DFK-9 ceiling and the swap-value `tol` — **shape 1** (deploy-time-immutable, baked per launch family) for launch PTs, or **shape 3** (carried as a bonded parameter of the family's curated staked binding, DISCO §12/§13, slash-exposed) for post-launch families. There is no ongoing owner/governance dial. Record the CAPITAL_LOSS_SURFACE row for the multiple as an immutable/curated parameter, not a settable one. |

All four reads are on the **same bound market** — one Pendle market per PT
address, set once at onboarding (see §5 on why this is a per-maturity, not
per-family, binding).

## 2. Onboarding gate: depth must be time-averaged, not spot

**Gate:** PT-class autonomous onboarding (the existing two-path model in
`specs/AUTONOMOUS_COLLATERAL.md`) requires a **bound Pendle market** whose
**time-averaged** depth (§1's `totalPt`/`totalSy`, converted to underlying)
clears a floor. Spot depth is explicitly rejected as the gate input.

**Why time-averaging is mandatory:** spot depth is flash-manipulable inside a
single block or a single onboarding-review transaction — add liquidity, pass
the gate, withdraw. This is the same class of attack the CDT `CapController`
TWAP defends against (`CapController.sol:7`: "Observes CDT external ratio via
hourly TWAP" specifically because a spot ratio is trivially gameable at the
observation instant), and the fix is the same shape: sample depth over time,
not at a point.

**Where the observation window comes from — reuse, don't invent:** the
existing `ONBOARDING_WINDOW_DURATION = 90 days` (`Collateral.sol:59`) is
already the natural observation period — a PT is in probation for 90 days
before full listing regardless. Depth-TWAP sampling should run for that same
window rather than requiring a second, separately-specified observation
period. Mirror `CapController`'s own mechanism for the sampling structure:
hourly writes into a fixed-size ring buffer (`CapController.sol:14`
`RING_SIZE = 4320` — 180d × 24h — and the `Observation{timestamp,
cumulativeExternalRatio, cumulativeCap}` struct at `CapController.sol:34-38`),
with the TWAP computed as a cumulative-difference over elapsed time
(`CapController.sol:264-289`). Do not build a second observer pattern; extend
or instantiate this one keyed on depth instead of external ratio.

## 3. Depth-indexed supply cap

**Cap rule:** `cap ≤ k × TWAP_depth`, where `k` is chosen so that liquidating
the *entire* cap costs less than `(recovery margin − liquidator incentive)` —
i.e. dumping the full capped position into the Pendle market must not move
price past the point where liquidation stops being profitably absorbable.

**Anchor numbers (owner's Morpho stage41 backtest, `pt-liquidation-backtest`
memory, 2026-08-16):**
- Observed clearing discounts across 521 PT liquidation events, including the
  USD0++ depeg stress case: **2.5–7%** (memory records liquidator discounts
  demanded historically at 2.5–7.5%; `AUTONOMOUS-ORACLE-RISK-REGISTER.md:220-221`
  frames the same data as "the observed worst clearing discount (~2.5–7%
  across the tail)").
- Recovery margin at Membrane's own 86%-LTV tier, using the immediate-liquidation
  threshold formula (`LiquidationEngine._immediateThreshold`,
  `LiquidationEngine.sol:2065-2067`: `threshold = avgMaxLtv × (1 +
  avgMaxThresholdToDelay)`, buffer = 4%): `0.86 × 1.04 = 0.8944` →
  **recovery margin = 10.6%** of value. This clears the 2.5–7% observed tail
  with room (`AUTONOMOUS-ORACLE-RISK-REGISTER.md:264-266` derives the parallel
  6.4% figure at the 90% hard cap — 86% is deliberately below the cap for
  exactly this reason: it keeps the margin above the tail instead of under
  it, which is AOR-8's binding open question).
- `k` should therefore be solved so that a full-cap liquidation's realized
  price impact stays inside that ~10.6% margin net of whatever liquidator
  incentive the auction mode pays — i.e. cap sizing is a function of *both*
  measured depth and the chosen LTV tier, not depth alone. Do this
  calibration explicitly per listing; do not hardcode a single global `k`.

**Ratchet direction — down only, never retroactive:** caps for *new* borrows
ratchet **down** if depth (TWAP) leaves the market. Mirror the
`CapController` pattern again: `currentCap` there is monotonically
non-decreasing by design (`CapController.sol:8` "The cap is monotonically
non-decreasing") because it tracks a *safety* signal that should only loosen
slowly; the depth-indexed PT cap is the inverse case — it must tighten
promptly when depth is pulled, because pulled depth is the exact precondition
that breaks the §3 cost inequality. Existing positions opened under a higher
cap are **grandfathered** — they are never retroactively liquidated purely
because the cap dropped; only new borrows are blocked once the cap is
breached. This mirrors how `ONBOARDING_WINDOW_DURATION` and the bootstrap-LTV
path already treat a listed asset's existing positions as sticky
(`specs/AUTONOMOUS_COLLATERAL.md` §1) while gating *forward* exposure.

## 4. Maturity decay

**Rule:** required depth should decay with time-to-maturity — i.e.
`required_depth ∝ time_to_maturity` (or some monotone-decreasing function of
it; linear is the simplest starting point and matches the linear-discount
oracle's own shape).

**Why:** near expiry, the Pendle AMM stops being the exit path — the
collateral-swap module's auto-redeem takes over and the PT redeems at par
against the underlying directly (`pt-liquidation-backtest` memory item 4:
"Post-maturity auto-redeem (collateral-swap module) removes the
maturity-freeze case"). AMM depth is load-bearing for liquidation **only**
during the window where a forced sale would actually have to route through
the AMM. As time-to-maturity shrinks toward zero, the required-depth floor
from §2/§3 should shrink toward zero in step, because the risk it is bounding
(AMM can't absorb a forced sale) is being replaced by a different, already-
covered risk (par-redemption timing, owned by the collateral-swap module, not
this gate).

## 5. Composition with family keying — per-maturity vs. per-family

**Make this distinction explicit wherever the family-keying design and this
gate interact:**

- **The depth gate (§1–§4) is keyed per-MATURITY.** Each Pendle market trades
  one specific PT with one specific `expiry()`; `readTokens()`/`readState()`
  are called against that one market. Two PTs from the same issuer/underlying
  but different maturities are two separate markets, two separate TWAP-depth
  observers, two separate caps and two separate maturity-decay curves — a
  deep, liquid near-dated market says nothing about a thin, newly-listed
  far-dated one from the same family.
- **LTV/stake state is keyed per-FAMILY** (per the family-keying design this
  addendum attaches to, and consistent with `pt-liquidation-backtest`'s
  buildable-spec item 3: "Risk lever = per-FAMILY caps sized to the
  UNDERLYING's credit risk" — the *credit* risk of the underlying is a family
  property, shared across all maturities of the same issuer).
- **Net effect:** a PT's total exposure is gated twice, on two different
  keys — the family key bounds how much the system can lose to that
  issuer's underlying going bad (AOR-7, irreducible, caps-only); the
  per-maturity depth key bounds how much of *that* family's exposure can sit
  in a single maturity whose AMM can't actually absorb a liquidation. Do not
  collapse these into one cap — a family-level cap alone would let all of it
  concentrate in the thinnest maturity, and a maturity-level cap alone would
  let correlated-underlying risk spread unbounded across many thin
  maturities of the same bad credit.

---

## Open items this addendum does not resolve

- Exact Pendle interface names/signatures (`readTokens`, `readState`,
  implied-yield accessor) — **must be verified against the actual Pendle
  contracts** (or their published interfaces) before any implementation;
  everything in §1 is a working assumption.
- The precise `k` calibration function in §3 (depth → cap, net of auction
  mode's liquidator incentive) is specified as an inequality, not a formula —
  needs a worked derivation once the auction-mode fee schedule (this branch,
  `feat/auction-liquidation-fee-and-modes`) is final.
- Whether the depth-TWAP observer should be a new small contract instantiated
  per PT market, or a generalization of `CapController` itself — a
  structural choice, not a numerical one; deferred to implementation.
