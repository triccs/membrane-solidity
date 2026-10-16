# Bridge recovery: pointwise transition reference

**Status (2026-10-16): the parent reran the refined suite: 8/8 tests passed,
including exactly 30,940 asserted funding intervals.** Model/test hashes remained
unchanged during the run; the portable [parent record](experiments/carry-bridge-recovery-transition/PARENT_TESTS.json)
and [raw log](experiments/carry-bridge-recovery-transition/parent-tests.log)
preserve the evidence. A fresh independent nonauthor source-only recheck found
no new findings. This exact-integer Python oracle encodes a necessary
acceptance condition for settled historical recovery ownership. It is not a
production representation, a custody proof, a Quint/Lean theorem, a Foundry layer,
a Solidity mutation rate, or a completed protocol conservation proof.

[Reference model](../scripts/experiments/carry_bridge_recovery_transition.py)
and [tests](../scripts/experiments/test_carry_bridge_recovery_transition.py)
require only Python's standard library. Run from the repository root:

```sh
python3 scripts/experiments/test_carry_bridge_recovery_transition.py
```

## Source boundary and required composition

[BridgeRecoveryLedger.sol:139](../contracts/vaults/BridgeRecoveryLedger.sol#L139)
records an ownership epoch/checkpoint and total snapshot shares for each loss lot
(lines 139–153). Its [funding journal](../contracts/vaults/BridgeRecoveryLedger.sol#L224)
changes recovery due/backing (224–230), while `_fundLot` advances cumulative
lot funding (233–235). Its
[`ownerFundedTarget`](../contracts/vaults/BridgeRecoveryLedger.sol#L309)
returns the historical owner's cumulative floor target (309–311).
These source facts do not themselves prove materialization into composite live
owner claims. [CuratorBondEscrow.sol:121](../contracts/vaults/CuratorBondEscrow.sol#L121)
currently prorates the whole `bridgeAvailable` over current shares (121–124).
The [settled GAIN-CAP design:589](CS3-GAIN-CAP-ACCOUNTING-DESIGN.md#L589)
requires automatic restoration of historical owners, without new shares, in the
same transaction as source-linked repayment (589–594).

The reference therefore requires receipt accounting, lifetime cursor advancement,
pointwise live-owner credits and reserve replacement to compose atomically in the
same transaction. A funding journal update followed by an optional later claim
is not evidence of that composition. The Python transition makes this abstract
step indivisible; it implements no Solidity integration or custody mechanism.

## Enumerate, equate, witness

For one immutable historical lot, authenticated owner weights are positive
integers `s_i`, with `S = sum(s_i) > 0`. Already-authenticated cumulative funded
receipts supply `F`. Set

```text
q_i(F) = floor(F * s_i / S)       lifetime owner allocation, not current live balance
Q(F)   = sum_i q_i(F)
R(F)   = F - Q(F)                isolated, unallocated physical reserve
```

The physical bucket `C` has exactly two accounting destinations: surviving live
owner balances `L_i` and source-lot reserves `R_l`. It must satisfy
`C = sum_i L_i + sum_l R_l` in every accepted State. Lifetime cursors are records
of credits already made; adding them as another physical claim would double count.
The initial historical losses/refills are authenticated boundary inputs:
`C_0 = sum_i L_i + sum_l R_l`, with newly recorded lots initially unfunded.

| Transition | Physical and accounting equation |
|---|---|
| Authenticated lot funding `F -> F' >= F` | Receipt `d = F'-F`; pointwise credit `delta_i = q_i(F')-q_i(F)`; `sum(delta_i) + R(F')-R(F) = d`; hence `C' = C+d = sum(L_i+delta_i) + sum(R'_l)` |
| Abstract live outflow `x` from owner `j` | Require `0 <= x <= L_j`; `C'=C-x`, `L'_j=L_j-x`; all reserves/cursors unchanged, so the state equation remains equal |
| Supplied later exact loss vector `ell_i` | Require `0 < ell=sum(ell_i) <= sum(L_i)`, `ell_i <= L_i`, and `ell_i*sum(L_i) = ell*L_i` for every owner; `C'=C-ell`, `L'_i=L_i-ell_i`; reserves and prior cursors unchanged; record a new unfunded historical lot with weights `ell_i > 0` |
| Reevaluation at the same `F` | Every `delta_i=0`, reserve change and receipt are zero, so live balances and cash remain unchanged |

For funding, each `q_i` is nondecreasing, hence credits are nonnegative.
Subtracting the two definitions of `R` proves the funding equation above.
Also `0 <= R(F) < number_of_owners`. Reserve need not be nondecreasing: with
three equal owners, `F=2 -> 3` credits `(1,1,1)`, receives one atom and releases
two reserve atoms. Requiring allocation increment to be no larger than the new
receipt would reject a valid transition.

The pure preview returns an immutable proposal containing the complete prestate.
Commit requires that exact prestate, recomputes the expected transition and checks
the entire proposal. A committed revision makes reusing even a zero-credit
proposal stale. A fresh preview at unchanged funding credits zero. Surviving live
balances never determine lifetime cursors; later spending or depletion cannot
reset them. Source-lot IDs keep reserves and funding cursors separate.
`validate_observed` compares only live balances, cash and reserves; it does not
inspect an implementation's persisted allocation cursor. Passing that helper
cannot establish cursor correctness. The full modeled proposal comparison in
`commit_funding` also checks funding totals and lifetime cursors; the added
negative control resets an otherwise correct poststate to its pre-funding lots,
which leaves cash/live/reserves valid but must fail full proposal validation.

## R45/R46 witness and negative controls

```text
                         live A / B       cash       old cursor A
old A loss100; B refill150    0 / 150       150              0
old lot receives60          60 / 150       210             60
later exact loss70          40 / 100       140             60
  new lot ownership: A20 / B50
old funding60 reevaluated   40 / 100       140             60  (credit0)
full exact depletion         0 /   0         0             60
old funding60 reevaluated    0 /   0         0             60  (credit0)
```

Crediting the first recovery entirely to current owner B would give A0/B210.
Mass still balances, but the pointwise oracle rejects it. Tests also reject a
forged same-mass proposal, stale or decreasing funding, a corrupted cursor,
nonintegral/nonproportional supplied loss vectors, spending reserve atoms and
moving reserve between source lots. The refined equal-owner witness funds eight
(live two each, reserve two), loses one per owner, funds nine (live two each,
reserve zero), spends A’s two and requires zero credit on same-funding replay.
Every supplied loss division is exact. A later recovery of the new A20/B50 lot is
separate from reevaluating the old lot.

The intended exhaustive test enumerates owner counts 1–4, positive weights 1–4,
and every `0 <= F <= F' <= 12`: `(4+16+64+256)*91 = 30,940` funding intervals.
It checks every owner increment, both reserves, the receipt equation, immutable
prestate/cursors and resulting cash/live accounting. This is a bounded reference
check, not exhaustive protocol state exploration or a Solidity mutation campaign.
The parent refined-suite rerun passed all eight methods and exactly 30,940
asserted intervals, including the cursor-reset negative control and mixed
loss/reserve-release witness inside existing methods. This is reference-model
test evidence and a source-only independent review, not physical/runtime
integration evidence.

## Assumptions and unresolved work

Owner snapshots, lot identity and cumulative receipt authentication—including any
applicable source funding ceiling—are prerequisites supplied by the surrounding
system. The oracle authenticates no signature, Merkle root, prover, source receipt
or token transfer. Its cash bucket models physical movement but proves no custody.
It deliberately chooses no root/prover scheme, owner-count cap, locks, fees,
withdrawal eligibility, timing window or minimum floor.

The funding formula is defined on nonnegative integer totals. The later-loss
helper accepts only independently supplied exactly divisible proportional vectors;
it does not compute or select general nonintegral loss rounding. That general
case is unverified. The linear owner-enumeration target calculation and validation
of all stored snapshots are intentionally unbounded in owner count; neither the
reference nor its tuple copies are a bounded on-chain data structure.

Authenticated pointwise composition with real composite claims and physical
funding remains unresolved, as does a bounded implementation. No production code
is changed here. Quint/Lean, Foundry/integration, custody/composition and any
production boundedness gates are unexecuted by this artifact.
