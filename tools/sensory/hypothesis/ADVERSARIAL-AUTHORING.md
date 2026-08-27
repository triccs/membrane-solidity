# Adversarial hypothesis authoring — rules & false-positive traps

Read before writing any adversarial suite. These are the landmines recon
surfaced: behaviors that LOOK like bugs but are correct by design. A hypothesis
that asserts one of these as broken is a false positive — it wastes a real
sandbox run and, worse, trains the corpus to cry wolf. Encode the CORRECT
invariant (often "this asymmetry holds / this is permissionless on purpose")
so the suite documents the design instead of fighting it.

## Observation-step vocabulary (NEW — unlocks adversarial predicates)

The harness gains a step form `{"do": "<observation>", "args": {...}}` whose
result is addressable as `$N` exactly like an action. These read-only
observations are being added to `sandbox/observe.ts` and exposed by the harness
in parallel; author predicates against them freely:

- `debtBasket` → `{cdt_minted, pending_revenue, ...}` (Debt.basket fields)
- `tokenTotalSupply {token}` → `{value}` — token = "CDT"|"MBRN"|"WETH"|address
- `tokenBalanceOf {token, account}` → `{value}`
- `oracleGetPrice {denom}` → `{price, updatedAt}`
- `oracleIsPriceSafe {denom}` → `{safe}`
- `viewCall {contract, fn, args}` → `{value}` — escape hatch for any getter
  (contract = name in world.json or address; fn = solidity signature; args = string[])
- `readStorage {contract, slotOrVar}` → `{value}` (already exists)
- `positionState {positionId, owner}` (already exists; fields per CONTRACT-SANDBOX.md)

Reference their fields in predicate paths as `$N.value`, `$N.cdt_minted`,
`$N.price`, `$N.safe`, etc. Prefer a named observation over `viewCall` when one
exists (clearer suites); use `viewCall` for anything unlisted rather than
inventing a new named observation.

**Cross-step comparison is supported.** A predicate's `value` field may itself
be a `$N.field` reference (resolved against the same step context as `path`),
so before/after and cross-run comparisons work directly:
`{"path": "$5.cdt_minted", "op": "eq", "value": "$1.cdt_minted"}` (conservation
held across the mutation between steps 1 and 5). Use this for round-trips,
conservation deltas, and "quantity A scaled while quantity B stayed flat"
exploit predicates. Do not mark a hypothesis pending for "can't compare two
observations" — you can.

## The adversarial record shape

Adversarial hypotheses use the same suite schema as the behavioral ones, plus:
- `class`: one of `conversion-rate | accounting | oracle | access-control |
  griefing | precision`.
- `severity`: `canary | invariant | exploit` — exploit = a predicate whose
  FAILURE would be a real vulnerability; canary = "this stays inert"; invariant
  = conservation/round-trip that must hold exactly or within a stated dust bound.
- `expect`: `holds` (the invariant should hold — predicates encode the safe
  state) or `reverts`/`guarded` (the adversarial action should be rejected).
- `basis`: file:line of the governing code (required, as before).
- `dust`: optional `{bound, direction}` — for inequalities, the max tolerated
  drift and who it may favor (`borrower` | `protocol` | `none`). A conversion
  hypothesis with `direction: protocol` and any nonzero observed drift is a
  real finding (the protocol must never round in its own favor here).

Predicate ops available: exists / absent / eq / lt / gt / approx / reverts.
For "A ≤ B" inequalities use two steps + an `lt`/`eq`-with-tolerance predicate
against the captured values (the harness resolves `$N.field`).

## FALSE-POSITIVE TRAPS — do not assert these as bugs

1. **CDT totalSupply ≠ Σ position debt.** `Debt.basket.cdt_minted` tracks
   PRINCIPAL only (Debt.sol:262-289); accrued interest goes to
   `pending_revenue` and is never minted (Debt.sol:217-231). The correct
   conservation invariant is `cdt.totalSupply() == Debt.basket.cdt_minted ±
   genesis offset` (Debt.sol:65-72). A "supply == principal+interest" assertion
   is false BY DESIGN. Encode the correct one.
2. **Custodied denoms don't live in the CDP balance.** `isCustodiedDenom`
   (Cdp.sol:443) routes to a per-position clone (Cdp.sol:1221). Pooled-denom
   invariant: `assetToken[d].balanceOf(cdp) == Σ collateral_assets[d]`. Custodied
   invariant must be per-clone. Mixing them is a wrong-invariant trap. The
   sandbox lists WETH (pooled) — assert the pooled form; mark custodied NEEDS-ACTION.
3. **`rate_index` / `peg_rate_index` are DEAD fields.** Set once to 1e18
   (Cdp.sol:1255-1256), never read/written elsewhere. Do NOT build a
   "monotonic rate_index" hypothesis. DO build a cheap `canary`: they stay
   == 1e18 forever (if that ever changes, something silently wired them).
4. **Accrual is sub-additive, not additive.** `accrue(A)+accrue(B) ≤
   accrue(A+B)`, floor division (Math.sol:85-100, Lean thm
   `InterestAccrual.accrued_additive`). Assert the INEQUALITY (≤), with
   `dust {direction: borrower}` — many small accruals under-charge; that dust
   is expected and borrower-favorable. Asserting equality is wrong.
5. **`deposit` and `repay` are permissionless by design.** No `_authorizedFor`
   gate (Aave-style pay-for-anyone). `impersonate(rando)` → `deposit(pid,
   victim, funds)` SUCCEEDS — that's correct. Only `withdraw`/`increaseDebt`
   are owner-gated (Cdp.sol:1306/1425). Encode the asymmetry: deposit/repay by
   a stranger = holds; withdraw/borrow by a stranger = reverts PositionNotFound.
6. **CORRECTED — `repay` is NOT price-independent.** (This trap was written
   wrong and verified wrong; the correction is itself finding D4.) `repay`
   skips the *explicit* `_requirePriceSafe` gate, but its STEP 6 calls
   `_assertPositionSolventPostOp` (Cdp.sol:2058), which re-reads the oracle
   (Cdp.sol:4116-4119) inside a `try/catch {}` that leaves `price = 0` on a
   revert. Zero price ⇒ `collateralBackedUSD == 0` ⇒ any residual debt trips
   `PositionUnsolventPostOp` (Cdp.sol:4135).
   So under a stale/unsafe price: a **partial** repay REVERTS; only a
   debt-clearing repay survives (`debtValueUSD == 0` fails the `>` test).
   Do not assert "repay succeeds while stale" — it doesn't. Assert the real
   pair: fresh-price partial repay succeeds; stale-price partial repay reverts
   `PositionUnsolventPostOp`. See DIAGNOSES.md D4 for why this is a finding
   rather than merely a quirk.
7. **mulRatio floors everywhere** (Math.sol:53-55) — dust always favors the
   payer/borrower, never the protocol. The strong invariant: no action
   sequence ever leaves the protocol strictly better off than exact-real
   arithmetic. A conversion hypothesis that finds protocol-favorable drift IS
   a finding; borrower-favorable dust within bound is not.
8. **`notFrozen` is a no-op** (Cdp.sol:775-777) and `freezeTimer.endTime` is
   never written. "Action blocked while frozen" is vacuous under our action
   set. Mark NEEDS-ACTION, don't assert.

## The two sharpest conversion-rate exploits (author these carefully)

Both hinge on `creditPrice = oracle.getPrice(cdtDenom)` entering debt valuation.
PREREQUISITE (being verified live): `setPrice` can target the CDT denom. If it
cannot, mark both `pending` with that reason — do NOT fabricate a pass.

- **creditPrice divergence (Cdp.sol:329-336 par-debt `insolvent()` vs
  Cdp.sol:4103-4106 creditPrice-scaled postOp).** The primary solvency gate
  values debt at PAR (1 CDT = $1); the postOp check scales by creditPrice.
  Exploit hypothesis: borrow to the par-debt edge, then `setPrice(CDT, >1e18)`
  → a subsequent `increaseDebt` can revert `PositionUnsolventPostOp` though the
  par gate passes → griefing/DoS. `severity: exploit`, `expect: holds` means
  the two valuations must NOT be forceable into contradiction; if they can be,
  the predicate FAILS and that's the finding.
- **Liquidation fee scales with creditPrice, debt-repaid does not
  (LiquidationEngine.sol:1450 fee-side repayValue vs :2178/:2227-2229 repay
  round-trip where creditPrice cancels).** Exploit: liquidate the same position
  at creditPrice 1e18 vs 5e18; `creditRepayAmount` (debt cleared) should be
  ~flat while collateral fee legs scale ~5×. Predicate: fee ratio ≈ price ratio
  while debt-cleared ratio ≈ 1. If fees scale with a manipulable feed
  independent of work done, that's the exploit. Use `traceLastTx` to read the
  fee legs. `severity: exploit`.

## Griefing / timer (LiquidationEngine._step2_collateralAssess)

- Stale-timer amnesty at `≥ 2×liquidationDelay` (LE.sol:1309-1313): timer
  clears free, fresh window on re-entry. Documented intentional — the
  hypothesis is "a position oscillated across the boundary via setPrice+warp
  never reaches DelayExpired," `severity: griefing`, `expect: holds` meaning the
  design bound holds (it never breaches the primary insolvent() gate either, so
  it's safe) — encode that it CANNOT be chained to dodge a true (par-insolvent)
  liquidation.
- Withdraw-during-armed-timer cross-function seam (withdraw checks avgMaxLtv,
  Cdp.sol:1396, not the delay-band immediateThreshold; no timer cross-check).
  `severity: exploit`, untested — arm a timer, withdraw to just above the
  primary line, assert the position can't extract more collateral than a
  no-timer withdraw would allow.

## What is NOT reachable (mark pending with reason)

operator-delegation approval; setInstantLiquidationMode; governance config
changes (LTV/cap/freeze); malicious/reentrant/fee-on-transfer ERC20; Transmuter
peg-debt overload (our borrow = 3-arg simple); Acquisition window. Each is a
legitimate `pending` hypothesis with the NEEDS-ACTION reason — a precise
pending beats a fabricated pass.
