# SACRIFICE-TITHE-LEDGER — keeper-free fee-sacrifice via a debt ledger

Status: IMPLEMENTED (2026-08-23) — contracts/SacrificeLedger.sol +
Transmuter hooks; §6 ruled Option B (pari passu, k = (T−L)/T). Model:
specs/models/sacrifice_tithe_model.py (green). Tests: test/Transmuter.t.sol
`test_tithe_*` + `testFuzz_tithe_identities`. Spec-of-record wiring map:
specs/verbose/02-tranche-disco-revenue.md §3.3ter.

IMPLEMENTATION REFINEMENT over §5's table: per-user debt is stored in
RAW² units (`r·vt·ΔyPi`, NO division at materialization; real value =
raw²·π/1e18³), so a touch moves the IDENTICAL quantity from pending to
stored — D is bit-invariant across touches, the §5 "aggregate-vs-Σuser
drift" row is eliminated, and the ρ-based T-9 assert holds without
tolerance. The `min(claim, T)` payment cap is kept as the structural
never-overstate guarantee (it never binds outside the MIN_PI regime).
Supersedes: the per-user settlement-burn design (contracts/Transmuter.sol
`_settleSacrifice` et al., 2026-08-22) and the REJECTED aggregate
pending-burn design (hole report 2026-08-22: adjusted-rate exits deflate
the pledge; its own acceptance example trips the T-9 exit assert, and
order-independence fails structurally at ~1% for ≥3 users).

Owner requirements: unlimited sacrificers, continuous r (no tiers), logic
in a separate `SacrificeLedger` contract (Transmuter is EIP-170-red).

---

## 1. Model

Per tranche `(asset, junior)`; all fixed-point WAD (1e18) unless noted.

State (SacrificeLedger):

| Symbol | Storage | Meaning |
|---|---|---|
| `Y` | per-tranche | Cumulative yield-per-share, WAD·value/VT. `Y += floor(R·1e18/S)` at every YIELD event (`addRevenue`, `distributeSwapFees`). NEVER decremented on losses (see §6). |
| `r_u` | per-(user,tranche) | Cached sacrifice ratio (WAD, clamped ≤ 1e18), synced from `PointsSystem.sacrificeRatioWad` at every touch. |
| `Yentry_u` | per-(user,tranche) | Y anchor at the user's last touch. |
| `d_u` | per-(user,tranche) | Materialized tithe debt (value units). |
| `storedD` | per-tranche | Σ materialized `d_u` (exact by construction). |
| `sumRVt` | per-tranche | Σ `r_u·vt_u` (WAD·VT; exact products, updated remove-old/add-new at touches). |
| `Q` | per-tranche | Σ `r_u·vt_u·Yentry_u` (WAD²·value; 512-bit mulDiv, see §5 overflow note). |
| `puQ` | per-(user,tranche) | Points accumulator anchor (same Y machinery; §7). |

Derived, O(1):

```
pendingD = floor((sumRVt·Y − Q) / 1e36)          // value units
D        = storedD + pendingD                     // total outstanding tithe
ρ        = (T + D) / S                            // THE one quoted rate
claim_u  = vt_u·ρ − d_u(total)                    // sacrificer; zero-floored (§6)
claim_u  = vt_u·ρ                                 // non-sacrificer (d_u = 0)
```

`T`, `S` remain the Transmuter's `total_staked` / `vault_token_supply`.
**No burns anywhere.** Exits pay `claim` and extinguish debt; the debt a
sacrificer leaves behind (their exit pays `vt·ρ − d`, removing `vt` shares
but only `vt·ρ − d` of stake) is how the tithe is finally collected into T.

Touch protocol (every operation that changes a user's `vt` or reads their
claim — enter, exit, draw, repay, transfer (both parties), tranche update):
1. Materialize: `d_u += floor(r_u·vt_u·(Y − Yentry_u)/1e36)`; move the same
   exact pending contribution out of the aggregate (Q gains `r_u·vt_u·(Y −
   Yentry_u)` worth of anchor; `storedD` gains the floor — the ≤1-wei dust
   LEAVES D, shrinking it: safe direction).
2. Flush points (§7) using the CACHED r (the r the tithe actually used).
3. Re-sync `r_u` from PointsSystem (live changes take effect here — same
   consistency rule as the retired design: the pledge already priced into
   others' quotes was accrued at the old r and is honored; raising r only
   accrues going forward).
4. Re-anchor `Yentry_u = Y`; update `sumRVt`, `Q` with the new `(r, vt)`.

## 2. The five identities (proved, then asserted in tests)

Let `ρ = (T+D)/S`. Exact-arithmetic proofs; rounding directions in §5.

**(1) Exit at ρ leaves ρ invariant.**
Non-sacrificer exits `vt`: `T −= vt·ρ`, `S −= vt`, D unchanged →
`ρ' = (S·ρ − D − vt·ρ + D)/(S − vt) = ρ`. Sacrificer (touched first, debt
`d`) exits fully: pays `vt·ρ − d`, `D −= d` →
`ρ' = (S·ρ − D − (vt·ρ − d) + D − d)/(S − vt) = ρ`. Partial: debit
`d_out = ceil(d·x/vt)` — same algebra. **T-9 compatible**: the harness
rate becomes `ρ` (not gross T/S) and is non-decreasing across every
exit/mint/yield. (Loss paths decrease ρ exactly as today's haircuts
decrease T/S; the hook mirrors the existing loss-path harness semantics.)

**(2) Mint at ρ leaves ρ invariant.** Deposit `a`:
`m = floor(a·S/(T+D))`, `T += a` → exact case
`ρ' = (T+a+D)/(S + a·S/(T+D)) = ρ`; floor only raises ρ'.
NOTE this CHANGES enterVault's mint denominator from `T` to `T+D` — with
`D>0`, minting at gross `T/S` would let new depositors scoop the pending
tithe (the bug class the rejected design also had to patch).

**(3) Yield events only raise ρ.** `T += R`, `Y += R/S` →
`ΔD = (sumRVt/1e18)·(R/S) ≥ 0`, so `Δρ = R/S + ΔD/S ≥ R/S > 0`.

**(4) Conservation.** `Σ claims = Σvt·ρ − Σd = S·ρ − D = T` at all times.
Operationally: every exit debits T by exactly its claim, so
`T_remaining = Σ remaining claims ≥ 0` — no mid-state underflow, no
phantom value: the yield R entered T in full at `addRevenue`; D only
reallocates claim rights over value already in the pool.

**(5) Order-independence.** ρ is invariant across exits/mints (1)(2) and
`d_u` depends only on `(r_u, vt_u, Y-path)`. For any fixed yield history,
arbitrary interleavings of touches/exits pay every non-sacrificer exactly
`vt·ρ` — EXACT, not dust-bounded. (The rejected design failed this at
~1%: its pledge was a function of the gross rate, which exits deflated.)

## 3. Worked example — 2 users (acceptance)

A (r=1e18, 100e18 vt), B (r=0, 100e18 vt); T: 200e18 → 240e18 (revenue
40e18, S=200e18).

- `ΔY = 40e36/200e18 = 0.2e18` exactly. `D = 100e18·0.2 = 20e18` exactly.
- `ρ = 260e18/200e18 = 1.3`.
- B exits: **130e18** exactly. Then A (touch: d=20e18) exits:
  `130e18 − 20e18 =` **110e18**. Total **240e18** — zero dust.
- Reverse order (A touches/exits first, then B): A pays 110e18, T=130e18,
  S=100e18, D=0 → ρ = 1.3 unchanged → B exits 130e18. **Identical.**

NOTE the tithe numbers differ from the burn model's (130.909/109.091):
the tithe spreads the boost over ALL S shares (sacrificer included, then
debited), the burn model excluded the burned shares. Both conserve; the
tithe's self-reflection is larger and its order-independence is exact.

## 4. Worked example — 3 users (the regression that killed the burn model)

A (r=1e18), B, C (r=0), each 100e18 vt; T: 300e18 → 340e18.

- `ΔY = floor(40e36/300e18) = 133333333333333333` (0.1333…, floor).
- `D = floor(1e38·133333333333333333/1e36) = 13333333333333333300`.
- Numerator `T+D = 353333333333333333300`.
- Any non-sacrificer exit = `floor(100e18·(T+D)/300e18)` =
  **117777777777777777766** wei ± the floor dust earlier exits left in
  the pool (**≤1 wei per prior exit** — model-verified; a later exiter can
  regain a wei the earlier exit's floor donated). Compare the burn model's
  structural failure at the same point: 117.9592e18 vs 116.8181e18 —
  1.14e18 wei. The regression asserts the ±2-wei window across orders AND
  exact conservation (`Σ payouts + residual T == 340e18`, residual ≤ 2).
- A's claim = 117777777777777777766 − 13333333333333333300 =
  **104444444444444444466**.
- Σ = 339999999999999999998 = 340e18 − 2 wei (two floors, dust to pool ✓).

## 5. Rounding & overflow discipline (per-quantity)

| Quantity | Direction | Effect | Bound |
|---|---|---|---|
| `Y` increment | floor | understates future d AND D → understates ρ | <1 wei/share/event, pool-safe, slightly sacrificer-favoring |
| `pendingD` | floor | understates ρ | pool-safe |
| materialized `d_u` | floor | user owes ≤ exact; the dust EXITS D at the touch (storedD gains the floor, pending loses the exact) | D never gains phantom debt from materialization |
| aggregate-vs-Σuser drift | `floor(Σ) ≥ Σfloor` | D can transiently exceed eventual collections by < nSacrificers wei → ρ overstated by dust | **payment cap** `payment = min(floor(vt·ρ) − debits, T)` at every exit makes insolvency structurally impossible; the last exiter absorbs ≤ n wei. r=0-everywhere ⇒ D=0 ⇒ cap never binds ⇒ bit-identical |
| exit payment `vt·ρ` | floor | pool-safe | — |
| partial-exit debt debit `d_out` | **ceil** | payment understated; user's residual d overstated | ≤1 wei per partial exit (bounded unfairness, pool-safe) |
| mint shares | floor | pool-safe | — |
| loss-index application (§6) | floor on surviving d | user claim overstated by dust | covered by payment cap; document per chosen option |

Overflow: `Q` terms are `r·vt·Y ≤ 1e18·~1e27·~1e20 ≈ 1e65 < 2^256`; all
products via OZ `mulDiv` (512-bit). Practical-supply bound documented in
the contract NatSpec.

## 6. THE LOSS-AFTER-YIELD CORNER — RULED: Option B (2026-08-23, owner)

**RULING**: Option B — pari passu. Owner rationale, recorded verbatim:
"protecting base with E is false because yield becomes the base as soon
as it's earned" — there is no bonus layer; the quoted boost is real yield
and shares losses like everything else. Option E REJECTED for that
reason (it would also have inserted a third seniority layer into the
audited junior/senior waterfall).

**FORMULA CORRECTION (found by stage-2 modeling; the draft below is kept
for the record but its Option-B formula was WRONG)**: splitting the loss
as `D −= L·D/(T+D), T −= L·T/(T+D)` leaves `Σ claims = T − L·T/(T+D)`,
which exceeds the post-loss backing `T − L` by `L·D/(T+D)` — an
overstatement of consumable. The correct pari passu scaling keeps the
Transmuter's existing loss-site math UNCHANGED (`total_staked −= L`, the
full L against stake) and solves for the uniform claim-scaling factor:
every claim must scale by the same λ = ρ'/ρ, hence `d` scales by
`k = λ`; from `ρ' = (T − L + D·k)/S`, `k = ρ'/ρ`, and `S·ρ − D = T`:

```
k  = (T − L)/T              — the stake writedown factor, applied to π
ρ' = ρ·(T − L)/T            — every claim scales uniformly by k
Σ claims' = S·ρ' − D·k = T − L      — exact for ANY D
```

Sign preservation: both components of every claim scale by k, so the
zero-floor clamp NEVER binds (beyond rounding dust; it stays in the code
as a defensive clamp with an invariant-fuzz assertion that it does not
fire). Worked check (3-user state of §4): T=340, D=13.3, ρ=1.17778;
loss L=170 ⇒ k=0.5: ρ'=0.58889, non-sacrificer claim 58.889, A claim
58.889−6.667=52.222, Σ=170=T−L exactly.

**Scale-rot policy (π)**: π := mulDiv(π, T−L, T) per loss, floored at
`MIN_PI = 1e6`. Below the floor debts stop shrinking — sacrificers owe
slightly MORE than pari passu (pool-safe; bounded unfairness; engaging
it requires ~1e12 cumulative multiplicative writedown, i.e. the tranche
has been repeatedly near-wiped). Full wipe (`L ≥ T`): epoch counter
bumps; stale-epoch per-user ledger state folds to ZERO at the user's
next touch (claims are 0 anyway at T=0). Partial losses never bump the
epoch, so no Liquity multi-epoch bridge machinery is needed.

### 6.1 Original fork analysis (superseded by the ruling above)

Losses (junior absorb, senior haircut epochs) reduce T; Y never
decrements, so accrued `d` persists. Extreme yield-then-collapse drives
`vt·ρ < d`: the zero-floor clamp fires, and clamped claims break identity
(4): `Σ claims = T + (D − Σ collectible) > T` — the pool overstates
consumable and the LAST exiter's payment reverts or silently shorts.
A "recognize the write-off at the underwater sacrificer's exit" patch
restores conservation but breaks identity (5) (deficit lands on whoever
remains at that moment — order-dependent). So losses MUST touch the tithe
ledger. Two defensible socializations, both O(1) via a multiplicative
debt-scale index π (Liquity P-style; per-user `d` stored in π-units so a
global index shrink scales every `d_u` and `storedD`/pending consistently;
Y-segments handled with a π-divided accumulator, standard scale-rot
mitigation as in the stability-pool port — π==0 wipe is an epoch reset):

**Option B — pro-rata: tithe shares losses proportionally.**
On loss L: `k = (T+D−L)/(T+D)`; `D ·= k` (via π), `T −= L·T/(T+D)`.
ρ falls by exactly `L/S`. Since `vt·ρ` and `d` scale by the same k, the
sign of every claim is preserved → **the clamp never binds** (beyond
rounding dust). Economics: the quoted boost and the sacrificers' debt are
first-class pool value; a loss hits principal-claims and tithe-pot alike.

**Option E — tithe-junior: D absorbs losses FIRST.**
On loss L: `ΔD = min(L, D)`; `D −= ΔD` (via π, k = (D−ΔD)/D; k=0 ⇒ clean
epoch reset), `T −= (L − ΔD)`. Claims: non-sacrificers lose only
`ΔD·vt/S` of *bonus* before any principal-claim erosion; sacrificers get
their accrued tithe refunded first (their d shrinks ahead of anyone's
principal). Same sign-preservation argument → **clamp never binds**.
Economics: the boost is "bonus until you exit"; accrued-but-unexited
tithe is the most junior tranche of the pool.

Both preserve identities (1)–(5) (π is untouched by exits/mints; loss
events are common-knowledge rate moves like today's haircuts). The fork
is purely ECONOMIC:

| | B (pro-rata) | E (tithe-junior) |
|---|---|---|
| Non-sacrificer in a loss | loses pro-rata incl. quoted boost | keeps boost longer; principal eroded only after D exhausted — wait, NO: principal erodes only after the *bonus* D is gone, i.e. E is STRICTLY better for non-sacrificers in small losses |
| Sacrificer in a loss | debt shrinks pro-rata | debt refunded first (best for sacrificer too, at the expense of the boost the pool was quoted) |
| Advertised-yield honesty | quoted ρ degrades smoothly | quoted ρ drops by ΔD/S immediately on any loss (boost evaporates first) — quotes are less sticky |
| Waterfall consistency | tithe ranks pari passu with stake | adds a THIRD seniority layer inside a tranche system that already has junior/senior semantics — interaction with BAD_DEBT_WATERFALL ordering needs its own review |
| Mechanical risk | k involves T+D | k=0 epoch reset is clean; only engages when D>0 |

RECOMMENDATION (non-binding): **Option B**. It keeps the tithe pari passu
with the stake it lives inside, avoids inserting a new seniority layer
into the audited junior/senior waterfall, and degrades quotes smoothly.
Option E is defensible if the owner wants "boost is bonus" semantics, but
it must then be reviewed against BAD_DEBT_WATERFALL §5 ordering.

(Historical: the fork was reported and ruled B on 2026-08-23 — see the
head of §6. The k-formula in §6.1's Option-B paragraph is the erroneous
draft; the ruled implementation uses k = (T−L)/T.)

## 7. Points (unchanged ruling, new plumbing)

Per-user full yield share accrues with the same accumulator: pending
points value = `vt_u·(Y − puQ_u)/1e18` (NOT r-scaled — the award passes
the FULL value; the (1+r) multiplier stays internal to PointsSystem).
Flushed at every touch via `awardLenderRevenue(user, value)` (depositor-
only per standing ruling), using the CACHED r for the tithe in the same
tx (materialize-then-resync ordering, §1). The award call is routed
THROUGH the Transmuter (the ledger returns the flush amount from
`onTouch`; the Transmuter — already an authorized PointsSystem peer —
performs the best-effort try/catch award), so PointsSystem needs no new
authorized caller. The (1+r) multiplier is applied inside PointsSystem
off its own live ratio at flush time; the tithe used the cached r —
the one-touch lag between them is documented and accepted (§1 step 3).

**Wiring ruling (2026-08-23)**: `costBasis` + the exit-realization path
(incl. its affiliate awards) STAY UNCHANGED for the r=0 population —
they are orthogonal and green; the ledger owns sacrifice only.
**Dedup rule**: points accrual in the ledger runs only while the user's
cached r > 0 for that tranche; and while cached r > 0, the Transmuter
SKIPS the exit-realization AWARD for that (user, tranche) — the basis
bookkeeping itself always runs (it must stay correct across r flips).
Seam imprecision at mid-hold r flips is bounded and accepted (points are
incentive weight, not funds).

## 8. Retirement & hook list (implementation stage, post-ruling)

Retire from Transmuter: `_settleSacrifice`, external `settleSacrifice`,
`SacrificeSettled` event, `rCached`-in-Transmuter if moved wholesale,
pending-burn parts of `previewSettledBalance` (function stays; returns
`(vt, claim, 0-burn)` shape → re-speced to `claim = vt·ρ − d`), the
exitVault/transfer full-exit clamp (no burns ⇒ requests sized to `vt`
are again always valid — VERIFY then simplify), the T-9 harness rate
redefinition to ρ.

New hooks (Transmuter → SacrificeLedger, SET-ONCE both directions):
`onYield(asset, junior, R, S)` at addRevenue + distributeSwapFees;
`onLoss(asset, junior, L, Tbefore)` at junior absorb + senior haircut
sites (π := mulDiv(π, Tbefore−L, Tbefore), MIN_PI floor, epoch bump on
wipe — the Transmuter's own `total_staked −= L` is UNCHANGED);
`onTouch(user, asset, junior, vtOld, vtNew)` at enter/exit/draw/repay/
transfer(×2); `currentD(asset, junior)` and `claimOf(user, asset,
junior)` views for mint math, exit math, and `previewSettledBalance`.

**requestTrancheUpdate policy**: tithe debt cannot cross tranche ledgers
(each tranche has its own Y/π), and leaving d behind on a shrunken vt
would resurrect the negative-claim clamp. RULED-ADAPTATION: after the
touch, a tranche-update REMOVE on a position with outstanding d > 0
reverts (`SacrificeDebtOutstanding`); managers of sacrificers route
through exit+re-enter (which settles the debt) instead. Rare,
manager-only path; conservative and conservation-exact.

**Debt on transfer**: `transferDepositOwnership` moves debt pro-rata
with the shares (`d_move = d·x/vt`, receiver inherits — conservation and
order-independence preserved; receiver's future accrual runs at their
own r).
