# Sensory-loop diagnoses

## D6 — RETRACTED. Not an exploit. (kept as a worked example of a false finding)

**I filed this as a confirmed exploit on the strength of a single failing
predicate, without a control run. That was wrong.** A control disproved it
within the hour. The record is kept because the retraction is more instructive
than the claim was.

### The control that killed it

| run | CDT oracle | creditPrice actually used | CallerFeePaid | debtRepaid |
|---|---|---|---|---|
| h2 leg (cp 1.0) | 1.0e18 | **1.0e18** | 111138716756107651 | 6630434782608695535000 |
| h2 leg (cp 1.1) | 1.1e18 | **1.0e18** | 111138718111219618 | 6630434803288994643075 |
| control A (cp 1.0) | 1.0e18 | 1.0e18 | 111138716758393367 | 6630434782608695535000 |
| control A′ (cp 1.0, later block) | 1.0e18 | 1.0e18 | 111138716669250509 | 6630434782608695535000 |
| control B (cp 1.1) | 1.1e18 | 1.0e18 | 111138716545821938 | 6630434782608695535000 |

The 1.1×/1.0× fee ratio is 1.0000000122 (+1.355e9 wei) — but the **same-price**
control A′ moved the fee by −8.9e7 wei and B by −2.1e8 wei. The jitter exists
with no price change at all, so it is not scaling. `debtRepaid` is identical
(Δ = 0) across the control.

**Real cause of the wobble:** the basefee-linear gas stipend riding on the caller
fee ([LiquidationEngine.sol:749-752], `STIPEND_REF_VALUE * block.basefee /
STIPEND_REF_BASEFEE`, consumed at [LE.sol:1464]). No `eq` predicate can ever be
satisfied across two separately-mined liquidations — the hypothesis was
**unsatisfiable by construction**, independent of the protocol.

**Why the lever was inert (the finding underneath):** `Cdp.cdtDenom ==
bytes32(0)` on the deployed sandbox, so `_creditPriceForController`
([Cdp.sol:4561-4574]) short-circuits and never reads the CDT feed at all —
even though `oracle.getPrice(CDT)` returns 1.1e18 with `isPriceSafe == true`.
h1, h2 and h9 are therefore **vacuous with respect to their manipulation**: they
were not testing what they claimed. Tracked separately as D7.

### The lesson, which is the point of keeping this

A **failing** hypothesis is not automatically a finding. It earns the same
adversarial verification as a passing one — here, a control run holding the
manipulated variable fixed, which would have shown the jitter immediately. The
suite's own `prereq` clause had already anticipated this exact case ("if
setPrice(CDT) does not land, flip h1/h2/h9 to pending"); I did not check it
before filing. Cost: one wrong task chip, retracted.

---

## D7 — `Cdp.cdtDenom` is zero on the deployed system — CONFIRMED CODE, FIXED 2026-08-15

Live probe of the sandbox deployment: `Cdp.cdtDenom == bytes32(0)`, while
`Cdp.oracle` is correctly wired and `creditPriceSnapshot == 1e18`. Yet
[script/DeployFullSystem.s.sol:352] does specify `cdtDenom: bytes32("CDT")`.

**Consequence:** `_creditPriceForController` ([Cdp.sol:4561-4574]) short-circuits
on the zero denom and never consults the CDT oracle, silently falling back to
the snapshot/peg. Every credit-price-dependent path therefore runs on a constant
rather than a market price, and no error is raised — the system behaves as though
the CDT feed does not exist.

**Attribution: CODE.** Not a sandbox artifact. Settled by four independent lines:

1. *The premise was a misread.* [DeployFullSystem.s.sol:352] is the `cdtDenom`
   field of **`Auction.Config`** (the struct literal opens at :350), not the
   CDP's. It sits three lines below `new Cdp(cp)` at :347, and that adjacency is
   the whole illusion. [DeployLiquidationCore.s.sol:148] is the same trap.
2. *`cdtDenom` has exactly one writer, and nothing called it.* It is NOT a field
   of `Cdp.ConstructorParams` ([Cdp.sol:823-836]) and is NOT touched by
   `initialize(...)` ([DeployFullSystem.s.sol:563-571] passes seven addresses,
   none of them a denom). `setCdtDenom` ([Cdp.sol:1011]) is the sole writer, and a
   repo-wide grep found ZERO call sites in `contracts/`, `script/`, `test/`,
   `tools/` — the only non-definition hits were a test comment noting its absence
   and a spec setter list. There is no path by which any deploy could have set it.
3. *Wrong-address probe ruled out.* The script contains exactly one `new Cdp(`;
   `world.ts` recovers the address from that CREATE's broadcast receipt
   ([world.ts:336-349]), so there is no second instance to confuse it with.
4. *Already corroborated live, in this very file.* The D6 control table above is
   the smoking gun read backwards: with the CDT oracle at **1.1e18**, the
   creditPrice actually used was **1.0e18**, in every leg. That table was
   recorded to retract D6; it is simultaneously direct on-chain proof of D7.

**Fix (2026-08-15).** Two halves, and the second is the load-bearing one:

- *Wiring.* `DeployFullSystem._wire` now calls
  `s.cdp.setCdtDenom(bytes32("CDT"))` alongside `setAssetToken`.
- *Legibility.* The ladder stays non-reverting on purpose — a broken oracle must
  not DoS borrow-rate refresh — so "fail loudly at read time" was the wrong
  remedy. Instead `_creditPriceWithSource` now reports WHICH RUNG produced the
  price, exposed as `Cdp.creditPriceSource()` returning
  `Unconfigured` / `Oracle` / `OracleDegraded`. Prices are unchanged by tier and
  nothing branches on it; the loud failure moved to DEPLOY TIME, where two
  `require`s in `_assertConformance` reject `cdtDenom == 0` and
  `source == Unconfigured`. `OracleDegraded` is kept distinct from `Unconfigured`
  so the gate does not fire on a healthy system whose feed is merely
  circuit-broken. Non-vacuity of the gate was verified by negative control:
  removing the setter call reverts the deploy sim.

**The class, again.** This is D4's shape — an unknown state rendering as a
confident known one. An unset credit-price source returned `1e18`, which is
exactly what a healthy feed at peg returns, so no probe could tell them apart.
That is why the remedy is a source signal rather than a better default: the bug
was never the value, it was that the value carried no provenance.

**Ratchet:** `test_D7_CreditPrice_*` in `test/Cdp.t.sol` (4 tests) — the
unconfigured path (live off-peg feed ignored, consumer path on the constant),
the configured path (feed honoured and tracked), degraded, and the terminal peg
rung. Plus the deploy gate itself.

**Consequence for the sensory corpus:** `conversion-rate` h1/h2/h9 were vacuous,
not failing — their `setPrice(CDT, …)` lever could never reach the CDP. Their
suite `prereq` correctly predicted exactly this and said to flip them to pending.
With the wiring fixed the lever is live and they become meaningful for the first
time; they need a re-run, not an edit.

---

### Original (incorrect) claim, retained for the record

**Found by:** `conversion-rate/h2-liqfee-scales-with-creditprice`, FAIL(repro) on
the 2026-08-15 corpus run. The hypothesis predicted the fee would be **equal**
across two liquidations of an identical position differing only in the CDT
creditPrice (1.0× vs 1.1×). It was not.

**Observed:** same position, same collateral, same debt cleared — only the CDT
price feed moved — and `CallerFeePaid.amount` differed
(`$10` leg = 111138716445250507 ≈ 0.1111e18). Exact ratio and the paired
`LiquidationOutcomeFinalized.debtRepaid` values are being extracted; the
qualitative result (fees differ, debt retired does not) is confirmed.

**Mechanism (from the earlier adversarial map, now confirmed live):**
`_getRepayQuantities` ([LiquidationEngine.sol:2178,2227-2229]) converts to value
by `creditPrice` and back again, so creditPrice **algebraically cancels** — the
CDT amount targeted for repayment is (mod flooring) independent of it. But
`_step9_feeTransfer` **independently recomputes** `repayValue = creditPrice ×
repayTarget` ([LiquidationEngine.sol:1450]) and feeds that into
`_feeAmountForAsset` ([LE.sol:2104-2140]) and `_applyFeeCap` ([LE.sol:2072-2086]).
Both the caller fee and the protocol fee — paid in **collateral** — are therefore
linear in `creditPrice`, while the debt actually retired is not.

**Why it matters:** a liquidator (or anyone able to move the CDT feed) can inflate
the collateral extracted from a borrower without clearing proportionally more
debt. The borrower loses collateral to fees for the same debt relief. This is the
collateral↔state conversion-rate divergence the owner asked to be prioritised.

**Attribution: code.** Not a spec/port question like D4 — the two call sites
simply disagree about whether creditPrice belongs in the fee basis.

**Ratchet:** `h2-liqfee-scales-with-creditprice` is the executable regression and
is CORRECTLY written — its failure is the finding. Do not edit it to go green;
it flips when the fee basis is fixed.

**Caveat to check when fixing:** `currentLtv` is itself creditPrice-scaled
([Cdp.sol:3816], consumed at [LE.sol:693,730,1282]), so the fee ramp
(`callerRate`, [LE.sol:1470-1480]) has a second, indirect creditPrice dependence.
Fixing only line 1450 may leave that path. Decide deliberately whether fees
should be denominated in par debt or in credit-priced value — and apply it in
both places.

---

# Earlier diagnoses — first closed-loop run (2026-08-14)

Each entry is a completed perceive → act → sense → diagnose cycle: the failing
hypothesis, the evidence chain (sandbox observation → code-graph localization →
source confirmation), the attribution, and the ratchet status. The failing
suite hypotheses under `suites/` are the executable regression corpus — they
stay red until the code changes, then flip green.

---

## D1 — The 8-hour liquidation-delay timer is unreachable (code)

**Hypotheses failed:** `liquidation-timer/*` — all 4, reproducible.
`LiquidationTimerStarted` never fires at any LTV.

**Evidence chain:**
1. *Sandbox:* with WETH maxLtv 80e16 and deploy-time `WETH_THRESHOLD_TO_DELAY
   = 4e16`, the predicted delay band is (80%, 83.2%]. Observed:
   `positionCollateral` returns `avgMaxThresholdToDelay = 0`, so
   `immediateThreshold` collapses to `avgMaxLtv` and the band is empty.
2. *Code graph:* `get_callers(_immediateThreshold)` →
   `LiquidationEngine._step2_collateralAssess` @1131; the threshold input
   aggregates per-position CAsset fields, not the Collateral registry.
3. *Source:* [Cdp.sol:1230-1232] reads `max_LTV` FRESH from
   `collateral.currentMaxLTV(f.denom)` on every deposit — but
   [Cdp.sol:1245] hardcodes `max_threshold_to_delay: 0` in the same CAsset
   literal, and the merge branch [Cdp.sol:1249-1251] updates the LTV fields
   while never touching `max_threshold_to_delay`. The registry stores and
   governs the field ([Collateral.sol:48, :208, :232]) — positions just never
   inherit it.

**Attribution: code.** One field dropped in the registry→position propagation;
its siblings propagate. The entire timer/SavedByDelay/DelayExpired subsystem
([LiquidationEngine.sol:1131-1206]) is dead code under every deploy, and the
`WETH_THRESHOLD_TO_DELAY` deploy parameter is inert.

**Fix direction:** read the field from Collateral alongside `currentMaxLTV`
(new registry getter or widen the existing one), set it in both CAsset
branches. Port-parity check against the Rust source's basket-asset stamping
recommended before the fix (the Rust original is not vendored in this repo).

**Ratchet:** the 4 timer hypotheses are the regression tests; additionally a
Foundry test asserting `positionCollateral(...).avgMaxThresholdToDelay ==
collateral.max_threshold_to_delay(WETH)` after deposit should land with the fix.

---

## D2 — No liquidation can execute in the partial band (80%, 100%) (code)

**Hypotheses failed:** `partial-liquidation/partial-survives-toward-borrow-ltv`
(reproducible). Sandbox at 88% LTV: `Cdp.liquidate` reverts
`PositionUnsolventPostOp(debt 11818e18 > backed 10788e18)`.

**Evidence chain:**
1. *Sandbox:* liquidation attempts at 82–95% LTV all revert with
   `PositionUnsolventPostOp`; at ≥100% LTV the full-close path succeeds
   (outcome=Immediate, all collateral seized).
2. *Code graph:* `get_callers(_getRepayQuantities)` →
   `_step2_collateralAssess` @1235; trace shows the revert originates in
   `Cdp._assertPositionSolventPostOp` after the engine's partial repay.
3. *Source:* [LiquidationEngine.sol:1978-1984] computes
   `repay = ((L − T)/L) · loan` (T = avgMaxBorrowLtv). Solving the actual
   constraint — post-LTV ≤ T with seized value ≈ repaid value — requires
   `repay = ((L − T)/(L·(1 − T))) · loan`, i.e. the implemented formula
   under-repays by the factor `1/(1 − T)` = **5×** at T = 0.8. The position
   therefore remains above maxLtv after the partial repay, and
   `_assertPositionSolventPostOp` ([Cdp.sol:4039], reached from
   `Cdp.liquidate` @2207) reverts the whole transaction.

**Attribution: code — with a port-semantics nuance.** The formula's comment
cites `liquidations.rs:475-482`, so it may be faithful to the Rust original;
in a CosmWasm setting an under-repay is self-healing (the position stays
liquidatable; repeated keeper calls converge geometrically). The Solidity port
wraps liquidation in a post-op *solvency* assertion, which converts
"under-repay, converge next call" into "revert, converge never". The defect is
the formula × assertion interaction; fixing either resolves it (correct the
frac denominator to `L·(1−T)`, or relax the liquidation-path assertion to
require improvement rather than full solvency). Formula fix is the smaller
surface and lands the position exactly at borrowable LTV, which is the
documented intent.

**Ratchet:** `partial-survives-toward-borrow-ltv` is the executable regression.
On fix, the observed post-liquidation LTV becomes the pinned expected value in
the suite (currently asserted loosely as "reduced, survives").

---

## D3 — Redemption serves zero on any fresh deploy (code/wiring, observed while pending)

Not a failed hypothesis (both redemption hypotheses are `pending` with
reasons), but the pending-analysis surfaced a verified impl/doc mismatch:
`CuratorRegistry.setAum` is gated to `msg.sender == vault`
([CuratorRegistry.sol:533-534]) yet `CuratorVault.sol` never calls it, so
`reportedAum` stays 0 and `RedemptionEngine._walk` skips every vault
([RedemptionEngine.sol:245]) — `redeem` pulls the caller's CDT and opens a
claim while serving nothing. Also: `RedemptionEngine.redeem` does not touch CDP
positions at all (it draws on CuratorVaults) — the original hypothesis premise
was wrong; recorded as an expectation-attribution in the run ledger.

---

## D4 — A borrower cannot partially repay while the oracle is stale (code)

**Found without running anything** — surfaced by an agent authoring the oracle
suite, which contradicted a trap I had written into ADVERSARIAL-AUTHORING.md.
I verified the contradiction was correct and the trap was wrong; the doc is
fixed. Recording it here because the mechanism is a genuine safety inversion.

**Evidence chain (all confirmed by direct read):**
1. `repay` skips the explicit `_requirePriceSafe` gate, but its STEP 6 calls
   `_assertPositionSolventPostOp(p)` — [Cdp.sol:2058].
2. That helper re-reads the oracle per collateral asset inside
   `try oracle.getPrice(...) { price = px; } catch {}` — [Cdp.sol:4116-4119].
   A stale/reverting oracle is swallowed, leaving **`price = 0`**.
3. Zero price ⇒ `collateralBackedUSD == 0` ([Cdp.sol:4127-4132]) ⇒
   `debtValueUSD > 0` trips `revert PositionUnsolventPostOp` ([Cdp.sol:4135]).

**Consequence.** During an oracle outage every risk-*reducing* partial repay
reverts. Only a debt-clearing repay survives (`debtValueUSD == 0` fails the
`>` test) — and clearing requires acquiring interest-covering CDT externally,
which the borrower generally cannot do mid-outage.

**Attribution: code.** Two distinct defects compose:
- *The `catch {}` is maximally punitive.* Treating "oracle unavailable" as
  "collateral is worthless" is the harshest possible interpretation. Failing
  loudly (revert with a distinct `PriceUnavailable`) would at least be honest;
  silently valuing collateral at zero manufactures insolvency out of an
  infrastructure failure.
- *The gate is applied to the wrong direction of travel.* A post-op solvency
  assertion is right for actions that *increase* risk (borrow, withdraw). For
  repay — which strictly reduces debt and cannot worsen the ratio — it inverts
  the intent: the protocol blocks the user from de-risking exactly when risk is
  highest and prices are unknown. When the oracle recovers at a worse price the
  same position is then liquidatable, despite the borrower having tried to save
  it.

**Severity: liveness / user-harm, not fund-loss.** Nothing is stolen and no
invariant breaks; the protocol is over-conservative, not exploitable. It earns a
fix because it is precisely the scenario that produces incident post-mortems.

**OWNER RULING (2026-08-15) — supersedes my weaker framing above.** Two parts:

1. **Repay must NEVER be blocked by oracle state.** Not "should ideally not" —
   never. Blocking repay raises risk for *both* the user and the protocol in
   every scenario: the user cannot de-risk, and the protocol keeps a position it
   could have had partially retired for free. There is no oracle condition under
   which refusing a repayment is the safer choice. My "liveness, not fund-loss"
   severity call was therefore too soft — a mechanism that reliably increases
   protocol risk during outages is a solvency concern, not a UX one.
   Liquidations being oracle-gated IS correct; the asymmetry is the point.

2. **A ported feature is missing: an oracle price-validity window.** The intended
   design (from the source protocol, not carried into the Solidity port) is that
   reads may use the last-good oracle price for a bounded window, **defaulting
   to 10 minutes**, rather than treating any staleness as "no price." Note the
   deploy already sets `ORACLE_FALLBACK_STALENESS_S = 600` (10 min) — the window
   *value* is present; what is missing is consumers honoring a last-good price
   within it instead of collapsing to zero.

**Corrected fix shape:** (a) make repay unconditionally oracle-independent —
remove it from the post-op absolute-solvency assertion, since repay cannot
increase LTV; and (b) port the price-validity window so that a within-window
last-good price is used by all read paths, with the `catch {}` at Cdp.sol:4119
either honoring it or failing loudly — never silently valuing collateral at
zero. Do NOT ship (a) alone: it fixes the symptom for repay while leaving every
other read path collapsing to zero the moment the feed hiccups.

### Investigation verdict (2026-08-15) — corrects BOTH framings above

**It is not a port gap.** The Quint spec has no auto-cached "serve the last-good
price for N minutes" mechanism either. `prices: Denom -> PriceEntry // last-good
cache` ([specs/quint/shared/oracle.qnt:88]) *looks* like the smoking gun, but it
is written by exactly one action — `SetPrice` ([oracle.qnt:248-262]); every other
action threads it unchanged. It is an **operator-pushed** price, semantically
identical to Solidity's `fallbackPrices` — never populated from successful reads.
Freshness is a binary cutoff throughout ([oracle.qnt:111-112]).

**Where the "10 minutes" memory comes from, and it is real:**
`oracle_time_limit: int` exists in [specs/quint/organs/cdp.qnt:171] with 600 in
the test fixtures — but it is **declared once and never read** by any cdp action
or invariant. In Rust it was a per-call freshness *tightening* knob
([audit/Oracle-parity.md:55] OR-10), collapsed to one global `fallbackStalenessS`
and explicitly closed as "Acceptable simplification. ✓". So the field is real,
the recollection is grounded, and the mechanism was never wired — in either
codebase. Building it is a **NEW mechanism, not a restoration**; framing it as a
port would be wrong and needs its own intentional-divergence entry.

**The owner's repay ruling is spec-backed, and stronger than I stated.**
`repay`'s precondition list ([specs/verbose/01-credit-core.md:487-538]) has no
price gate at all, and its one oracle-touching side-path is try/catch'd with the
spec saying outright that *it never blocks the repayment*
([01-credit-core.md:515-518]). `liquidate` by contrast does gate on prices
([01-credit-core.md:550]). The asymmetry is designed; the port broke it.

**The real defect is port-only.** `_assertPositionSolventPostOp` ("Invariant B")
has no Rust/Quint counterpart — it was added as defense-in-depth to catch
cap-formula drift in `increaseDebt`
([audit/CLEANUP-FREEZE-INV-B-LENDERS.md:19-30]). An invention that exists to
guard `increaseDebt` is what bricks `repay`.

**Structural proof the fix is safe:** on every caller where the assertion is
legitimate, `_requirePriceSafe` has already reverted upstream, so the `catch → 0`
branch is *unreachable*. The zero-price branch is reached **only** on the four
entrypoints where it is wrong: `deposit` (1282), `repay` (2058), `closePosition`
(2612), `accrue` (2642) — 5 of 8 post-op callers are miscategorised, all
risk-reducing or non-elective.

**Scope caveat:** `lastGoodMedian` exists only for route-mode assets
([Oracle.sol:769-770]); genesis/legacy-tier assets have no anchor, so a window
built on it gives them nothing. And `creditPriceSnapshot` ([Cdp.sol:482]) — today
the only last-good-ish path — has **no staleness bound at all**, so the debt side
already enjoys an unbounded last-good while the collateral side gets none.

**Hard constraint:** never route *liquidation eligibility* through a last-good
window. Serving a 10-minute-old price to a liquidator is the toxic-frontier
exposure the gate exists to prevent — and it contradicts the intended asymmetry.

---

## D5 — An oracle blip leaves a recovered borrower's liquidation timer armed (code)

Same bug class as D4, found by the same investigation, and severe enough to
stand alone.

`Cdp._resolvePricesView` ([Cdp.sol:4591]) catches a failed read into
`prices[i] = 0`, which shrinks collateral value and drives `currentLtv` toward
`type(uint256).max` ([Cdp.sol:3816]). The main liquidation path is protected —
[LiquidationEngine.sol:1284] checks `anyAssetFrozen` and reverts. But two
**borrower-protective** entrypoints destructure the same tuple and *discard*
that flag:

- `setInstantLiquidationMode` ([LiquidationEngine.sol:693-695]) → reverts
  `ModeChangeWhileAtRisk()`
- `clearRecoveredTimer` ([LiquidationEngine.sol:730-731]) → reverts
  `PositionNotRecovered()`

**Consequence:** a borrower whose position has genuinely recovered cannot clear
their armed 8-hour timer during a one-asset oracle blip — and is then liquidated
when the feed returns. Oracle unavailability blocking a risk-*reducing* action,
exactly as in D4.

**Attribution: code.** Ship the fix alongside D4's minimal fix; it does not need
to wait for any windowing mechanism.

**Ratchet:** `oracle-adversarial.json` encodes the pair —
`partial-repay-succeeds-on-fresh-price` (control) and
`partial-repay-blocked-by-stale-postop` (the finding). On fix, the second flips.

---

## Environment findings (attribution: environment — sandbox facts, not protocol defects)

- `warpTime` stales all fallback prices (600s window): post-warp, every seeded
  denom (including CDT) must be re-seeded before any oracle-dependent call.
  Encoded in the sandbox `warpTime` docs; suites re-seed after warps.
- The deploy wires `swapRouter` to a dead placeholder and the sell-wall call
  ([Cdp.sol:3868]) is not try/caught — without the sandbox's
  `SandboxSwapRouter` stand-in, every seizure path bricks. Worth a separate
  robustness look (a dead router should degrade, not brick liquidation), but
  on a real deploy the router is real; kept as an observation.
