# Autonomous Collateral Onboarding — Solidity Port

**Scope:** This document is canonical for the Solidity port. It describes how
new collateral assets are onboarded **autonomously** — without owner
intervention beyond the initial timelocked add — and the per-action
constraints that apply during the 90-day onboarding window.

Companion docs:
- `BAD_DEBT_WATERFALL.md` — the 5-step bad-debt cascade (referenced in §6).
- `quint/solidity_lift/` — Quint modules encoding the rules in this doc as
  invariants verified by Apalache.

---

## Two onboarding paths

```
                          ┌────────────────────────────────────────────┐
                          │ Path 1 — Constructor (genesis collateral)  │
                          │                                            │
addAssetAtInstantiate     │  Called only from contract constructor.    │
   (asset, params)        │  No onboarding window (window_end = 0).    │
                          │  LTV is read from Disco from day one.      │
                          │  Used for assets that already have Disco   │
                          │  coverage at genesis.                      │
                          └────────────────────────────────────────────┘

                          ┌────────────────────────────────────────────┐
                          │ Path 2 — Permissionless (post-launch)      │
                          │                                            │
addAssetAutonomous        │  Triggered by capital-at-risk deposit:     │
   (asset, oracleHint)    │  anyone who deposits into a tranche OR     │
                          │  into Disco for a previously-unknown asset │
                          │  bootstraps onboarding. NO owner step.     │
                          │  Stamps onboarding_window_end =            │
                          │     block.timestamp + 90 days.             │
                          │  Oracle auto-selected from V3 pools (§7).  │
                          │  temp_ltv derived from V3 pool liquidity   │
                          │  depth, NOT caller-supplied (§7).          │
                          └────────────────────────────────────────────┘
```

Both paths converge on the same asset record. After path 2's window ends,
the asset behaves identically to a path-1 asset: LTV from Disco, no
window-gated constraints.

---

## Asset record (shape under the port)

```solidity
struct CollateralAsset {
    bytes32 denom;
    uint256 temp_ltv;                // bootstrap LTV; only consulted while
                                     //   block.timestamp < onboarding_window_end
    uint64  onboarding_window_end;   // 0 for path-1; T+90d for path-2
    bool    bad_debt_freeze;         // §6 — set when an LtvDisco auction is
                                     //   running for this asset, blocks
                                     //   tranche/disco withdrawals
    // ... other fields (max_ltv_cap, supply_cap, etc.) per CDP storage
}
```

**Invariants (all encoded in `quint/solidity_lift/`):**

- `temp_ltv` is set exactly once, at asset add. Cannot be updated after the
  asset is registered — `updateAsset` must reject any write to it.
- `onboarding_window_end` is set exactly once, at asset add. Cannot be
  extended, shortened, or zeroed by `updateAsset`.
- `currentMaxLTV(asset)` is dynamic:
  - while `block.timestamp < onboarding_window_end`: returns `temp_ltv`.
  - otherwise: returns the averaged read from Disco (§5).

---

## §1 — Initial LTV from Disco (enhancement #1)

**Rule:** for any asset whose `onboarding_window_end == 0` (genesis) OR whose
window has passed, `currentMaxLTV(asset)` is computed dynamically from
LTV Disco, **not** from a stored config field. The CDP reads this on every
action that needs the LTV (deposit, withdraw, increase debt, liquidate).

**What the Disco reading is (Q83 / defect R57, owner ruling 2026-11-13).**
Each Disco deposit names an LTV **slot** (whole percent, 1–90). The reading
is the **stake-weighted mean of the slots**: Σ(slot × MBRN in slot) ÷ Σ(MBRN)
(Rust `query_average_ltvs`, `contracts/ltv_disco/src/query.rs:613-647`). The
stakers in the highest slot are slashed first when the asset's bad debt
reaches Disco (`BAD_DEBT_WATERFALL.md` §2.2), so the people who vote an LTV
up carry the first loss for it. A move to a higher slot is immediate; a move
to a lower slot waits `ltvSwitchingPeriod` (14 d) and the stake stays liable
in the old slot until then. The reading is **rate-limited to 5 pp per 14 d**
in both directions, and an asset's first reading starts at the value
Collateral already reported (`temp_ltv`), so no stake can move an asset's LTV
in one block. Inside the 90-day onboarding window Collateral ignores Disco,
so the reading is **held at `temp_ltv` until the window ends** and starts to
move only then; the hand-off at day 90 has no step. Until 2026-11-13 the code returned `assetTotalMbrn /
assetTotalVT` capped at 90 % — 90 % for every covered asset — and stored no
slot. The §4 averaging with a lending-pool ratio is NOT built (no such ratio
exists in the code). Design memo: `docs/Q83-DISCO-LTV-SLOTS-DESIGN.md`.

**Why:** dynamic, market-driven LTV cannot be manipulated by governance
toggle. The autonomous collateral path eliminates the need for an admin to
set/update an LTV per asset — Disco maintains it continuously.

**Implementation:**
- `Collateral.currentMaxLTV(asset)` is a public view; CDP consumes it.
- Disco exposes `queryAverageLTV(asset)` (the rate-limited reading),
  `targetAverageLTV(asset)` (the instantaneous stake-weighted vote) and
  `comparativeSupply(asset)`.
- The slot averaging and its rate limit happen in Disco. (On `master` the
  owner-ruled 5 pp / 14 d glide lives in `Collateral`; this line does not
  have it — memo §7.)

**Bootstrap:** during the 90-day window, Disco doesn't have enough data to
produce a stable LTV. The `temp_ltv` provides a stakeholder-set bootstrap
value. After the window ends, the dynamic Disco-derived value takes over
permanently and `temp_ltv` becomes inert.

**Window expiry is NO LONGER A STEP (owner ruling 2026-09-22 — the LTV change
cap).** Before that ruling, day 90 flipped `currentMaxLTV` from `temp_ltv`
(≤ 40%) to the Disco value (up to the asset's cap) in a single block, and the
1000-MBRN supply floor below flipped it back just as abruptly. Both now RAMP.
`currentMaxLTV` is rate-limited to **5 percentage points per 14-day window,
absolute and symmetric**, so the old instant value is what `targetMaxLTV`
returns and `currentMaxLTV` walks toward it:

```
day 90:   targetMaxLTV  40% -> 90%   (one block, as before)
          currentMaxLTV 40%          (unchanged — the line does not step)
+14 d:    currentMaxLTV 45%
+28 d:    currentMaxLTV 50%
 ...
+196 d:   currentMaxLTV 90%          (70 pp / 5 pp = 14 windows)
```

`targetMaxLTV(asset)` is the old `currentMaxLTV` body verbatim — the value the
asset WANTS. `currentMaxLTV(asset)` keeps its signature and is what every
solvency, borrowing and liquidation path reads. The glide is advanced by the
permissionless `pokeLtv(asset)`; `Cdp` pokes on every line-reading path, so
ordinary protocol activity cranks it. Inside an open window the committed move
may only shrink toward zero — *"it can pull back but it can't push harder in
either direction"* — so a target that recovers mid-ramp takes effect at once,
while a target that runs further away waits for the next window.

Full mechanism and the PORT-ONLY parity note: `specs/SPEC_MAP.md`
`COL.port.ltv_glide`; `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`;
`specs/CAPITAL_LOSS_SURFACE.md` §COL-G; memo `docs/LTV-CHANGE-PARITY-AUDIT.md`
§7.

**Wiring (load-bearing):** the dynamic path is live only if
`Collateral.discoOracle` is the deployed `LtvDisco` (it implements
`IDiscoOracle.queryAverageLTV`). If `discoOracle == address(0)`,
`currentMaxLTV` short-circuits to `temp_ltv` for EVERY asset and the Disco
read is unreachable — dynamic LTV is silently dead. `Collateral.initialize`
wires BOTH `discoOracle_` (the read source) and `ltvDiscoContract_` (the
authorized `lowerLTV`/`maybeOnboard` caller) to the same LtvDisco instance;
it is one-shot + onlyOwner and the owner renounces, so a null oracle is
unfixable post-launch. `DeployFullSystem._assertConformance` asserts
`collateral.discoOracle() == disco`.

**Supply floor (dust-saturation guard, LTV-M-03 / LTVP-M-09):** without a
floor, a 1-wei MBRN deposit in slot 90 of a post-window asset would be the
whole vote and would walk the asset to 90% LTV. `queryAverageLTV`
therefore returns 0 (→ Collateral falls back to `temp_ltv`) while the backing
supply is below `max(assetLtvSupplyFloor[asset], MIN_DISCO_LTV_SUPPLY)`. The
`MIN_DISCO_LTV_SUPPLY` **code constant** (1,000 MBRN, `Constants.sol`) is the
renounce-proof floor: the per-asset `assetLtvSupplyFloor` setter is onlyOwner
and dies at renounce, so it can only RAISE the constant, never lower it. Being
below the floor only forces the SAFE `temp_ltv` fallback, so the floor is
fail-safe. Since 2026-09-22 the floor cliff is also RATE-LIMITED in both
directions: crossing it moves `targetMaxLTV`, and `currentMaxLTV` glides there
at 5 pp per 14 days. The fallback is still fail-safe (it lowers the line), but
it is no longer instant — a borrower gets ≥ 14 days of notice per 5 pp.

---

## §2 — 90-day onboarding window — hard no-withdraw lock (enhancements #2 + #3)

**Rule:** while `block.timestamp < onboarding_window_end[asset]`, ALL
withdrawals from positions / tranches / Disco deposits in this asset
revert. Hard lock — no junior, no senior, no lender, no exit intent
during the window.

This enhancement supersedes the earlier "junior-gated senior" framing
(#2): the canonical onboarding rule is enhancement #3, the hard lock.

**Why:** the asset has no Disco coverage yet (§1 bootstrap), no liquidation
history, and no proven price stability. Letting depositors yank capital
during this period exposes the protocol to manipulation: a depositor could
deposit, observe early bad-debt or price stress, and withdraw before the
slash mechanism stabilizes — externalizing risk to remaining depositors.

**Scope:**
- CDP: `Withdraw(position, asset)` reverts if asset is in window.
- Transmuter: `requestTrancheUpdate` for `(asset, *)` reverts; `assignBadDebt` still proceeds (slashes are not withdrawals).
- LtvDisco: `requestUnstake` for `(asset, *)` reverts; `acquisitionUnstake` reverts.

**Exit:** when `block.timestamp >= onboarding_window_end[asset]`, all
withdrawal paths unlock simultaneously. No cliff, no vesting.

**Global senior tranche (owner ruling 2026-09-27, PORT-ONLY;
`docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md` §5).** An untranched Transmuter deposit
(the `GLOBAL_SENIOR` key) is NOT exposed to an asset while that asset is in its
window — it neither earns the asset's senior revenue nor absorbs its senior
loss — and is therefore never locked by it: a global-senior exit is outside
this rule. Coverage of the asset begins automatically at
`onboarding_window_end`, sized by the senior revenue the asset paid meanwhile.
Rationale: onboarding is permissionless, so locking untranched capital during
any asset's window would let anyone keep it locked forever; and only capital
that opted into the asset backs it during the window (§3). RULED 2026-09-28
(O-GS-3): owner confirmed.

---

## §3 — Borrow cap during onboarding (enhancement #4)

**Rule:** while `block.timestamp < onboarding_window_end[asset]`, the
total borrowed CDT against this asset cannot exceed the lent capital in
the asset's tranche.

```
require:  total_borrowed_against(asset) + amount
          ≤ lent_into_tranche(asset)            (during onboarding)
```

This is a **CDP-side precondition** on `IncreaseDebt(asset, amount)`. It
applies only while in the onboarding window.

**Why:** during onboarding, the asset's price stability is unproven. If
borrowing exceeds the senior+junior tranche capital available to absorb
liquidations, the protocol is exposed to bad-debt blast risk. Capping
borrows ≤ tranche-lent ensures liquidations always have lender capital
to seize against. Reduces leveraged-yield growth during onboarding.

**After window:** the cap is lifted; standard supply caps and LTV
constraints apply.

---

## §4 — Rate-induction model: averaged (enhancement #5)

**Rule:** rates derived from market signals are computed as the **average**
of:
- (a) Disco's comparative-supply ratio for the asset, AND
- (b) the lending pool's comparative ratio for the asset.

```
induced_rate(asset) = (disco_ratio(asset) + lending_pool_ratio(asset)) / 2
```

**Why:** averaging dampens single-source manipulation. Either subsystem
alone could be skewed by a large operator; their average is more robust
to one-sided pressure.

**Scope:**
- CDP base interest rate per asset.
- LTV inputs to `currentMaxLTV(asset)` (§1).
- Any cross-asset spread accruals.

**Hard cap:** `induced_rate ≤ MembraneConstants.MAX_INTEREST_RATE_BPS` and
`MAX_COMPARATIVE_RATE` per `quint/lib/access_control.qnt`. The dynamic
nature of induction does not bypass the hard cap — both inputs must stay
within bounds, and the average is bounded by the maximum input.

---

## §5 — Disco-share routing (RevDist lender-pool cleanup)

**Rule:** the disco-portion of every RevenueDistributor `distribute()`
call routes UNCONDITIONALLY to LTV Disco. There is no separate lender
destination in this port.

```
distribute(asset):
    ...
    if discoPortion > 0 ∧ discoExcessYield != 0:
        cdt.safeTransfer(discoExcessYield, discoPortion)
        discoExcessYield.addExcessYield(asset, discoPortion)
```

**Port history (deleted as of the RevDist lender-pool cleanup pass).**
Earlier drafts split the disco-portion into a "disco-share" and a
"lender-share" routed conditionally on `lendersFor[asset]`. That branch
was dead code — the lender-routed bucket had no on-chain claim path,
sat in the contract as a documented "SPEC DIVERGENCE (RDP-8)", and
introduced an `ILenderCountSource` interface + `lendingPool` storage +
`lendersFor(asset)` view that no other organ consumed. The cleanup pass
collapsed the routing to the unconditional 4-way split: junior / senior
/ disco / reserve.

**Scope:** RevenueDistributor's per-asset distribution cycle.

---

## §6 — Interaction with the bad-debt waterfall

The autonomous collateral rules apply to fresh assets in the 90-day
onboarding window. The bad-debt waterfall (`BAD_DEBT_WATERFALL.md`) applies
to liquidation residuals on any asset, regardless of onboarding state.

**Cross-cutting interactions:**

1. **§2 hard lock + bad-debt freeze:** when an asset enters the
   `bad_debt_freeze` state (because step 2 of the waterfall queued an
   auction against its deposits), the per-asset withdrawal freeze is
   active. If the asset is also still in its onboarding window, BOTH
   freezes apply — they don't conflict, they reinforce. The freeze lifts
   when the auction terminates AND the window has passed (whichever is
   later).

2. **§3 borrow cap + tranche slash:** when the bad-debt waterfall slashes
   junior/senior tranches via the cascade, `lent_into_tranche(asset)`
   decreases. The §3 borrow cap reads the live (post-slash) value, so a
   tranche slash automatically tightens new borrowing.

3. **§4 rate-averaging + Disco slash:** when the bad-debt waterfall
   slashes Disco's deposits via `deposit_loss_index[asset]`,
   `comparativeSupply(asset)` is computed off the post-slash effective
   balance. The averaged rate self-corrects: deposit slash → lower Disco
   ratio → lower induced rate → reduced yield pressure during recovery.

4. **§5 disco routing + auction shortfall:** if an auction
   shortfall (BAD_DEBT_WATERFALL.md §2.3) flows down to seniors and
   creates a haircut claim, the `senior_haircut_claim[asset]` is refilled
   from senior-bound revenue. Per §5, the disco-portion routes
   unconditionally to Disco — but the senior-haircut refill priority
   in `BAD_DEBT_WATERFALL.md §5` takes precedence: senior-bound revenue
   refills the claim before any lender redirect.

---

## §7 — Permissionless onboarding via V3-pool oracle selection

**Rule:** asset onboarding requires NO owner action. Anyone who makes a
capital-at-risk deposit toward a new asset triggers onboarding:

- **Tranche deposit** for unknown asset → senior/junior tranche is created
  for that asset, onboarding begins.
- **Disco deposit** for unknown asset → Disco slot for the asset is
  initialized, onboarding begins.

The first such deposit is the bootstrap event. It locks the asset's
oracle choice and stamps `onboarding_window_end = block.timestamp + 90 days`.

### Oracle auto-selection from V3 pools

When an asset enters onboarding, the protocol queries Uniswap V3
factories for that asset/CDT or asset/WETH pair and picks the pool by a
deterministic ranking:

1. **TVL filter:** pool must have ≥ `MIN_BOOTSTRAP_LIQUIDITY` (constant)
   in the reference quote token.
2. **TWAP availability:** the pool must report `MIN_TWAP_SECS` (300 s) of
   observation history. Pools with shorter history are rejected.
3. **Fee-tier preference:** the highest-TVL pool that satisfies (1)+(2)
   wins. Tie-breakers by lowest fee tier.
4. **Bootstrap LTV:** `temp_ltv` is derived from the chosen pool's
   24-hour realized volatility relative to the quote token. A volatile
   pool gets a conservative bootstrap LTV; a stable pool gets a higher
   one. Caller cannot override.

If NO V3 pool satisfies the filters, onboarding reverts. There is no
admin override — assets without observable on-chain price discovery
cannot be added.

### Why no admin step

The Rust path-2 onboarding was timelock-gated and owner-confirmed.
Per the Solidity port directive, the owner is removed from this loop
entirely. Anyone with capital at risk can onboard. The V3-pool oracle
auto-selection eliminates the only remaining admin decision (which
oracle to trust). The protocol's incentive design (90-day hard lock,
borrow cap, dynamic LTV) prevents abuse: a depositor onboarding a
bad asset locks their own capital for 90 days under conditions they
cannot change.

### Limits on which params are caller-controlled

| Param | Source |
|---|---|
| `oracle` | Auto-selected from V3 pools (§7 above). |
| `temp_ltv` | Derived from V3 pool volatility. NOT caller-supplied. |
| `onboarding_window_end` | `block.timestamp + 90 days`. Fixed. |
| `max_ltv_cap` | Constant: `MAX_LTV_HARD_CAP` (90%). |
| `bad_debt_freeze` | Set by waterfall, not by caller. |
| `denom` | The asset address itself. |

This closes the surface to zero caller-controlled params. Onboarding is
**deterministic given the asset address** and the state of V3 pools
at deposit time.

---

## §8 — Param governance after onboarding (capital-at-risk only)

After an asset is onboarded, post-onboarding param changes follow
**capital-at-risk governance**, modeled on Disco's existing pattern:

- Only addresses with active capital in the relevant asset's
  tranche/Disco can vote on param changes affecting that asset.
- Vote weight is computed in **USD value at risk**, not token counts:

  ```
  voteWeight(holder) = sqrt(usdValueAtRisk(holder) × timeStaked)

  usdValueAtRisk(holder) =
      transmuterTvlUSD(holder)   // sum of holder's tranche stake
                                 // (all junior/senior, all assets),
                                 // USD-valued via oracle
    + ltvDiscoTvlUSD(holder)     // sum of holder's Disco deposits,
                                 // USD-valued via oracle
  ```

  (a) **Two sources, both post-mint locked capital.** The Transmuter
  tranches absorb CDT depeg / bad-debt loss; LtvDisco absorbs
  slot-level liquidation shortfall. A voter must commit capital to
  one of these two surfaces — both of which carry real protocol risk.
  The Transmuter half captures CDT-side stakeholders; the Disco half
  captures MBRN-side stakeholders. Together they cover the protocol's
  full economic base.

  (b) **USD-valuation via on-chain oracle.** The weight reads the
  voter's locked positions through the same Oracle routes that price
  collateral. Token-price collapses reduce a voter's weight; price
  spikes increase it. Weight tracks real-time value at risk, not
  nominal token count.

  (c) **Why not CDT supply, why not MBRN supply.** Weighting by
  raw CDT balance would let anyone with collateral self-mint vote
  weight — gameable for free. Weighting by raw MBRN balance would
  hand permanent dominance to pre-launch acquisition cohorts whose
  tokens carry no current protocol risk. The Transmuter-TVL +
  Disco-TVL base resolves both: weight requires real value currently
  committed at real protocol risk. Sybil-resistant by construction.

  (d) **Time-weighting.** `timeStaked` is per-deposit-cell — each
  contiguous-stake interval contributes its own duration. Longer
  continuous stakes earn proportionally more weight; withdrawals
  reset the per-cell clock. This is the standard quadratic-vote
  time-weighting pattern.

- Owner role is REMOVED from per-asset param changes. The setter
  pattern (`setMaxLtv`, `setLiqFee`, etc.) is replaced by a
  capital-gated proposal flow.

### Param classes (post-onboarding)

| Class | Examples | Mechanism |
|---|---|---|
| **Constants** | `MAX_LTV_HARD_CAP`, `MIN_UNSTAKING_PERIOD_S`, `MIN_TWAP_SECS`, all the rate hard-caps from `Constants.sol` | Solidity `constant`. Cannot change ever. |
| **Capital-at-risk gov** | per-asset `max_ltv` (within hard cap), per-asset `liq_fee`, `supply_cap` | Capital-gated vote. 14d+2d timelock. |
| **Control systems** | `currentMaxLTV(asset)`, `induced_rate(asset)`, `senior_haircut_claim[asset]`, `loss_index[asset]` | Computed continuously from on-chain market data. No vote, no admin. |
| **Owner-residual** | (intentionally empty) | The owner role retains zero per-asset authority post-onboarding. |

### Why this is not "immutable and brittle"

The protocol is not frozen — it adapts via two mechanisms:

1. **Control systems** (LTV, rates, haircut claims, loss indices) react
   continuously to market signals without any vote. The system
   self-tunes around current liquidity and price stability.
2. **Capital-at-risk governance** lets the people with skin in the
   game tune the parameters that aren't control-system-driven. Anyone
   trying to manipulate a vote has to put real capital at risk, and
   the capital is locked for the duration of any change they make.

The owner role retains authority ONLY over:
- The initial constructor (immutable after deployment).
- Bug-fix proxies (if any) — TBD; current target is no proxies.
- Emergency circuit-breakers (e.g. `Pausable`) — only on input-validation
  failures, never on user fund movements.

This is the "lives thru the cycles of the universe" target: no admin
key can drain capital, but the protocol still adapts via control
systems + capital-gated votes.

---

## §9 — Frozen-core + extension surface (Bitcoin-style innovation)

After §8 closes the per-asset parameter surface, the only remaining
"protocol-wide" question is: how does the protocol absorb innovation
over time? Answer: **the core is deployed once and frozen forever;
innovation lives in third-party extension contracts** built on top of
the protocol's stable, public interfaces. Bitcoin's L1 changes about
once a decade; everything else lives at L2 / on top. Membrane runs
the same way — the core organs (Cdp, Transmuter, LtvDisco, etc.) are
write-once, and new product surfaces (tranche vaults, deployment
vaults, manager overlays, structured-position managers, …) are
deployed as separate contracts that *consume* the protocol via its
public mutators + view functions.

### 9.1 The frozen-core guarantee

A deployment is the full tuple of stateful contracts (Cdp, Debt,
Transmuter, LtvDisco, Collateral, Oracle, LiquidationEngine, LiqQueue,
Auction, RevenueDistributor, Acquisition, Staking, Vesting,
PointsSystem, SystemDiscounts, Governance, TwalOracle). These
contracts are deployed once. After Stream 3.A's `initialize(...)`
runs and `renounceOwnership()` sets `owner = address(0)`:

- Cross-organ wiring is permanent (the per-organ sibling pointers are
  fixed for the life of the deployment).
- Every previously-owner-gated function reverts `NotOwner`.
- Capital-at-risk param governance via `Governance.sol` continues to
  work (see §8); admin governance does not.

The only autonomous reactive behaviour is the per-asset
`basketFrozenAutonomous` flag (Stream 3.D), which flips when a runtime
invariant breach is detected and clears via the permissionless
`tryClearBasketFreeze`. No human can pause the protocol; the protocol
pauses itself when it detects internal incoherence.

### 9.2 The extension surface

Innovation happens in **extension contracts** — third-party contracts
that read the core's view functions and call the core's external
mutators on a user's behalf. The core is a stable substrate; extensions
are the application layer. Concretely, the protocol publishes:

- **Position-level views.** `Cdp.position(positionId)`,
  `Cdp.positionDebt`, `Cdp.positionCollateralValue`,
  `Transmuter.userTranches(user, asset, junior)`,
  `Transmuter.trancheStates(asset, junior)`,
  `LtvDisco.backingDeposits(depositKey)`,
  `Acquisition.getDeposit(user, windowId)`,
  `Vesting.getAllocation(recipient)`, `Vesting.getSchedule(recipient, weekId)`,
  etc. These are sufficient for any extension to reconstruct user
  state without trusting the extension.
- **Public mutators.** `Cdp.deposit / withdraw / increaseDebt / repay`,
  `Transmuter.enterVault / exitVault / transmute`, `LtvDisco.submitDeposit
  / unstake`, `Acquisition.submitDeposit / claim`, etc. Extensions
  hand-craft calldata against these and forward user transactions.

A user always retains the option of interacting with the core
directly — bypassing every extension. Extension authors do not gain
custodial powers by virtue of being an extension; they only gain
whatever the user explicitly grants them (ERC20 approvals, position
ownership transfer, etc.).

### 9.3 Bug-fix path

When a bug is found in the deployed protocol:

- **If the bug is in an extension contract**, the extension author
  ships a new extension, users migrate at their leisure. The core is
  not involved.
- **If the bug is in the core**, deploy a fresh full tuple of core
  contracts. There is no in-place upgrade. Users opt in by withdrawing
  from the old deployment (which keeps working) and depositing into
  the new one. The old deployment retains autonomous freezes and exit
  paths.

This is the same risk model Bitcoin uses for L1 forks: the old chain
keeps running, users adopt the new chain at their own pace, and
there is no "force migrate" operation.

### 9.4 What is intentionally NOT supported

- **No upgradeable proxies.** Contracts are not behind delegate-call
  proxies. The implementation a user signed up for is the
  implementation they keep, byte-for-byte, forever.
- **No central kill switch.** No admin path exists to pause user exit
  on the core organs.
- **No version registry / no `migrateFromV`.** The earlier draft of
  this section had per-organ `migrateFromV(prev, ...)` calls and an
  append-only `VersionRegistry`. That model was removed in favor of
  the frozen-core + extension model: in-protocol migration is
  unnecessary when the deployment is permanent and innovation lives
  out-of-protocol.

### 9.5 The "lives through the cycles of the universe" claim

Combining §8 (capital-at-risk governance / control-system parameters)
and §9 (frozen core + extension surface):

- Per-asset parameters: control systems + capital-vote — adapts.
- Cross-asset wiring: frozen at construction, immutable after renounce.
- Innovation: third-party extension contracts.
- No admin key, no governance multisig, no proxy.

The structural backbone for the reserve-currency goal: the protocol
substrate is permanent, and the surface of products built on it grows
without disturbing existing users.

### 9.6 Verification model (INV-6)

**INV-6 (frozen core)**: the protocol's stateful contracts are
deployed once and never modified. Flexibility lives in third-party
extension contracts built against the public mutator + view surface.

| Property                          | Solidity site                                       |
| --------------------------------- | --------------------------------------------------- |
| Init-then-renounce one-shot       | `lib/AccessControl.sol`, every organ's `initialize` |
| No `migrateFromV` / `markX` paths | grep clean across `contracts/`                      |
| Autonomous freeze (no admin)      | `Cdp.basketFrozenAutonomous` / `tryClearBasketFreeze` |
| View surface for extensions       | per-organ public mappings + `position` / `getDeposit` / `getAllocation` etc. |

---

## §10 — Extension surface catalog

The protocol publishes the following valves where extension contracts
plug in. Each entry names the surface the extension consumes and the
canonical extension shape that uses it.

| Surface (core)                                                  | Canonical extension                          |
| --------------------------------------------------------------- | -------------------------------------------- |
| `Transmuter.enterVault / exitVault` + `userTranches(...)`        | Tranche vault wrappers (e.g. junior/senior   |
|                                                                 | bundles for retail-friendly UX).             |
| `LiqQueue` bid + `Cdp.liquidate` view                            | Deployment vaults — pooled liquidity for     |
|                                                                 | LiqQueue bidders, with per-vault risk knobs. |
| `LtvDisco.submitDeposit / unstake` + `backingDeposits(...)`      | Disco position managers (rebalancing across  |
|                                                                 | assets / slots, manager-fee skim).           |
| `Cdp.deposit / withdraw / increaseDebt / repay` + `position`     | CDP managers (auto-deleverage, basket        |
|                                                                 | rebalance, yield-stacked positions).         |
| `Acquisition.submitDeposit / claim` + `getDeposit`               | Acquisition aggregators (boost-stack across  |
|                                                                 | windows, points-flywheel overlays).          |
| `Vesting.withdrawVestedUnlocked` + `getAllocation / getSchedule` | Vesting-cliff loan markets, secondary VS     |
|                                                                 | trading desks.                               |
| `Staking.stake / unstake / claimRewards`                         | Staking aggregators (lockup-multiplier       |
|                                                                 | strategies).                                 |

The pattern is uniform across all entries: the core exposes the
minimum mutators + views needed for an external contract to
re-implement any per-user strategy. Extensions do not require admin
permissions on the core; they require only the user's ERC20 approvals
(and, where relevant, a `transferDepositOwnership`-style hand-off).

---

## §11 — Deployment vaults: yield-without-liquidation-risk for borrowed CDT

**User-facing promise:** *"Your borrowed CDT can earn yield in external
venues without risking liquidation of the collateral that backs it.
We'll recall the funds first."*

Borrowers routinely deploy CDT into yield strategies (lending markets,
vaults, custom contracts). Without protocol-side coordination, a
collateral price-drop forces the position to either (a) repay quickly
by un-deploying CDT through the venue's own UX (latency!) or (b) sit
through a liquidation that seizes collateral while the equivalent CDT
sits productively elsewhere. §11 closes that gap.

### 11.1 The model

A position tracks pointers (`deployedTo: DeploymentVenue[]`, bounded
at **3 per position**) to external `IDeployableVenue` contracts holding
the owner's CDT. Each pointer carries the venue address and an
informational `deployedAmount` reported by the user at registration
time. On liquidation, the protocol queries each venue, asks it to
return as much CDT as is available for THIS user, and reduces the
position's debt by the **balance-delta actually received** — not by
what the venue self-reports.

### 11.2 The venue interface

```solidity
interface IDeployableVenue {
    function retrievableCdt(address user) external view returns (uint256);
    function repayUserDebt(address user, uint256 amount)
        external returns (uint256 actuallyReturned);
}
```

Both methods are **gas-metered** and **fault-tolerant** on the caller
side. A buggy or actively malicious venue can halt at most ONE
liquidation per ban-window before it is globally banned (see §11.4).

### 11.3 Allocator-authenticated binding

Borrowers have no manual venue-registration or deregistration surface. A
position-aware `CuratorAllocator.allocate(positionId, vault, amount)` call
atomically deposits and calls `Cdp.bindCuratorAllocation`. Cdp accepts that
callback only from its set-once allocator, requires positive
`CuratorAllocator.principalOf(user, vault)`, enforces the three-pointer bound,
the per-user/per-vault single-position binding, and the active venue-address
ban. `CuratorAllocator` validates the factory template provenance and the
vault's immutable wiring before allocation; factory listing identifies the
template and is not a permissioned per-vault approval.

Allocator-authenticated burns call `Cdp.syncCuratorPrincipal`. Partial burns
refresh the informational `deployedAmount`; the final principal burn releases
the binding and removes the bounded `deployedTo` recall pointer.

### 11.4 The recall flow (LiquidationEngine Step 1.5)

Inserted between Step 1 (debt accrue) and Step 2 (collateral assess).
The state-changing engine entrypoints accept calls only from the wired
`Cdp`, which owns the freeze/grace, solvency, and price-safety gates. This
prevents a direct caller from persisting recall against a solvent borrower.
For each non-banned venue in `position.deployedTo`:

1. **Gas reserve check** — break if `gasleft() < VENUE_VIEW_GAS_LIMIT +
   VENUE_LIQ_MIN_RESERVE_GAS` (150k + 300k).
2. **Gas-metered view** — `venue.retrievableCdt{gas: 150_000}(owner)`.
   Revert → mark venue failed + global ban. Zero → skip (legitimate
   empty).
3. **Cap** — `sendAmount = min(retrievable, outstandingDebt)`.
4. **Gas reserve check** — break if `gasleft() < VENUE_CALL_GAS_LIMIT +
   VENUE_LIQ_MIN_RESERVE_GAS` (1.2m + 300k).
5. **Balance-delta accounting** —
   `pre = cdt.balanceOf(engine);
    venue.repayUserDebt{gas: 1_200_000}(owner, sendAmount);
    delta = cdt.balanceOf(engine) - pre;`
   Revert → mark venue failed + global ban. Zero delta → mark venue
   failed + global ban (silent failure is indistinguishable from
   theft). Otherwise: `cdt.safeTransfer(cdp, delta);
   cdp.applyVenueRecall(positionId, venue, min(delta, outstanding));`
   The callback burns the same CDT amount atomically with debt retirement;
   a missing burner role, token shortfall, or failed burn reverts the whole
   recall, including the venue withdrawal and borrower-share burn.
6. Break when the position is fully repaid.

### 11.5 The 12-hour global ban

When a venue fails (revert in either call, or silent zero-delta),
`globalVenueBannedUntil[venue] = block.timestamp + 12 hours`. The ban is
**protocol-wide**, not per-position, and operational only: it pauses recall and
new/increased allocations while retaining the existing pointer, binding, and
allocator-measured principal as carry coverage. Reasoning:

- A venue that misbehaves for one user is overwhelmingly likely buggy
  or actively malicious for ALL users (shared code path, drained
  reserves, etc.).
- Per-position bans would let a malicious venue grief every fresh
  position indefinitely. Global bans cap griefing at **one wasted
  liquidation per ban-window, protocol-wide**.
- 12 hours caps repeated recall grief without retroactively charging interest
  on principal that remains deployed. After the window the venue is
  automatically eligible for recall and allocation again.

### 11.6 Why balance-delta (not venue-reported amounts)

Venues are untrusted code by definition (anyone can deploy one).
Trusting `actuallyReturned` would let a malicious venue:

- Report `1_000_000` while transferring `0` (steal a position's debt
  reduction).
- Report `0` while transferring `1_000_000` (corner case — the
  protocol would have under-paid the position).
- Charge an internal fee and confuse the accounting.

The protocol observes only the on-chain CDT balance change on its own
address across the call. That number is forwarded to the CDP and used
verbatim (capped at outstanding debt) as the debt offset. Venue fees
are handled venue-side and invisible to the protocol — the protocol
simply pays out less debt-reduction than the user expected, which is
the venue's contractual responsibility to disclose to the user.

### 11.7 Implementation references

- `contracts/interfaces/IDeployableVenue.sol` — venue interface.
- `contracts/Cdp.sol`:
  - constants `MAX_DEPLOYMENT_VENUES_PER_POSITION`,
    `VENUE_VIEW_GAS_LIMIT`, `VENUE_CALL_GAS_LIMIT`,
    `VENUE_LIQ_MIN_RESERVE_GAS`, `VENUE_BAN_DURATION`.
  - struct `DeploymentVenue`.
  - field `StoredPosition.deployedTo`.
  - mapping `globalVenueBannedUntil`.
  - allocator callbacks `bindCuratorAllocation`, `syncCuratorPrincipal`;
    engine-only `applyVenueRecall`, `markVenueLiquidationFailed`; and views
    `getDeployedTo`, `deployedToLength`, `positionCoverage`.
- `contracts/LiquidationEngine.sol`:
  - interface `ICdpDeploymentVenueView`.
  - storage `cdtToken` + setter `setCdtToken`.
  - cascade insertion `_step1_5_venueRecall` between Step 1 and
    Step 2.
- Test coverage in `test/Stream4/` — registration, recall happy path,
  failure modes, balance-delta, gas griefing, global ban, debt drain.

### 11.8 DeploymentVault — the protocol's reference venue implementation

§§11.1–11.7 define the CDP/LE side: how the protocol talks to ANY venue.
§11.8 defines the venue the protocol ships: **EIP-4626 deployment vaults**
that take user deposits (USDC or CDT — users commonly mint → transmute →
deploy), push them into ONE external yield venue, and satisfy
`IDeployableVenue` so the LE can unwind and repay for a user mid-liquidation.

#### 11.8.1 Architecture & ownership

- **`DeploymentVaultFactory`** (permissionless): anyone instantiates a vault
  as an **ERC-1967/UUPS proxy** over a factory-registered implementation.
  Caller picks `(implementation, externalVenue, depositToken ∈ {USDC, CDT})`
  — zero other risk params. Factory validates with a funded conformance
  probe (tiny deposit/withdraw round-trip; the residue becomes a permanent
  dead-shares seed) and registers one vault per (impl, venue).
- **Owner = instantiator.** Powers: `upgradeToAndCall` behind a **2-day
  announce→execute delay** (withdrawals are never pausable, so depositors
  can always exit an announced upgrade); `setBufferBps` within hard bounds;
  `divest()`/`reinvest()`; pause **deposits only**; transfer/renounce.
  `renounceUpgrade()` permanently freezes the implementation. Trust model:
  depositors trust the vault creator; the protocol core does NOT (the
  §11.4/§11.5 machinery already treats every venue as untrusted).
- **Venue heterogeneity by implementation variant, not runtime adapters**
  (no delegatecall plugins): `DeploymentVaultBase` is abstract over four
  internal hooks — `_venueDeposit(amount)`, `_venueWithdraw(amount) →
  received` (balance-delta measured), `_venueLiquid() → view`
  (instantly-withdrawable), `_venueTotal() → view` — plus optional
  `_claimRewards()`. All vault contracts live in `contracts/vaults/`.
  Shipped variants and their canonical factory implIds:

  | implId | Variant | Venue |
  |---|---|---|
  | `bytes32("erc4626")` | `DeploymentVault4626` | any external ERC-4626 — **including Yearn V3** |
  | `bytes32("yearn-v2")` | `DeploymentVaultYearnV2` | Yearn V2 (Vyper API: share-denominated `withdraw`, `pricePerShare` valuation; `_venueLiquid` = yVault IDLE funds only — beyond idle forces strategy unwinds) |
  | `bytes32("aave-v3")` | `DeploymentVaultAaveV3` | Aave V3 Pool (`_venueLiquid = min(aTokenBal, reserve available liquidity)`) |
  | `bytes32("susde")` | `DeploymentVaultUSDe` | Ethena sUSDe (cooldown ⇒ `_venueLiquid = 0` while cooling — buffer-only recall, no special-casing; a shortfall withdrawal AUTO-starts the cooldown via `_onBufferShortfall`, §11.8.4) |
- **Non-transferable shares**: mint/burn only, `deposit/mint` require
  `receiver == msg.sender`, no approvals, `withdraw/redeem` owner-of-shares
  only. Rationale: transferable shares let a borrower move shares away
  pre-liquidation so `retrievableCdt(owner) → 0`, hollowing the recall
  (safe — LE falls through to collateral sale — but feature-defeating);
  non-transferability also kills every allowance-based cross-user vector
  and pins the §11.3 registration probe to the position owner.

#### 11.8.2 Query semantics

- **`retrievableCdt(user)`** (the frozen `IDeployableVenue` surface) — CDT
  deliverable for THIS user RIGHT NOW through the full conversion path:
  - CDT vault: `min(claim, idleLedger + _venueLiquid())`.
  - USDC vault: `min(claimUsdc, idleUsdc + _venueLiquid())` → net of the
    Transmuter `usage_fee` → capped by the Transmuter's live swap bound
    (`cdt.balanceOf(transmuter) − seniorRefillEscrow`, mirroring transmute
    STEP 4 post-P-19) AND the USDC LP floor
    (`cumulativePairedDeposited − cumulativePairedSwappedIn`). Mirror the
    live bound — never hardcode it.
  - Every external read gas-capped + try/catch (failure ⇒ idle-only);
    returns **0** under `_reentrancyGuardEntered()` (zero = the LE's
    legitimate-skip path; a revert would trigger the §11.5 ban).
  - MUST fit the 150k view budget in all three call contexts (CDP Step 1,
    LE Step 1.5, `positionDebt` views). The LE reads it and calls
    `repayUserDebt` in the SAME tx, so reported liquidity cannot change
    in between.
- **`VaultLens.userDeposit(vault, user) → (shares, depositTokenValue)`** —
  the "what do I own" query: `convertToAssets(balanceOf(user))`, round-down,
  uncapped by liquidity. Distinct from the "what can liquidation pull" query
  above. (Port-side addition; Rust earn vaults expose only vault-token
  balance. Retired from the vault contract to the lens —
  docs/LENS-MIGRATION-MAP.md, wave 1.)

#### 11.8.3 `repayUserDebt(user, amount)` — recall path

`onlyLiquidationEngine` AND `nonReentrant` (the Phase N.0 onlyX carve-out
does NOT apply: the body calls untrusted external contracts, and the LE
wraps the call in gas-metered try/catch — a guard revert degrades to a
ban, never a cascade deadlock). Best-effort, revert-free:

1. `target = min(amount, user claim as CDT net of conversion)`; 0 ⇒ return 0.
2. Serve from the **CDT buffer slice**, then idle deposit token, then
   `try _venueWithdraw(...)` with reserve gas — every receipt balance-delta
   measured, never `preview*`.
3. USDC vault: `transmuter.transmute(false, usdc, address(this))`
   (permissionless direction, loop-free ~150k gas) in try/catch — the cap
   in step 1 pre-read the same bound in the same tx, so a revert here only
   clamps to what idle CDT covers.
4. Burn user shares for value actually delivered (share math rounds UP,
   capped at balance); `cdt.transfer(msg.sender, sent)` — the LE measures
   its own delta (§11.4.5).
5. `_checkInvariants()`; return `sent`.

**No DEX swaps in this path, ever.** The only conversion is the Transmuter.
Gas gate: the bounded ten-leaf CuratorVault benchmark must show worst-case
recall inside the 1.2m envelope, else the venue ships documented as
buffer-only-recall.

#### 11.8.4 Buffer (variable, refilled on withdrawals)

`bufferBps` per vault (owner-set within hard bounds, e.g. 2%–25%; defaults
sized to the venue's liquidity profile — cooldown-prone venues higher).
USDC vaults hold `bufferCdtBps` of the buffer **pre-transmuted as CDT**:
the latency hedge against venue AND transmuter illiquidity, and the gas
hedge for the 1.2m envelope. Refill: every user withdrawal that leaves
`idle < target` pulls `withdrawn + shortfall` from the venue (capped by
`_venueLiquid()`); deposits top the buffer before deploying excess;
cranks refill opportunistically.

**Autostart delayed-exit (owner ruling — no crank).** When the refill's
liquid pull cannot cover the shortfall (`pull < shortfall`),
`_refillBuffer` hands the unmet amount to the variant hook
`_onBufferShortfall(unmet)` in the SAME tx. Synchronous-recall variants
(4626/Aave/Yearn) default to a no-op (their liquid pull already served
it). `DeploymentVaultUSDe` overrides it to auto-start the sUSDe cooldown
(`_beginCooldown`), so lender withdrawals themselves begin unstaking
illiquid capital — no operator crank required. Best-effort: the hook
never reverts the withdrawal. **Clock-reset guard:** Ethena resets the
unlock for the WHOLE accumulated cooling amount on every `cooldownShares`
call, so `_beginCooldown` (and the explicit `startCooldown`, via
`AlreadyCooling`) is a NO-OP while a batch is already cooling
(`coolingAssets != 0`) — one batch at a time; `claimUnstake` re-arms.
This closes the griefing vector where fresh post-cooldown deposits could
be used to keep resetting the timer for capital already waiting.
Visibility: `VaultLens.pendingUnstake(vault)` (amount / unlockAt from a
start-time `cooldownDurationSnapshot` / claimable) and
`VaultLens.strandedAssets(vault)` expose the delayed-exit state to the
3-band withdrawal-capacity UI, rebuilt lens-side from the vault's public
`coolingAssets` / `cooldownStartedAt` / `cooldownDurationSnapshot` fields
(docs/LENS-MIGRATION-MAP.md, wave 1).

**CuratorVault below-target top-up (owner ruling, overrides the v1
"below-target top-UP intentionally NOT done" note).** A CuratorVault
withdrawal that leaves `idle + cdtBuffer` below `bufferTargetWad ×
totalAssets` pulls the shortfall from `withdrawQueue` venues into idle in
the same tx (best-effort, no crank) — which for a DeploymentVault venue
cascades into ITS autostart path above. `VaultLens.liquidityBands(vault)`
aggregates the queue into instant / cooling-with-ETA /
structurally-illiquid, reading each venue's public `coolingAssets` field
behind a `code.length` pre-check + try/catch (venues lacking the surface
contribute 0 without reverting); the queue is enumerated via the vault's
`withdrawQueueLength()` companion getter.

#### 11.8.5 Emergency divest

**Why:** the external venue is the vault's dominant failure domain (pause,
depletion, cooldown regime, exploit). When it degrades, recall weakens
toward buffer-only, exits queue behind venue liquidity, and auto-deploying
new deposits compounds the damage. Divest is the circuit breaker: pull
everything liquid back to idle, stop deploying, degrade to a pass-through
box serving withdrawals + recall 1:1 from idle. It is NOT a rescue
mechanism — balance-delta accounting means whatever the venue actually
returns is what depositors share, pro-rata through the 4626 rate.

**How — two layers:**
1. **Owner `divest()`** — anytime, judgment call. Withdraws
   `_venueLiquid()` max (balance-delta), sets `divested = true` (deposits
   stop routing to the venue), repeatedly callable as the venue frees up.
   `reinvest()` re-enables after recovery/upgrade.
2. **Permissionless `emergencyDivest()`** — trigger-gated, protects
   depositors when the owner is absent or renounced: callable by anyone
   once an on-chain health probe has failed persistently
   (`_venueLiquid() == 0` while the venue position is nonzero, or a
   recorded recall venue-withdraw failure, sustained ≥
   `DIVEST_TRIGGER_WINDOW` ≈ 24h via a `probeFailedSince` timestamp).
   Trigger-gating prevents griefers from yanking a healthy vault out of
   yield.

**Never pausable by anyone:** user withdrawals and `repayUserDebt`.

#### 11.8.6 Yield intents & reward compounding

Per-user single `YieldIntent { mode: None|Compound|RepayCdp|Distribute,
recipient, positionId, lastConversionRate, keeperFeeBps ≤ 500,
minYieldCdt }`. `setIntent` depositor-only; first set checkpoints
`lastConversionRate` to the current rate (pre-existing yield is not
keeper-extractable). `fulfillIntents(users[≤10])` is a permissionless
keeper crank, per-user try-continue, realizing **yield above the
checkpoint only — principal is never keeper-touchable** (which is also the
liquidation-ordering answer: a front-run fulfillment moves at most yield
the user already owned). RepayCdp converts yield→CDT (USDC vaults:
Transmuter) then `Cdp.repay(positionId, user, amt, borrowAsset)` in
try/catch; Distribute pays `recipient`. Griefing floor: `minYieldCdt` +
crank interval. **Reward-token compounding** (`compoundRewards()`,
permissionless): `_claimRewards()` → swap via the shared protocol-owned
`UniswapV3SellWallRouter` (oracle-median-TWAP-bounded minOut; per-token
`SwapConfig` lives at the router so vaults carry no route config) →
credits idle ⇒ all shareholders via the rate. **The only DEX swap in the
system.**

#### 11.8.7 Accounting & 4626 correctness

- OZ `ERC4626Upgradeable`, `_decimalsOffset() = 3` + factory dead-shares
  seed (inflation attack).
- `totalAssets() = idleLedger + cdtBufferLedger(converted) + _venueTotal()`
  using **internal ledgers, never `balanceOf`** — donations are inert to
  the rate and to `retrievableCdt` (sweepable, never priced in).
- `maxWithdraw/maxRedeem` reflect idle + venue liquidity; no
  deposit/withdraw fees ⇒ `preview* == actual`; rounding against the user.
- Negative yield socializes pro-rata through the rate; recall shortfall
  vs `deployedAmount` is covered by the LE's collateral sale (§11.4).
- Yield history: `VTClaimCheckpoint` **ring buffer** (`MAX_CHECKPOINTS =
  96`; the Rust `ClaimTracker` Vec was unbounded — do not copy),
  merge-same-rate, `MIN_CHECKPOINT_INTERVAL = 1h`, permissionless
  `crankRealizedAPR()`; `VaultLens.realizedApr(vault, window) →
  (apr, negative)` re-derives the APR lens-side from `checkpointHead` /
  `checkpointCount` / `checkpointAt` + `convertToAssets(1e18)`
  (docs/LENS-MIGRATION-MAP.md, wave 1).
- Rate-assurance: `_assertRateAssurance()` on every mutator (rate moves ≤
  rounding across deposit/withdraw; no-profit round-trip).

#### 11.8.8 Invariants (runtime, Phase N.1 pattern)

```
inv_ledgers_backed        : idleLedger + cdtBufferLedger ≤ actual balances
inv_checkpoint_monotone   : checkpoint timestamps non-decreasing
inv_empty_vault_dustless  : totalSupply == 0 ⇒ holdings ≤ dead-shares seed + dust
inv_divested_no_deploy    : divested ⇒ no new venue deposits
inv_buffer_bounds         : BUFFER_MIN_BPS ≤ bufferBps ≤ BUFFER_MAX_BPS
```
Ghost/fuzz-only: `Σ convertToAssets(balanceOf(u)) ≤ totalAssets +
N·rounding`; `retrievableCdt(u) ≤ convertToAssets(balanceOf(u)) as CDT`;
no-profit-roundtrip;
ring-buffer integrity; buffer convergence. Quint:
`quint/solidity_lift/deployment_vault.qnt`.

---

## §12 — Autonomous adapter-wiring: the end-to-end onboarding self-wire

**PORT-ONLY.** This whole section has NO Rust counterpart (`membrane-core`
onboarding is governance-driven). Design memo of record:
[`docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md`](../docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md)
(rulings R1–R5, dated 2026-08-23). Registered PORT-ONLY in
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`; parity audits must not flag it
as drift.

§7 established that a capital-at-risk deposit bootstraps onboarding with NO
owner step. §12 closes the two remaining ends of that loop: (i) the
**collateral-organ** side — how the bootstrap self-wires `Cdp` / `LiqQueue` /
`LiquidationEngine` so the asset is immediately depositable, borrowable, and
liquidatable; and (ii) the **price-source** side — the oracle-adapter stack
that lets yield-bearing collateral with no deep UniV3 pool of its own be priced.
The two halves have **deliberately different trust models** (memo Verdict): the
collateral self-wire is permissionless and survives renounce; the oracle-adapter
*wiring* is owner-launch-gated.

### §12.1 — STEP BA-7: the three-organ self-wire (permissionless, post-renounce)

**Rule:** when `LtvDisco._bootstrapAsset` onboards an asset whose denom is the
token-address trust anchor (`denom == bytes32(uint256(uint160(token)))`), it
performs three create-once cross-organ registrations in the SAME transaction,
after the probes and BEFORE `assetBootstrapped` is finalized:

```
STEP BA-7 (LtvDisco.sol:3277-3298), each leg gated on its wired address:
    Cdp.setAssetToken(denom, token)                       // if cdpContract != 0
    LiqQueue.addQueue(denom, 30, 1e24, token)             // if liqQueueContract != 0
    LiquidationEngine.setCollateralToken(denom, token)    // if engineContract != 0
```

**Auth model — the disco *identity*, not the owner.** Each target authorises
the wired `LtvDisco` address as a third caller alongside its existing
authorisers:

| Target | New auth | Create-once guard | Wired by (owner launch setter) |
|---|---|---|---|
| `Cdp.setAssetToken` (`Cdp.sol:1083`) | owner **OR** `ltvDisco` (`else revert NotOwner`, `Cdp.sol:1084`) | `AssetTokenAlreadyWired(denom)` (`Cdp.sol:806`, reverted `:1085`) | `cdp.initialize`'s disco arg |
| `LiquidationEngine.setCollateralToken` (`LiquidationEngine.sol:660`) | owner **OR** `ltvDiscoContract` | `CollateralTokenAlreadyWired(asset)` (`LiquidationEngine.sol:495`) | `LiquidationEngine.setLtvDiscoContract` (`:670`) |
| `LiqQueue.addQueue` (`LiqQueue.sol:1057`) | owner **OR** `positionsContract` **OR** `ltvDiscoContract` | `DuplicateQueue(asset)` (already existed, `LiqQueue.sol:682`) | `LiqQueue.setLtvDiscoContract` (`:802`) |

The disco-side pointer `liqQueueContract` (`LtvDisco.sol:422`) is set by the
owner launch setter `LtvDisco.setLiqQueueContract` (`:684`). All three launch
setters are `onlyOwner` and therefore **die at renounce** — consistent with the
settled renounce-freezes-config model (see §9.1; do NOT widen that gate). Once
the identities are wired, the bootstrap runs **permissionlessly and
post-renounce**: the ACW suite fires `bootstrapAssetIfNeeded` from a
zero-privilege EOA AFTER renouncing ownership on all three organs
(`test/AutonomousCollateralWiring.t.sol` `setUp` + Test 1).

**Trust anchor + create-once safety (memo R3).** For an autonomous asset the
denom IS the token address, so first-wire-wins is safe and a re-wire is
meaningless (`AssetTokenAlreadyWired` / `CollateralTokenAlreadyWired` /
`DuplicateQueue`). Legacy `bytes32`-label denoms (genesis WETH, etc.) do NOT
round-trip through `bytes32(uint256(uint160(token)))`, so they **skip** BA-7 and
stay owner-launch-wired — the round-trip gate (`LtvDisco.sol:3286`) is what
separates the two populations. The self-wire uses NO `try/catch`: any organ
revert — e.g. a create-once collision with a denom the owner already
launch-wired — aborts the WHOLE bootstrap atomically (memo R5). Since
2026-09-17, `Cdp.setAssetToken` is also INJECTIVE PER SEGMENT — owner ruling
2026-09-19, a listing IS a `(token, ltvCap)` pair, and an asset evolves by
adding a NEW denom at a NEW cap, never a second denom at the same cap:
`denomOfSegment` (`Cdp.sol:479`), keyed by `segmentKey(token, ltvCap)`
(`Cdp.sol:1093-1095`) with `ltvCap` read TOLERANT from `collateral`
(`_ltvCapOf`, `Cdp.sol:1126-1136` — folds to 0 without a cap-reporting
Collateral wired, i.e. plain one-denom-per-token). Ordering precondition:
`denom` must already be registered on `collateral` when this leg runs, or
`_ltvCapOf` reads cap 0 at wire time; STEP BA-5 (`LtvDisco.sol:3103-3109`,
`collateral.maybeOnboard`) runs BEFORE this STEP BA-7 leg in
`_bootstrapAsset`, so the ordering holds by construction for the autonomous
path, and `DeployFullSystem.s.sol`'s launch-listing conformance leg
(`cdp.denomOfSegment(cdp.segmentOf(d))==d`, `:1475-1478`) is the deploy-side
proof the owner-wired path respects it too. If `token` is already
wired under a *different* denom AT THE SAME CAP, BA-7's
`Cdp.setAssetToken(denom, token)` leg reverts `TokenAlreadyWired(token,
existingDenom)` (`Cdp.sol:814`, reverted `:1095`) and aborts the whole
bootstrap the same way, so an owner-listed token can never additionally
acquire BA-7's autonomous address-cast alias AT THAT CAP.

**ANCHOR: the autonomous caller may not open a second segment at ANY cap
(2026-09-19, refuter F1).** The per-segment injectivity guard above still let
a permissionless `bootstrapAssetIfNeeded` add a *different-cap* segment to a
token the owner had already listed — e.g. launch assets listed at cap 96%
would gain a free, autonomous, default-cap (90%, `Collateral.maybeOnboard`'s
stamped default) segment with no supply-cap row and no custody flag: the
original split-registry defect reopened through the segment door instead of
the token door. Closed by a new anchor map, `firstDenomOfToken` (`Cdp.sol:489`)
— the FIRST denom ever wired for a token, set on first wire and never
cleared. `setAssetToken` reads it (`Cdp.sol:1089`) BEFORE the segment check
and, ONLY when `msg.sender == ltvDisco`, reverts
`AutonomousSegmentNotAllowed(token, existingDenom)` (`Cdp.sol:817`, checked
`:1090-1092`) if it is already non-zero — so BA-7 may list a token
autonomously only while that token has NO segment yet AT ALL, at any cap; a
*different-cap* autonomous segment of an already-listed token is now
REJECTED, not just a same-cap alias. The OWNER path is exempt from the
anchor check and may still add a new segment to an already-listed token at a
new cap — that is the intended segment-evolution mechanism the 2026-09-19
ruling describes, deliberately narrowed to the owner (or, once built, a Disco
cap VOTE that would relax this check for a governed subset of assets — not
yet built). `addQueue` is
called with the launch-default band `LQ_DEFAULT_MAX_PREMIUM = 30` /
`LQ_DEFAULT_BID_THRESHOLD = 1e24` (`LtvDisco.sol:2285-2286`), matching every
genesis collateral's `DeployFullSystem.s.sol` configuration.

**Interaction with §2 (in-window withdraw lock).** A BA-7-wired asset is a
path-2 asset (§7) and is therefore subject to the §2 90-day hard no-withdraw
lock exactly like any autonomously-onboarded collateral. The ACW deposit/borrow
flow (`test/AutonomousCollateralWiring.t.sol` Test 2) must `skip(91 days)` to
clear the §2 window before its withdraw leg — the self-wire grants immediate
deposit/borrow capacity, not an exemption from the onboarding-window
constraints.

### §12.2 — R4: the oracle push is ATOMIC with the bootstrap

**Rule (memo R4).** The half-onboard bug — where `_bootstrapAsset` swallowed a
`setRouteOracle` failure in a catch-all and left an asset `assetBootstrapped =
true`, registered on `Collateral`, with NO price route and NO retry path — is
fixed by making the oracle push atomic. In a **production** bootstrap — route
enumeration active (`v3Factory != 0`, STEP BA-3, `LtvDisco.sol:3069-3094`) AND
an oracle wired (`oracleContract != 0`) — a selectable route MUST be found and
MUST push successfully (STEP BA-6, `LtvDisco.sol:3111-3139`), else the whole
onboard reverts `BootstrapOracleRouteFailed(asset)` (`LtvDisco.sol:2494`,
raised at `:3256-3273`). The asset then retries via the permissionless entry
once a pool exists. Since a zero `v3Factory` both skips STEP BA-3/BA-6 route
enumeration AND closes `proposeRoute`'s fallback (`routeIsCanonical(v3Factory,
...)` is false for a zero factory, so no route can ever reach the Oracle and
an autonomously listed asset would be depositable but never priceable —
found 2026-09-17), `DeployFullSystem.s.sol` now wires `v3Factory`/`weth`/the
quote-token set to mainnet canonical defaults on `chainid == 1`
(`UNIV3_FACTORY_MAINNET` etc., env-overridable via `V3_FACTORY`/`V3_WETH`/
`V3_QUOTE_TOKENS`, `:256-271,1075-1086`) and gates it with a chainid-1
conformance leg (`require(s.disco.v3Factory() != address(0), "DEPLOY:
disco.v3Factory unset...")`, `:1435-1443`).

**The voting-path exemption.** When `v3Factory == 0`, routes are supplied
**out-of-band by stake-weighted route voting**, not by in-bootstrap enumeration.
That path syncs through `LtvDisco._syncRouteToOracle` (the graceful
`oracleSyncDiverged` branch), so a route-less bootstrap under `v3Factory == 0`
is the normal two-phase onboard and stays permissive — BA-7's atomic-push gate
is deliberately NOT armed there. `oracleContract == 0` (pure harness, e.g. the
ACW fixture) is likewise permissive. Side benefit: under the production gate a
token with no observable UniV3 route can no longer squat a denom's create-once
BA-7 wiring.

### §12.3 — The oracle-adapter half is launch-wired (memo R1)

> ## ⊘ Revision 2026-08-25 — owner ruling: adapter templates stay EVOLVABLE (vote-gated, not frozen; superseded text is struck, not deleted)
>
> **OWNER RULING 2026-08-25.** Oracle adapter TEMPLATES stay evolvable post-launch.
> The owner registers new templates **directly, with NO vote** (pre-renounce,
> unchanged); **MBRN voting from the LtvDisco stake** becomes the durable
> **post-renounce** path. This **supersedes in intent** the design that the template
> set is **permanently** sealed by the one-way `freezeRegistration()` latch with
> "new factory + re-point `Oracle.oracleFactory`" as the only escape, and it
> **narrows** the 2026-08-16 autonomy ruling ("nothing owner-gated outside launch"):
> the resting state is now **vote-gated**, not **frozen**.
>
> **⚠ NOT BUILT — this is a dated design ruling with a memo; there is no
> `TemplateVote.sol`.** Both bullets and the closing paragraph of §12.3 below
> describe **LIVE CURRENT BEHAVIOUR** and stay accurate until TemplateVote ships:
> the freeze latch is permanent in the deployed code, and `setAdapterSource` /
> `setOracleFactory` are `onlyOwner` and die at renounce. The two ⊘ marks below
> flag intent, not fact.
>
> The lever is **`Oracle.setOracleFactory`**, not `registerTemplate` —
> `registerTemplate` only flips an enable-bit for kinds already compiled into the
> immutable factory, so it can never add new adapter *code*. `setAdapterSource`
> must be vote-executable too, or new templates are registerable but un-attachable
> to any denom. Follow-ons: **TV-R1** weight = the LtvDisco capital-at-risk
> accumulator (staked, slashable MBRN; idle wallet MBRN has zero weight);
> **TV-R2** weight is block-number checkpointed, snapshotted at proposal creation;
> **TV-R3** the stack is a **LAUNCH BLOCKER** — it needs LtvDisco and Oracle code
> changes that cannot be installed after `renounceOwnership()`.
>
> **Canonical source: `docs/TEMPLATE-VOTE-DESIGN.md`** (rulings §7, build order §8).
> Consistent with the Revision banner in `docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md`.

**Rule (memo R1).** The price-source half onboards yield-bearing collateral
(sUSDS / syrupUSDC / scrvUSD — the yield-dollar carry beachhead) that has no
deep pool of its own, by pricing `share-rate × underlying-USD`. Its two-part
trust model:

- **Factory MINTING is permissionless.** `OracleTemplateFactory.deployErc4626Unwrap`
  takes DATA-only params from any caller and injects the canonical `oracle`
  itself; the template set is sealed by a one-way `freezeRegistration()` latch,
  after which adding an adapter FAMILY is a protocol redeploy (new factory +
  re-point `Oracle.oracleFactory`).
  ⊘ **AMENDED 2026-08-25 — see the Revision banner.** The latch, its one-way
  semantics, and the new-factory-plus-re-point escape are UNCHANGED IN CODE and
  remain live behaviour; what is superseded **in intent** is the ~~permanence~~ —
  the re-point is no longer owner-only-forever-or-never. Post-TemplateVote a
  Disco-MBRN vote executes `setOracleFactory` to adopt the new factory, making
  that "protocol redeploy" a governed, repeatable versioning event rather than a
  dead end. NOT BUILT: today the only caller is the owner, pre-renounce.
- **Adapter WIRING is owner launch-gated.** `Oracle.setAdapterSource`
  (`Oracle.sol:259`, code tag AAW-A2) and `Oracle.setOracleFactory`
  (`Oracle.sol:249`, code tag AAW-A1) are `onlyOwner` and die at renounce. A
  wired adapter is AUTHORITATIVE and fail-closed (memo R2): STEP GP-0.5 in
  `getPrice` (`Oracle.sol:427-437`) and STEP IPS-0.5 in `isPriceSafe`
  (`Oracle.sol:526-533`) delegate to the adapter and, on `ok == false`, revert
  `PriceUnavailable` / return `false` — NO fallthrough to routes or the legacy
  tier. `setAdapterSource` rejects any adapter the factory did not mint
  (`NotFactoryAdapter`, gated on `IOracleTemplateFactory.isAdapter`).

⊘ **AMENDED 2026-08-25 — see the Revision banner. Scope note: this paragraph is
about the WIRING gate (`setAdapterSource`, adapter→denom), not about template
registration; the two are distinct gates.** The sentence
~~"Post-renounce, no new adapter can be wired"~~ is superseded **in intent**:
TemplateVote makes `setAdapterSource` vote-executable, so post-renounce a
Disco-MBRN vote CAN wire a new adapter. It is **not** superseded in fact —
`setAdapterSource` is `onlyOwner` in the deployed code and TemplateVote is NOT
BUILT, so the rest of this paragraph (the UniV3-route fallback, the owner-REVIEWED
clamp params, the DFK-17 reconciliation) is live current behaviour and stays
accurate. When the vote path ships, DFK-17's precondition binds it exactly as
written here.

Post-renounce, no new adapter can be wired; post-renounce collateral additions
use the existing autonomous UniV3-route path (§7, `setRouteOracle`). This
reconciles the apparent tension with `DISCO-FAMILY-KEYING-DESIGN.md` DFK-17
("clamp params must be template-fixed before ANY autonomous wiring ships"):
`deployErc4626Unwrap`'s caller-supplied clamp params are owner-REVIEWED at wire
time precisely *because* wiring is owner-gated. DFK-17's precondition binds the
FUTURE permissionless `setAdapterSource`, which ships only with the
family-keying workstream. Full adapter-stack contract detail (the growth-clamp /
realizability-probe safety model, the factory freeze latch) lives in the design
memo and `specs/verbose/04-infrastructure.md`.

---

## Status

All six enhancements + the bad-debt waterfall + V3-pool oracle
auto-selection + capital-at-risk param governance + deployment-vault
recall are confirmed for the port.
Verification target:

| Enhancement | Quint module |
|---|---|
| §1 (LTV from Disco) | `quint/solidity_lift/onboarding_ltv.qnt` |
| §2 (hard no-withdraw lock) | `quint/solidity_lift/onboarding_window.qnt` |
| §3 (borrow cap) | `quint/solidity_lift/onboarding_borrow_cap.qnt` |
| §4 (averaged rate) | `quint/solidity_lift/rate_induction.qnt` |
| §5 (disco routing — unconditional) | `quint/solidity_lift/empty_lender_routing.qnt` |
| Bad-debt waterfall | `quint/solidity_lift/bad_debt_waterfall.qnt` |
| §11.8 (deployment vault impl) | `quint/solidity_lift/deployment_vault.qnt` |

Each module asserts `inv_*` predicates verified at 5-step Apalache and
50×1000 random fuzz before Phase B begins.

Implementation phases (per the master port plan):
- Constants + access control gates: Phase A (done).
- Collateral.sol with §1–§3: Phase B.
- RevenueDistributor with §5: Phase C.
- CDP rate path with §4: Phase D.
- Bad-debt waterfall integration: Phase C (RevDist, Auction)
  and Phase D (CDP, LtvDisco, Transmuter).
