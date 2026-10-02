# CS-3 discovery-AUM maturation simulation

**Date:** 2026-09-10 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Compare immediate stale-rate discovery weight, time-matured discovery
weight, and a conditional blended-rate rekey sensitivity. This is a one-deposit
sensitivity sweep. It predates the final exposure-basis ruling and is not an
implementation safety proof.

## Owner ruling after the sweep

Both lender-facing weights use authenticated live Transmuter exposure, not
tracked AUM or physical asset location (protocol owner decision 2026-09-10):

```text
liveExposure = drawnOf - retiredOf - redeemedOf
redemptionWeight = liveExposure immediately
avoidanceWeight  = matured subset of liveExposure, reaching full weight in <= 7d
```

Capital that never consumes Transmuter liquidity has zero lender-facing weight.
Exact `trackedAum` remains the separate principal/share/solvency/backing and
protocol-obligation ledger. Successful share-backed redemption closes exposure
immediately; converting the resulting CDT recall buffer back to the paired asset
is a fresh draw with age zero. Venue/idle/buffer movement by itself changes no
exposure weight.

The CSV therefore remains useful only as arithmetic sensitivity: reinterpret
its synthetic `deposit` as a same-sized new Transmuter draw when considering
avoidance influence. Its exact-AUM and gross-obligation columns are not the
production lender-weight basis. The owner selected a maximum maturation duration
of seven days, while the exact duration, curve, and partial-closure lot order
remain open.

Current production cannot enforce this model. `drawForVault` and
`retireForVault` update only `drawnOf` and `retiredOf`
(`contracts/Transmuter.sol:2232-2269`); no authenticated `redeemedOf` closure
exists. `RedemptionEngine.redeem` also accepts wallet CDT directly
(`contracts/RedemptionEngine.sol:131-149`), so its current service cannot prove
that a Transmuter lender share was extinguished. The target engine is
`onlyTransmuter` and burns the exact inverse internal tranche-share value after
actual paired-asset service is known.

## Acceptance gate and assumptions

The pre-run gate was all requested invariants passing and exactly **6,912**
scenario rows. A failed assertion or write returns a nonzero CLI status
(`tools/simulations/curator_discovery_maturation.py:419-460`).

| Input | Modeled value |
|---|---|
| Baseline | 100m CDT: 4m at 1%, 4m at 3%, 10m at 8%, 82m at 12% (`curator_discovery_maturation.py:124-129`) |
| Amount precision | Integer 18-decimal CDT atoms; tables display six decimal places |
| Baseline avoidance | 266.666666 bp: cheapest 9m includes 4m at 1%, 4m at 3%, and a partial 1m at 8% |
| Attack targets | Downward into the 1% vault; upward into the 8% vault |
| Rate buckets | Every observed APR floors to a fixed 0.1 percentage-point band (`curator_discovery_maturation.py:132-133`) |
| Maturation | Historical candidate: `floor(deposit × min(elapsed,H) / H)`; production applies the selected bounded rule to new live exposure (`curator_discovery_maturation.py:136-139`) |
| Blended-rekey sensitivity | Assume new AUM earns 0/25/50/100% of the incumbent venue APR; the resulting ending-AUM blended rate floors to a band and rekeys the target vault's already-active discovery AUM (`curator_discovery_maturation.py:142-158`) |
| Gross incremental protocol obligation | Historical diagnostic: `attackAum × declaredAPR × holding / 365 days`, in CDT. Production obligation uses exact tracked AUM and settles in paired asset; this column is not a lender-weight formula (`curator_discovery_maturation.py:208-211`) |

The other vaults, rates, and AUM remain static. The model excludes transaction
fees, market reaction, slippage, capital opportunity cost beyond declared APR,
and any separate identity/bond/admission gate. It also excludes gain
construction, funding cadence, prior open-cycle exposure, high-water accounting,
and payment caps. Results isolate discovery accounting; they are not equilibrium,
profitability, or settlement-correctness claims.

```text
tracked-AUM deposit D ----------> solvency/backing/obligation only
authenticated Transmuter draw X -> redemption exposure +X immediately
                               -> pending avoidance +X
                                  -> matured exposure under H <= 7d
authenticated close Y ----------> redemption exposure -Y immediately
redraw after close --------------> new age-zero exposure
```

The cheapest-depth calculation consumes the final boundary vault only for the
remaining selected amount (`curator_discovery_maturation.py:161-182`).

## Results

Immediate stale weighting has no time barrier:

| Attack (% of system AUM) | Downward shift (bp) | Upward shift (bp) |
|---:|---:|---:|
| 1% | -71.727172 | +5.280528 |
| 5% | -157.142857 | +25.396825 |
| 10% | -166.666666 | +48.484848 |
| 25% | -166.666666 | +106.666666 |
| 50% | -166.666666 | +177.777777 |
| 100% | -166.666666 | +266.666666 |

With `H = 7d`, a 100m CDT position held for one second matures only 165.343915
CDT: the stale-band shifts fall to **-0.011978 bp** downward and **+0.000881 bp**
upward. Maturation is a delay, not a cap. After one day, 50m of downward capital
matures 7.143m and already saturates the cheapest slice at 1%, recreating the
full **-166.666666 bp** stale-rate shift. A 100m upward position held one day
produces **+66.666666 bp** under the same seven-day horizon.

Under the assumed blended-rate rekey, a rate change can dominate before new
discovery weight matures. The table fixes attack size at 100m and lets the full
attack mature:

| New AUM earns incumbent APR | Low target shift (bp) | High target shift (bp) |
|---:|---:|---:|
| 0% | **-266.666666** | **-196.666666** |
| 25% | -246.666666 | -50.000000 |
| 50% | -216.666666 | +61.111111 |
| 100% | -166.666666 | **+266.666666** |

The full-grid blended-rekey extremes are -266.666666 bp downward and
+266.666666 bp upward. Conditionally, a 100m deposit into the high target that
earns 0% shifts avoidance **-196.666666 bp after one second even with `H = 7d`**.
Only 165.343915 new CDT has matured, but the assumed ending-AUM blend moves the
high target from 8% to the 0.7% band and rekeys its 10m incumbent discovery
weight. This is not a validated settlement attack. If accepted capital really
earns less, lowering the vault's observed rate is the correct discovery signal;
the atomic admission rule is one determinant of whether under-earning capital
can reach this state. Maturation blocks stale weight injection but does not
isolate incumbent weight from a real vault-wide performance change.

The maximum modeled hold is seven days. The historical sweep's gross
incremental protocol-obligation diagnostic for a 100m CDT position at that hold
is shown below; it does not define the new exposure weights or paired-asset
funding path:

| Declared APR | Gross obligation (CDT) |
|---:|---:|
| 1% | 19,178.082191 |
| 5% | 95,890.410958 |
| 10% | 191,780.821917 |

## Tradeoffs preserved from the historical sweep

| Option | Benefit shown by the sweep | Cost or residual exposure |
|---|---|---|
| Immediate stale weight | New exposure affects discovery without delay or pending state | Same-transaction injection gets the full stale band immediately |
| Exposure-seconds maturation | Same-transaction weight is zero; short-hold influence scales with `t/H` | Large cheap exposure can still fill the 9% slice before `H`; honest new exposure is delayed too |
| Maturation plus one blended vault band | Reflects the assumed earning rate across ending AUM | Real underperformance can move incumbent active weight before new AUM matures; reachability depends on admission and accounting rules |
| Separate rate cohorts | Would isolate incumbent discovery from new-AUM dilution | Adds cohort state, update, withdrawal-order, and aggregation complexity; not modeled as a recommendation |

## Historical machine-checkable invariants and reproduction

`run_self_tests()` checks the partial boundary, band floor, and the following
requested invariants (`curator_discovery_maturation.py:333-390`):

| Invariant | Result |
|---|---|
| No same-transaction weight | PASS |
| `discoveryAum <= exactAum` | PASS |
| Monotonic maturation | PASS |
| Full maturation by `H` | PASS |
| Withdrawal removes pending first | PASS |
| No horizon or holding time above 7 days | PASS |

Reproduce from the repository root:

```bash
python3 -m py_compile tools/simulations/curator_discovery_maturation.py
python3 tools/simulations/curator_discovery_maturation.py --self-test-only
python3 tools/simulations/curator_discovery_maturation.py \
  --output tools/simulations/results/curator_discovery_maturation.csv
```

Observed: **8/8 self-tests passed**, **6,912/6,912 rows emitted**, process exit
status 0. CSV SHA-256:
`befaf1b2541f002cb0bcb61a4d8445b264809ee75cc1581d5e37cd2f4787488e`.

## Limits and next harness

No maturation horizon at or below seven days imposes a hard influence cap: it
only delays full weight until `t = H`. Seven days is the owner-set maximum, not
a silently selected exact duration or curve.

The next event-driven model and real-contract Foundry harness must cover:

- no-draw deposits give both weights zero;
- a draw gives full redemption weight and zero initial avoidance weight;
- exact `7d-1`, `7d`, and `7d+1` boundaries for the selected rule;
- staggered and split draws plus checkpoint/remainder partition invariance;
- partial closure under pending-first, matured-first, and proportional candidate
  policies before one is selected;
- draw-retire-redraw and draw-redeem-redraw reset age;
- venue, idle, and CDT-buffer moves conserve exposure;
- successful share-backed redemption and principal retirement close exposure
  once, while loss does not erase an unpaid lender claim;
- pending-period paired-asset yield is counted from draw time when weight
  matures; and
- repeated turnover, full exit, multi-vault cheapest-9%, `$5`, and band-boundary
  sequences leave no ghost exposure or aggregate-tree drift.

Core properties are `0 <= avoidanceWeight <= redemptionWeight == liveExposure`,
no-draw capital has zero lender-facing weight, closure reduces redemption weight
immediately, and the tree aggregate equals eligible matured exposure. Those
stateful cases are outside this one-deposit grid.
