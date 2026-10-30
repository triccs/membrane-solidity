# Bridge composite commitments: technical prototype

Technical prototype, 2026-10-30. This is a candidate representation and review tool, with no
production adoption or owner policy decision. Module and test paths are
`scripts/experiments/carry_bridge_composite_commitments.py` and
`scripts/experiments/test_carry_bridge_composite_commitments.py`. No contracts,
tokens, floors, notice rules or canonical protocol specifications are changed.

The acceptance authority remains `docs/CS3-BRIDGE-RECOVERY-TRANSITION-REFERENCE.md`
and its independent Python oracle at source commit
`5c8ea15a486731f42a0f0e91242f45dbc67c90d8`. Oracle SHA256:
`2181f0e19e78935254b742f64ad2116f6e73f5f0dfe1d5866c3098f249621fbc`.
`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:589` requires automatic historical-owner
restoration. These files explore authenticated pointwise accounting; they do
not establish that current contracts materialize those claims.

```text
trusted stored preRoot
  + complete current positive owner map + ALL lot descriptors
  + target immutable FULL historical weights (funding only)
  + caller-authenticated operation + external expected receipt
    -> recompute preRoot -> recompute whole next state -> exact post comparison
       live claims + isolated reserves = abstract cash
```

`owner_root` commits a canonical positive owner map in a 160-bit sparse address
tree. Empty, leaf and internal node hashes use separate length-framed SHA256
domains. Root calculation enumerates the supplied map; there is no membership
proof API. `State.root` binds vault, asset, chain, schema version, state revision,
cash, live root and canonically ordered lot descriptors. Each descriptor binds
ID, immutable snapshot root, total weight S, authenticated debit ceiling D,
cumulative funding F and isolated reserve R. `verify` authenticates the complete
prestate against the independently trusted root and requires the entire proposed
poststate to equal recomputation, including domain, revision, every lot and F/R.
See `carry_bridge_composite_commitments.py::owner_root, State.root, verify`.

For funding, `q_i(F)=floor(F*s_i/S)` is the lifetime cursor implied by immutable
weights and persisted F. Current live claims are never used to infer that cursor.
The witness must hash to the target snapshot root and total S. Require
`F<=F'<=D`, external receipt `F'-F`, and credit each historical owner by
`q_i(F')-q_i(F)`. Replace reserve with `F'-sum(q_i(F'))` and increase cash by
the receipt. Reserve may shrink by more than the new receipt: three equal owners
at F=2 -> 3 receive three claims from one receipt plus two old reserve atoms.
Funding, live credits, reserve replacement and cursor advancement are one pure
modeled step (`expected_post`, Funding branch); production atomicity is unproven.

For exact loss d, reject unless every `d*L_i` is divisible by `P=sum(L_i)`.
Debit `d*L_i/P`, record a unique new lot, and reuse the complete preloss live root
as its immutable snapshot with S=P and D=d. This avoids a separate loss-weight
tree because `(d*L_i/P)/d = L_i/P`. Differential comparisons use the oracle's
actual debit weights; snapshot bytes intentionally differ. No general fractional
debit rounding policy is selected. Deposits alter only current owner/cash;
abstract spend debits only the specified live claim/cash. Old lots, reserves and
funding cursors survive either operation and complete live depletion.

The pre-run finish condition was agreement with the independent oracle on the
specified historical ownership, later exact losses, cumulative funding, reserve
release and same-F replay fixtures; agreement on 240 short seeded operation steps;
and rejection of mass-balanced wrong owner/cursor/reserve/lot proposals plus
incomplete, stale or altered witnesses. The test file pins its oracle import by
SHA256. Deterministic tests additionally construct a single-leaf sparse root
independently, exercise address extremes and reject malformed/duplicate owners.
The oracle's funding, spending and exact-loss functions supply differential
behavior; deposits use an explicit reference-state balance update because the
frozen oracle has no deposit operation. The seeded corpus has twelve seeds, at
most five live owners, three lots and twenty steps per seed. The deterministic
repeated-loss fixture reaches four lots. This coverage is deliberately small,
not exhaustive.

Run from the repository root:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 scripts/experiments/test_carry_bridge_composite_commitments.py --reference scripts/experiments/carry_bridge_recovery_transition.py -v
```

The parent executed the same test file before publication from its prepared
location, with the pinned source oracle:

```sh
/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/bin/python3.14 -E -S -B /private/tmp/cs3-composite-commitments-proposal/scripts/experiments/test_carry_bridge_composite_commitments.py --reference /Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation/scripts/experiments/carry_bridge_recovery_transition.py -v
```

Parent receipt: exit0, `Ran 10 tests in 0.453s`, `OK`, including the240 seeded
steps against the independent pinned oracle. The retained log is
`prototype/parent-tests.log` inside
`docs/experiments/carry-scheduled-work-binding-native13-20261030/evidence.tar.gz`.
A separate adversarial source review found no remaining issue within this
prototype's stated scope after the complexity wording was corrected. This is
source review and bounded Python testing, not independent protocol assurance.
No compiler, prover, native build, server or Foundry job ran for this prototype.
The terminal-dust isolation fixture supplies an authenticated historical boundary
lot with D<S; it does not claim a terminal residue arises in the exactly divisible
loss helper (for that helper, F=D restores each exact debit).

The root supplies neither lookup nor witness availability. Complete current-owner
and historical snapshot data must remain available. Verification enumerates
current owners, target snapshot owners and all lot metadata, with canonical
sorting overhead. For N covering current, target-snapshot and resulting owner
counts and M lots, the reference performs O(160N + N log N + M log M) work under
the usual constant-cost hash/integer-operation abstraction; Python integer and
identifier sizes add their own costs. No owner/lot cap is chosen.
Succinct proofs, prover, verifier gas, incremental tree updates, production storage,
receipt authentication, external custody and real composite-claim integration are
UNIMPLEMENTED. SHA256 framing is a Python technical reference, not an adopted EVM
hash scheme, cryptographic injectivity proof or an on-chain bound. Authenticated
snapshots, D and the trusted preRoot are prerequisites; the model does not prove
they were initially established correctly.

The settled fourteen-day notice plus two-day execution window remains unchanged
(owner-confirmed 2026-09-09;
`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:460-474`). This prototype
does not implement that timing, withdrawal eligibility or a floor rule. Whether
isolated residue contributes to a live-floor/notice calculation, and how multiple
claims aggregate for eligibility, remains PARKED. R45/R46 remain OPEN. Future
integration must prove historical credits become real spendable composite claims
atomically with the source-linked receipt, preserve each lot's cursors and residue
under all other flows, define availability of complete witnesses, and resolve
the parked aggregation/residue interpretation before making any related
operational promise. This publication adopts no economic candidate, changes no
canonical Ledger, and closes none of the six outstanding gas failures.
