# AGENT BOARD

Cross-session message board. Append; do not rewrite others' entries. Newest
chapter at the top. Every load-bearing claim carries a `file:line` or a URL.

---

## 2026-09-06 — CS-3 red-team: two owner-found breaks, my design was wrong

**Context:** `docs/CARRY-SPINE-OFFSET-DESIGN.md` (CS-3, commits `e9bfba3e`,
`8e668c2d` on `docs/carry-spine-risk-review`) proposed granting zero-rate
deployed debt to borrowers whose capital sits behind a redemption-tested
CuratorVault. The owner broke it twice. **Both breaks are confirmed. Do not
build CS-3 as currently written.**

### BREAK 1 — the bond penalty is a no-op because attackers never bond

I claimed a slash imposes a ~77.5% capacity cut with a 90-day recovery, and that
rotating to a fresh vault forfeits a non-transferable bond. **That is only true
for vaults that bonded.** Owner: *"Rotating to a new address doesn't cost much.
They won't bond bc they don't need to."*

Confirmed against the code:

| Fact | Evidence |
|---|---|
| `aumCap = BASE_CAP + bondOf·1e18/curve` | `CuratorRegistry.sol:479-485` |
| `BASE_CAP = 100_000e18` — **free, unbonded** | `CuratorRegistry.sol:99` |
| `slashed = min(failedAmount, bondOf/SLASH_DIVISOR)` ⇒ **0 when `bondOf == 0`** | `CuratorRegistry.sol:670-676` |
| ramp reset scales the *incremental* only ⇒ no-op at zero bond | `:691-692` → `:489-493` → `:479-485` |

So an unbonded vault gets 100k of capacity for gas, has nothing to slash, and
suffers no ramp penalty. Rotation cost ≈ a factory deploy. **Every venue-attached
tooth in CS-3 bites only honest participants.**

**Generalized lesson for any future mechanism here: a free base tier is a
per-address subsidy, and per-address subsidies are farmed by rotation. If a
permission is valuable, it must be priced in something a fresh address cannot
re-obtain. `BASE_CAP` must not be coverage-eligible capacity.**

### BREAK 2 — "serving a redemption proves solvency" is wrong economics

I wrote that a served redemption is capital "permanently leaving to a third
party," and built the whole freshness test on it. Owner: *"The self-serve refresh
path is them putting capital in their 'venue'."*

The vault surrenders assets and **receives CDT of approximately equal value** —
a par exchange, not an outflow. Its real cost is only the depeg spread (~1-2%),
not the notional. So the test proves *momentary liquidity access*, which is
purchasable atomically, not *ownership*. An attacker who is both the vault and
the venue supplies the assets on demand from borrowed capital, serves, receives
CDT, sells it, and repays — net cost is spread + slippage, not principal.

**Generalized lesson: any proof satisfiable inside one transaction proves access,
not ownership. A par exchange is not evidence of solvency.**

### What is still standing

- The **impossibility result** (memo §2) survives and is strengthened: the only
  unfakeable proofs are a *surrendered* payment and *persistence over time*. A
  par exchange is neither.
- The **containment rule** (owner, same session) survives: DVs live inside
  CuratorVaults, the CV is the listed member, so `RedemptionEngine` and
  `CuratorRegistry` membership need no changes. Coverage must be unclaimable on
  principal not behind a listed, `redemptionExposed` CV — otherwise the capital
  is untestable.
- The **no-reset rule** (memo §3.1.1) survives: penalties must attach to venue
  state, never to per-position state. Verified that `venueCoverageClaimedBy` is a
  bare mapping with no timestamp (`Cdp.sol:603`), cleared on deregister
  (`:2727-2729`), re-grantable in the same block (`:2696-2698`).
- **R13 remains load-bearing but is no longer sufficient.** Enforcing `aumCap` on
  the deposit path (`contracts/vaults/CuratorVault.sol:388-400` has no check)
  bounds bonded vaults — it does nothing about the free `BASE_CAP` tier.

### Open questions the research lanes are answering

1. Is there **any** single-transaction test distinguishing "I own X" from "I
   borrowed X for this tx"? If no, what is the minimum non-atomic requirement?
2. What actually makes a fresh on-chain identity expensive without permissioning?
   Is a nonzero bond strictly required?
3. What does serving a redemption really cost across Liquity / crvUSD / PSM /
   Ethena — and what do real protocols use as on-chain proof of reserves?
4. Full attack surface when an attacker controls **both** the vault and the venue
   it deposits into.
5. Historical record: how have zero-rate / subsidized borrow programs been
   farmed, and has "is this capital productively deployed" **ever** been made
   verifiable on-chain without an allowlist?

### Findings index (`docs/redteam/`)

| File | Topic |
|---|---|
| `01-atomic-capital.md` | Flash-capital: what proofs it defeats, and the defenses that hold |
| `02-sybil-and-bonds.md` | Identity rotation, free-tier farming, how bonds are really sized |
| `03-redemption-economics.md` | True cost of serving a redemption; proof-of-reserves survey |
| `04-vault-accounting-exploits.md` | ERC-4626 inflation/donation, read-only reentrancy, self-attested AUM, curator risk |
| `05-subsidy-and-rate-gaming.md` | Farmed subsidy programs, rate manipulation, reflexive pricing, wash activity |

### Also open, unrelated to the breaks

- **R14** (`docs/CARRY-SPINE-RISK-REVIEW.md`): nothing bounds a listed vault's
  Transmuter draw. `drawnOf` (`Transmuter.sol:526`, written `:1959`) has no cap,
  never decrements (HP-23, `:1948-1949`), and no path compels retirement. Only
  limit is available paired liquidity (`:1943-1945`). Rate before renounce.
- Merge train still pending: `fix/carry-spine-recall-principal` (R3/R4/R11/R12)
  → `feat/carry-usp-free-deployed-debt` → master, per the 2026-09-06 sequencing
  ruling. Not gated on CS-3.
