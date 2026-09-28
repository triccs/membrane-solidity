# Paired-asset decimals — design memo

**Date:** 2026-09-07
**Superseded (2026-09-28):** option O4 was taken. See `docs/PEG-DECIMALS-O4-AND-ROTATION-DESIGN.md`. The line numbers in this memo are stale.
**Branch:** `feat/coverage-containment-curatorvault`
**Author:** investigation pass (no code written)
**Owner ruling this responds to:** *"Whatever the pair asset is chosen as, the Transmuter needs to be able to handle it correctly."*

> ## ⚠️ NOT RATIFIED — MEMO ONLY
> No contract, script, or test was modified in producing this document. Every
> option below is **uncosted by the compiler** (`forge` was not run; another
> agent owns the build). Nothing here is a decision. The owner picks the option;
> the tripwire in §6 is the only thing recommended for immediate action.

---

## 0. Verdict

**The finding is REAL, and it is broader than the review stated.**

The review claimed a 1:1 mismatch at `Transmuter._transmuteCore` and a peg-book
assumption in `CuratorVault.totalAssets()`. Both confirmed. But the assumption is
not local to those two sites — it is an **unwritten, unenforced protocol-wide
invariant** that `decimals(pairedAsset) == decimals(CDT) == 18`, relied on by the
Transmuter's swap math, its LP composition ledgers, its cap gate, its exit payout,
both vault families' NAV, the RedemptionEngine's pro-rata walk, and the
CuratorRegistry's entire ranking function.

The mismatch is not a rounding concern. It is a **factor of 1e12** on every
CDT↔paired crossing when the paired asset is real 6-decimal USDC — which is
exactly what `script/DeployFullSystem.s.sol:280` instructs the operator to wire.

**Severity: CRITICAL.** Three independent classes materialize simultaneously
(§3): permissionless total loss of user funds on the public swap, a fee-exempt
drain seam on the paired reserve, and silent NAV/ranking corruption across the
whole carry spine. There is **no test in the repo that can catch it** and **no
deploy-time check anywhere in `contracts/` or `script/` that validates any
token's decimals** (§2.4).

**The design intent is genuinely ambiguous, and that is the root cause.** The
Transmuter's own comments describe `stake` as a *"denomination-blind value claim"*
(`contracts/Transmuter.sol:1638-1639`) and the vaults call the CDT buffer a
*"peg-book"* valued *"1:1"* (`contracts/vaults/CuratorVault.sol:643`,
`contracts/vaults/DeploymentVaultBase.sol:358-359`). That design is **internally
coherent if and only if both tokens are 18-decimal.** The deploy script then
tells the operator to violate the invariant the design depends on. This is a
missing-guard defect, not a mistaken formula.

---

## 1. Ground truth — every CDT ↔ paired crossing

Legend for the **Verdict** column:

| Tag | Meaning |
|---|---|
| **OK** | Single denomination throughout, or scaling already present. Not a defect. Listed so this memo does not overstate. |
| **EQ-DEC** | Assumes equal decimals. Wrong with a 6-decimal paired asset. |
| **EQ-DEC↑** | Inherits EQ-DEC from an upstream site; its own arithmetic is clean. |

### 1.1 Transmuter (`contracts/Transmuter.sol`)

There is **no `decimals()` call, no `IERC20Metadata` import, and no per-token
scaling factor anywhere in the 3,572-line file.** Verified by grep. The only
`10 **`-shaped literals are `DECIMAL_FRACTIONAL` (a WAD percentage constant) and
a `1e12` in an off-chain analytics rate.

| Site | file:line | Verdict | Direction of error |
|---|---|---|---|
| **`_transmuteCore` STEP 4 — the core swap** | `Transmuter.sol:1818-1819` `// [STEP 4: 1:1 swap math…]` / `received = effectiveOffered;` | **EQ-DEC** | The root cause. Raw-unit identity across denominations. `cdtIn=true` overpays paired by 1e12×; `cdtIn=false` underpays CDT by 1e12×. |
| `_transmuteCore` STEP 1 gate | `Transmuter.sol:1759-1763` | **OK** | Auth only. Gates `cdtIn` to self/CDP — but see `drawForVault`, which bypasses it. |
| `_transmuteCore` STEP 2 fee | `Transmuter.sol:1786-1787` `fee = (amount * uf) / DECIMAL_FRACTIONAL` | **OK** | bps of the offered amount, stays inside one denomination. |
| **STEP 2b LP floor** | `Transmuter.sol:1799-1807` | **OK** | `cumulativePairedSwappedIn + effectiveOffered > cumulativePairedDeposited` — all three terms paired-denominated. Correct as written. **But it only guards `!cdtIn`**, so it provides zero protection on the drain leg. |
| `cumulativePairedDeposited` | `Transmuter.sol:1403` `+= fundsPaired` | **OK** | Paired-only accumulator. Never receives CDT. |
| `cumulativePairedSwappedIn` | `Transmuter.sol:1911` `+= effectiveOffered` (guarded `!cdtIn`) | **OK** | Paired-only accumulator. |
| `_currentUtilizationFeeWad` | `Transmuter.sol:2005-2016` | **OK** | Ratio of the two paired-only accumulators. |
| **`enterVault` funds sum** | `Transmuter.sol:1235` `uint256 funds = fundsCdt + fundsPaired;` | **EQ-DEC** | Adds 18-dec to 6-dec. Drives `totalTrancheStaked`, `userPrincipalBase`, and share issuance. A paired-funded LP is credited ~1e12× less stake than an equal-dollar CDT-funded LP. |
| **`enterVault` composition ledger** | `Transmuter.sol:1401-1402` `cdtSideTotal += fundsCdt; pairedSideTotal += funds - fundsCdt;` | **EQ-DEC** | Two incomparable ledgers presented as a ratio. |
| **CDT deposit cap gate** | `Transmuter.sol:1319-1323` `cdtAfter * 1e18 > cap * pairedAfter` | **EQ-DEC** | Fails *closed*. Paired side's raw magnitude is 1e12× smaller, so the cap becomes ~1e12× more restrictive. DoS on CDT deposits, not an overrun. |
| **`exitVault` payout** | `Transmuter.sol:1621` `uint256 available = cdtFree + pairedBal;` and `:1630-1671` (all three `WithdrawAs` arms pay the same numeric `stake` as either CDT or paired) | **EQ-DEC** | **By explicit design intent** — the comment at `:1638-1639` calls `stake` a *"denomination-blind value claim"*. Paying a CDT-scaled `stake` out of the paired leg overpays 1e12×; the reverse underpays 1e12×. |
| **`drawForVault`** | `Transmuter.sol:1950-1961`; `(usdcOut,) = _transmuteCore(true, cdtIn, msg.sender, false, true, false);` `drawnOf[msg.sender] += usdcOut; // 1:1, fee-exempt` | **EQ-DEC↑** | The most exposed instance of `:1819`. `gated=false`, `feeExempt=true`, `publicPath=false` ⇒ no STEP-1 gate, no fee friction, **no STEP-2b floor**. Bounded only by `pairedBal >= received` (`:1833-1834`). |
| `retireForVault` | `Transmuter.sol:1975-1983` | **EQ-DEC↑** | Same `:1819`. The vault hands in 6-dec USDC and receives 1e12× too little CDT; `retiredOf/drawnOf` budget math is paired-only and therefore **OK** on its own terms. |
| **`drawForLiquidation`** | `Transmuter.sol:2161-2258` | **OK** | CDT-only. `Tokenfactory.send(cdt, …)` at `:2254`; `staked`/`total_staked`/`vtBurn` are CDT/share accounting. No paired amount is read or moved. *Its inputs are contaminated by `enterVault`, but this function's own arithmetic is clean.* |
| **`seniorRefillEscrow`** | `Transmuter.sol:385, 1005, 1069, 1166, 1610-1611, 1861-1862, 2209-2210, 2536, 3065` | **OK** | CDT-only ledger end to end. Every increment/decrement is a `cdt` transfer against a CDT claim. No paired value ever enters. |
| `_distributeFeeFromSwap` | `Transmuter.sol:3464-3494`; `IERC20 tok = cdtIn ? cdt : pairedAsset;` at `:3472` | **OK** | Fee is paid in the denomination it was charged in; `undistributedFees` (CDT) and `pendingPairedRevenue` (paired) are tracked separately. |
| `_effectiveCdtTargetRatio` / `_ensureDepositAlignment` | `Transmuter.sol:3165-3178`, `:3188-3218` | **EQ-DEC** | Both build `preCdt + prePaired` from raw `balanceOf` of two differently-scaled tokens. |
| `addToRateHistory` | `Transmuter.sol:3061-3077` `num = cdtBal + pairedBal` | **EQ-DEC** | Self-declared *"off-chain analytics only"* (`:3054`). Cosmetic severity. |
| `_applyVolumeUpdate` | `Transmuter.sol:3535-3548` | **EQ-DEC** | Stats tape only; no consequential downstream gate found. Cosmetic severity. |
| **Paired-asset wiring** | set once at `Transmuter.sol:785` (`pairedAsset = paired_;`), constructor `:773-785`. No setter. | **NO VALIDATION** | `_validateConfig` (`:3148-3156`) checks fee/percentage bounds only. `address(0)` is a supported "swap disabled" config; any nonzero address of any decimals is accepted unchecked. |

### 1.2 CuratorVault (`contracts/vaults/CuratorVault.sol`)

| Site | file:line | Verdict | Notes |
|---|---|---|---|
| **`totalAssets()`** | `:650-652` `return idleLedger + cdtBufferLedger + _venueTotal();` (header comment `:643` *"idle + CDT buffer (1:1) + Σ venue positions"*) | **EQ-DEC** | Review's claim **confirmed verbatim**. `idleLedger`/`_venueTotal()` are `asset()`-denominated; `cdtBufferLedger` is CDT-denominated. |
| `cdtBufferLedger` | decl `:316` (*"CDT units. Valued 1:1 in totalAssets"*); written at `:1060`, `:1133`, `:1150`, `:1586` | **OK in isolation** | The variable's own bookkeeping is consistent CDT. The defect is every place it is *summed with* an `asset()`-denominated number. |
| **`serveRedemption` CDT clamp** | `:1057` `uint256 cdtKeep = usdcServed < cdtIn ? usdcServed : cdtIn;` | **EQ-DEC** | `usdcServed` is `servedAsset()`-denominated (`:1043`), `cdtIn` is CDT. With 6-dec USDC the `min` almost always picks the tiny raw `usdcServed`, so the vault pulls back ~1e-12 of the CDT it owes. **Vault under-collects; the redemption caller gets a near-free swap.** |
| `serveRedemption` gain/loss book | `:1068-1073` | **EQ-DEC↑** | Same two variables, same mismatch. |
| **`repayUserDebt` clamp** | `:1529-1530` `uint256 claim = convertToAssets(balanceOf(user)); uint256 target = amount < claim ? amount : claim;` | **EQ-DEC** | `claim` is `asset()`-denominated; `amount` arrives from `LiquidationEngine.sol:1204` as a CDT debt figure. Direct cross-denomination `min`. |
| `_liquidCdtBounded` | `:1477-1509` | **Mostly OK, EQ-DEC at the tail** | The Transmuter-bound mirror (`lpFloorRoom`, `netCdt`, escrow) is internally paired-consistent and **correct as written**. The final `return cdtBufferLedger + netCdt;` (`:1508`) adds CDT to a paired-derived figure — EQ-DEC. |
| `settleProtocolPayment` | `:925-941` | **EQ-DEC↑, correct at the call site** | It does **not** assume equality — it calls `ITransmuteSwap.transmute(false, actual, address(this))` and uses the returned `cdtReceived`. Correct pattern. It is wrong only because `:1819` returns a wrong number. **Do not "fix" this call site.** |
| `rebalanceBuffer` | `:1128-1160`; `try drawTracker.drawForVault(excess)` at `:1144` | **EQ-DEC↑** | `excess` is CDT; `usdcOut` is paired; `:1153-1157` books the delta into `lastSettledAssets` as if the two were commensurable. |
| `deposit`/`mint`/`withdraw`/`redeem`, `_decimalsOffset()` | `:619-621`, `:671-713` | **OK** | Single (`asset()`) denomination. `_decimalsOffset()` returns a constant `6` — this is the **OZ virtual-shares inflation defense**, not decimal normalization. Do not confuse the two. |
| `_reportAum` → `registry.setAum(totalAssets())` | `:1706-1730` (doc line `:1706` labels the value *"CDT-value WAD"*) | **EQ-DEC↑** | Ships the mixed number out of the vault. The doc label is already wrong today. |

### 1.3 DeploymentVaultBase (`contracts/vaults/DeploymentVaultBase.sol`)

Structurally identical; CuratorVault documents itself as a port of this file.

| Site | file:line | Verdict |
|---|---|---|
| `totalAssets()` | `:360-362`, comment `:358-359` *"CDT buffer valued 1:1 (peg-book, same convention as the Transmuter)"* | **EQ-DEC** |
| `repayUserDebt` | `:552-553`, same `amount`(CDT) vs `claim`(asset) `min` | **EQ-DEC** |
| `_liquidCdt` | `:514-537`, CDT buffer folded into a paired-derived total at `:517`/`:536` | **EQ-DEC** at the tail |
| **`depositPrincipal`, `coverageOf`** | `:152`, `:382`, `:400`, `:506-511` | **OK** | Both `claim` (`convertToAssets`) and `principal` are consistently `asset()`-denominated. **The CS-1/CS-2 coverage primitive itself is denominationally clean.** |

> **Caveat, flagged not asserted:** the *consumer* of `coverageOf` in
> `Cdp.sol:4207-4214` compares an `asset()`-denominated coverage against a
> CDT-denominated `principalDebt`. That is a crossing outside the four files I
> was asked to trace and I did not read it closely enough to classify. It needs
> its own pass before any option is costed.

### 1.4 RedemptionEngine (`contracts/RedemptionEngine.sol`)

| Site | file:line | Verdict |
|---|---|---|
| `redeem` / `fulfillClaim` / `cancelClaim` | claim ledger throughout | **OK** — CDT-only. |
| `_assertSolvent` | `:294-299` | **OK** — CDT-only. |
| **`_walk` pro-rata** | `:263` `uint256 share = (bucketNeed * aums[i]) / totalAum;` | **EQ-DEC** — `bucketNeed` is CDT; `aums[i]`/`totalAum` are each vault's raw `totalAssets()` **in that vault's own decimals**. Mixing a 6-dec vault and an 18-dec vault in one bucket makes the split meaningless. |
| **`_walk` service call** | `:273` `ICuratorVault(vault).serveRedemption(take, take, lender)` | **EQ-DEC** — passes one CDT-scaled number as **both** `usdcRequested` and `cdtIn`. This is the call that lands directly on the `:1057` mismatch. |
| Shortfall slash | `:280-281` | **EQ-DEC↑** — a 6-dec vault is starved of its true pro-rata share and then **slashed for a shortfall it never owed**. |

### 1.5 CuratorRegistry (`contracts/CuratorRegistry.sol` — *not* under `contracts/vaults/`)

No `decimals()`, `10 **`, `1e12`, or `DecimalNormalizer` reference anywhere in the file.

| Site | file:line | Verdict |
|---|---|---|
| `setAum` / `_totalExposedAum` | `:533-543` | **EQ-DEC** — stores each vault's raw `totalAssets()` verbatim and maintains a running **sum across vaults of different decimals**. |
| **`realizedRate`** | `:562-571`; `denom = reportedAum[vault]` (asset-dec) vs `trailing` from `recordPayment` (CDT 18-dec) | **EQ-DEC** — cross-denomination division feeding the rate. |
| `bucketOf` | `:577-579` | **EQ-DEC↑** — the **entire ascending-bucket redemption ranking (HP-38c)** is ordered by a corrupted rate. A 6-dec vault's `realizedRate` reads ~1e12× too high, pinning it at `MAX_BUCKET_INDEX`. |
| `bucketMembers` | `:587-599` `aums[i] = reportedAum[v]` | **EQ-DEC↑** — feeds the corrupted numbers to `_walk`. |
| **`list(address vault)`** | `:391-395` — *"Permissionless, but `vault` must be a factory-recognized instance"* | Not a decimals defect, but **load-bearing for §3 severity**. |

---

## 2. Existing mechanism — is `DecimalNormalizer` the right primitive?

### 2.1 What it is

`contracts/lib/DecimalNormalizer.sol` (45 lines). A **pure library with two
`internal` functions** — inlined at each call site, so there is *no* external-call
or delegatecall overhead, only the inlined branch + one `mul` or `div`:

- `toCanonical(uint256 amount, uint8 decimalsT) internal pure` — `:15`
- `fromCanonical(uint256 canonicalAmount, uint8 decimalsT) internal pure` — `:35`

Both **short-circuit to identity when `decimalsT == 18`** (`:16`, `:36`), so an
18-decimal paired asset pays essentially zero runtime cost. It is **stateless** —
it does not read or cache `decimals()`; the caller supplies `decimalsT`.

**Assessment: yes, this is the right primitive.** It is battle-tested in-tree, it
is free in the 18-dec case, and its canonical-18 convention already matches the
protocol's internal scale — which is CDT's scale. Nothing needs to be written.

### 2.2 It is already wired — three live paths

| Consumer | Call site | How `decimals` is sourced |
|---|---|---|
| `Oracle` | `Oracle.sol:973` `DecimalNormalizer.toCanonical(e.trustedReserveRaw, dec)` (import `:10`) | `sources[trustedAsset].decimals` — a cached struct field, not a live external call. |
| `LtvDisco` | `LtvDisco.sol:3244` / `:3249` (import `:21`) | `_decimalsCache[asset]`, defaulting to `18` if never captured (`:3242`, `:3247`). |
| `Cdp` | `Cdp.sol:4099` `toCanonical(amount, dec == 0 ? 18 : dec)` (import `:14`) | `assetDecimals[denom]` mapping with a 0-sentinel⇒18 fallback. |

**Every existing consumer caches decimals in storage rather than calling
`IERC20Metadata.decimals()` per-op.** That is the established house pattern and
any option below should follow it — which matters, because for the paired asset
the value is immutable at construction and can be an `immutable`, i.e. inlined
into bytecode at *zero* storage cost.

It is imported by **exactly** `Oracle.sol`, `LtvDisco.sol`, `Cdp.sol`. It is
imported by **none** of `Transmuter.sol`, `CuratorVault.sol`,
`DeploymentVaultBase.sol`, `RedemptionEngine.sol`, `CuratorRegistry.sol`.

> The fact that the protocol already solved this exact problem for **collateral**
> assets and never applied it to the **paired** asset is the strongest evidence
> that this is an oversight, not a design choice.

### 2.3 `DenomResolver` is **not** relevant — do not conflate it

`contracts/oracle/DenomResolver.sol` is a pure library whose single function is
`toUsd(uint256 price, uint8 denom, uint256 quoteUsdPrice)` (`:26`) with constants
`DENOM_USD=0 / DENOM_USDC=1 / DENOM_USDT=2` (`:15-17`).

It converts a **price quoted in USDC/USDT terms into a USD-quoted price**. It has
nothing to do with normalizing raw token amounts across differing `decimals()`.
**Price denomination ≠ token decimals.** It is dead: the only references in the
entire tree are `test/OracleAdapters.t.sol:8, 200, 204, 209`.

### 2.4 The KBD entry is **half stale** and should be corrected

`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md:96` (the task cited 67-73; the
actual line is **96**) reads:

> `DenomResolver`, `DecimalNormalizer` — present but not imported by live paths (confirmed via grep).

| Claim | Status |
|---|---|
| `DenomResolver` unwired | **Still accurate.** |
| `DecimalNormalizer` unwired | **STALE — wrong.** Three live consumers (§2.2). |
| "Latent issues (L9, L12) matter only once wired" | **STALE for L9** — it *is* wired, so L9 is live. (L9's checked-multiply remediation appears already applied in `DecimalNormalizer.sol:22-24`, `:43`, but the KBD line still tells a reader the whole library is dormant.) |

**Recommendation: split the entry into two lines** — keep `DenomResolver` under
"intentionally unwired", and move `DecimalNormalizer` out entirely with a pointer
to its three call sites. A reader trusting line 96 today would conclude the
protocol has no decimal-normalization capability at all, which is exactly the
wrong conclusion to reach while designing this fix.

### 2.5 Wiring ground truth — the mock hides everything

| Fact | Evidence |
|---|---|
| The deploy script tells the operator to wire **real mainnet USDC (6-dec)** | `script/DeployFullSystem.s.sol:280` — *"Set PAIRED_ASSET to the real mainnet USDC before launch; the mock fallback is a sim convenience"* |
| The fallback deploys an **18-decimal** token named "USDC" | `script/DeployFullSystem.s.sol:289-291` → `new MembraneToken("USD Coin", "USDC", owner)` |
| `MembraneToken` has **no `decimals()` override** ⇒ inherits OZ default 18 | `contracts/lib/Tokenfactory.sol:9` |
| The CuratorVault test mock is likewise 18-dec despite the name | `test/CuratorVault.t.sol:280` `usdc = new MockToken("USDC", "USDC");`, `MockToken` defined `:19-25` as bare `ERC20`, no override |
| Same for the factory suite | `test/CuratorVaultFactory.t.sol:11-17` |
| **Number of tests that exercise a 6-decimal paired/deposit asset: ZERO** | The only 6-dec mocks in the repo are `test/PassiveVenue4626.t.sol:14-19` (`MockToken6`) and `test/SupplyCapDecimals.t.sol:80` — both unrelated suites. `test/Oracle.t.sol:748` sets an oracle *source* decimals field, not a token. |
| **Deploy-time decimals validation anywhere in `contracts/` or `script/`: NONE** | grep for `decimals() == 18` / `!= 18` returns zero hits outside `DecimalNormalizer`'s own identity branches. `script/DeployFullSystem.s.sol` never calls `.decimals()` at all. |
| `_assertConformance` — the 315db6e3 tripwire template — has **no decimals assertion** | `script/DeployFullSystem.s.sol:1088-1346`; 258 lines of wiring `require`s, zero mention of decimals |

**Both deploy-conformance sims pass today only because the mock is 18-dec.** The
green CI is measuring a configuration the operator is explicitly instructed not
to ship.

---

## 3. Blast radius with real 6-decimal USDC

Throughout: `CDT` = 18 dec, `USDC` = 6 dec, scale gap **1e12**.

### 3.1 Class (c) — exploitable value extraction

#### Worked example 1 — the paired reserve drains for approximately zero

`drawForVault` (`Transmuter.sol:1950-1961`) is fee-exempt, bypasses the STEP-1
CDT→paired gate, and is **exempt from the STEP-2b LP floor** (`publicPath=false`).
Its only bound is `pairedBal >= received` (`:1833-1834`).

Suppose the Transmuter holds **10,000,000 USDC = 1e13 raw units**.

| Step | Value |
|---|---|
| Vault calls `drawForVault(cdtIn = 1e13)` | offers **1e13 CDT wei = 0.00001 CDT ≈ $0.00001** |
| `_transmuteCore` `:1819` sets `received = 1e13` | fee-exempt, so `effectiveOffered == amount` |
| Balance check `pairedBal (1e13) >= received (1e13)` | **passes** |
| Vault receives | **1e13 raw USDC = $10,000,000** |

**The entire paired reserve is purchasable for one one-hundred-thousandth of a
cent.** The `drawnOf[msg.sender] += usdcOut` ledger at `:1959` then records a
budget of 1e13, and the inline comment *"1:1, fee-exempt ⇒ usdcOut == CDT
converted"* is, under 6-dec USDC, false by twelve orders of magnitude.

**Reachability — verified, and it is worse than "permissioned":**

```
attacker
  └─ CuratorVaultFactory.createCuratorVault(params, salt)   ← PERMISSIONLESS
     contracts/CuratorVaultFactory.sol:60-71  (no modifier; the NatSpec at :58
     states outright "instantiation carries no protocol authority")
  └─ CuratorRegistry.list(vault)                            ← PERMISSIONLESS
     contracts/CuratorRegistry.sol:391-395  ("Permissionless, but `vault` must
     be a factory-recognized instance")
  └─ CuratorVault.rebalanceBuffer()                         ← external, NO AUTH
     contracts/vaults/CuratorVault.sol:1128
        └─ drawTracker.drawForVault(excess)                 :1144
              └─ _transmuteCore(true, …, gated=false, feeExempt=true)
```

Every link in that chain is open to any address. The **one** remaining question I
did **not** resolve, and am flagging rather than asserting: `excess` is derived as
`cdtBufferLedger - totalAssets()*bufferTargetWad` (`:1129-1131`), and
`cdtBufferLedger` only grows via `serveRedemption` (RedemptionEngine-only,
`:1060`) and `repayUserDebt` (LiquidationEngine-only, `:1586`). **An attacker
cannot stuff the buffer directly**, so whether they can *steer* `excess` to land
in the profitable window needs a targeted analysis I have not done.

That caveat bounds *exploitability*, not *severity*: the seam pays out 1e12× on a
path with no fee, no floor, and no auth, and the burden of proof that it is
unreachable sits with whoever wants to ship it.

#### Worked example 2 — the public swap robs every user, permissionlessly

`transmute(cdtIn=false, …)` is the **public, ungated, intended end-user path**
(`Transmuter.sol:1758-1763` restricts only the *other* direction).

| Step | Value |
|---|---|
| Alice deposits **1,000 USDC** | `amount = 1000e6 = 1_000_000_000` raw |
| STEP 2 fee, say 0.1% | `fee = 1e6`; `effectiveOffered = 999_000_000` |
| STEP 2b floor check | compares paired-to-paired — **passes cleanly, correct as written** |
| STEP 4 `:1819` `received = effectiveOffered` | **999_000_000 CDT wei** |
| Alice receives | **0.000000000999 CDT ≈ $0.000000001** |

**Alice pays $1,000 and receives one billionth of a dollar.** No attacker is
required. No malicious actor profits deliberately — the value simply accretes to
the Transmuter's CDT pool at the direct expense of every user who ever uses the
front door. This is a **permissionless, immediate, total loss of principal on the
protocol's primary user-facing swap**, and it is the single most damning
consequence of the finding.

### 3.2 Class (a) — silently wrong accounting

| Path | Mechanism | Who eats it |
|---|---|---|
| `CuratorVault.totalAssets()` (`:650-652`) | `cdtBufferLedger` (18-dec) added to `idleLedger + venues` (6-dec). A buffer holding $1 of CDT (1e18 wei) inflates a USDC vault's NAV by **1e18 raw = $1,000,000,000,000**. | Share price explodes. Whoever redeems *first* extracts the entire vault; later depositors get nothing. Identically in `DeploymentVaultBase.sol:360-362`. |
| `serveRedemption` (`:1057`) | `cdtKeep = min(usdcServed, cdtIn)`; with 6-dec USDC the `min` picks the raw USDC number, ~1e-12 of what is owed. | Vault serves full USDC, keeps 1e-12 of the CDT. **Vault (and its depositors) lose; the redeemer gets a free lunch.** |
| `CuratorRegistry.realizedRate` (`:562-571`) → `bucketOf` (`:577-579`) | CDT numerator over asset-decimal denominator. A 6-dec vault reads ~1e12× too high and pins at `MAX_BUCKET_INDEX`. | HP-38c ascending-bucket redemption ordering is inverted. Honest curators are mis-ranked. |
| `RedemptionEngine._walk` (`:263`) | Pro-rata weights mix decimals; a 6-dec vault is starved, then **slashed at `:280-281` for a shortfall it never owed**. | Innocent curators lose bonded stake. |
| `Transmuter.enterVault` (`:1235`, `:1401-1402`) | Paired-funded LPs credited ~1e12× less stake than equal-dollar CDT-funded LPs. | Paired-side LPs are effectively wiped at entry. |
| `Transmuter.exitVault` (`:1621`, `:1630-1671`) | Same numeric `stake` payable as either token. | Whichever leg is paid, one side is off by 1e12. |

### 3.3 Class (b) — revert / DoS

| Path | Mechanism |
|---|---|
| CDT deposit cap gate (`Transmuter.sol:1319-1323`) | `cdtAfter * 1e18 > cap * pairedAfter` with a 1e12-smaller `pairedAfter` ⇒ **fails closed**, blocking essentially all CDT deposits. Wrong, but in the safe direction. |
| `_transmuteCore` `cdtIn=true` at realistic size (`:1833-1834`) | Any *honest* draw of a meaningful CDT amount demands 1e12× that many raw USDC ⇒ `InsufficientPairedBalance`. The legitimate draw path is **bricked**; only the exploitatively-tiny amounts succeed. |
| `_ensureDepositAlignment` (`:3188-3218`) | Composition ratio is nonsense ⇒ the alignment gate rejects or admits arbitrarily. |

### 3.4 Explicitly safe — the value never crosses

Stated plainly so the memo does not overstate:

- **`seniorRefillEscrow`** and its entire claim/refill machinery — CDT-only, correct.
- **`drawForLiquidation`** — CDT-only, correct (its *inputs* are tainted upstream; its own math is not).
- **`cumulativePairedDeposited` / `cumulativePairedSwappedIn` / STEP-2b floor / `_currentUtilizationFeeWad`** — a genuinely isolated paired-only subsystem. **Correct as written; do not touch under any option.**
- **Swap fee bps math** (`:1786-1787`) and **`_distributeFeeFromSwap`** (`:3464-3494`) — denomination-preserving.
- **`DeploymentVaultBase.depositPrincipal` / `coverageOf`** — the CS-1/CS-2 coverage primitive is denominationally clean (`asset()` throughout). *(Its Cdp-side consumer is unverified — see §1.3 caveat.)*
- **`RedemptionEngine` claim ledger** and `_assertSolvent` — CDT-only.
- **ERC-4626 `deposit`/`withdraw` and `_decimalsOffset()`** — single denomination; the offset is inflation defense, not normalization.
- **`CuratorVault.settleProtocolPayment`** (`:925-941`) — already uses the correct pattern (trusts the Transmuter's return value rather than assuming equality). **A fix must not "correct" this call site.**
- **A CDT-denominated vault instance** (`_isCdtVault()`) — `asset() == cdt`, so no crossing exists. This is the configuration that works today.

---

## 4. Options — costed, not chosen

`Transmuter.sol` runtime is **45,331 B against the 24,576 B EIP-170 ceiling
(~1.84×, already red).** This is the dominant constraint: **any option that adds
bytes to `Transmuter` makes an already-failing size gate worse**, so the byte
column below is weighted heavily.

| | **O1 — Normalize at the swap only** | **O2 — Immutable paired scale factor** | **O3 — Require 18-dec paired asset** | **O4 — `DecimalNormalizer` at every crossing** |
|---|---|---|---|---|
| **Shape** | Convert only at `_transmuteCore:1819`, using `DecimalNormalizer` to/from canonical-18. Leaves all ledgers as-is. | Capture `uint8 pairedDecimals` (or an `immutable uint256 pairedScale`) in the ctor; apply at `:1819` **and** at every EQ-DEC ledger site inside the Transmuter. | Add a ctor `require(IERC20Metadata(paired_).decimals() == 18)` + the same in `_assertConformance`. Change nothing else. | O2, extended out of the Transmuter: canonical-18 becomes the interchange unit across `CuratorVault`, `DeploymentVaultBase`, `RedemptionEngine`, `CuratorRegistry`. |
| **Files touched** | 1 (`Transmuter.sol`) | 1 (`Transmuter.sol`, ~9 sites: `:1235`, `:1319-1323`, `:1401-1402`, `:1621`, `:1630-1671`, `:1819`, `:3061-3077`, `:3165-3178`, `:3188-3218`) | 2 (`Transmuter.sol` ctor + `DeployFullSystem.s.sol`) | 6+ (`Transmuter`, `CuratorVault`, `DeploymentVaultBase`, `RedemptionEngine`, `CuratorRegistry`, `CuratorVaultFactory` params; plus the `Cdp:4207` coverage consumer if §1.3's caveat resolves against us) |
| **EIP-170 cost on `Transmuter`** (45,331 B, ceiling 24,576) | **Low.** One inlined `toCanonical`/`fromCanonical` pair. Identity branch is free for 18-dec. Est. **+100–250 B** — *unmeasured*. | **Medium.** ~9 inlined conversion sites + one `immutable` (immutables are inlined into bytecode, **no SLOAD, no storage slot**). Est. **+400–900 B** — *unmeasured*. | **Effectively zero, possibly negative.** A ctor `require` lives in **creation** code, not runtime — it does **not** count against EIP-170 runtime size at all. The `_assertConformance` half is script-only. | **Medium on `Transmuter`** (= O2) **plus** meaningful additions to `CuratorVault` and `CuratorRegistry`, whose own headroom is unmeasured here. |
| **Correctness achieved** | ❌ **Partial and dangerous.** Fixes the swap and therefore §3.1's two worked examples — but leaves `enterVault`/`exitVault`/cap-gate/alignment (§1.1) *and every vault- and registry-side site* (§1.2–1.5) still mixing. Would produce a system that *looks* fixed. | ⚠️ **Transmuter-complete.** Every crossing inside `Transmuter.sol` correct. Vault NAV (`totalAssets`), `serveRedemption:1057`, `_walk:263`, `realizedRate:562-571` **remain broken**. | ✅ **Complete by construction** — the invariant every site already assumes becomes enforced rather than assumed. Zero arithmetic changes; nothing can regress. | ✅ **Complete and general.** The only option under which a 6-dec paired asset is actually correct end-to-end. |
| **Migration risk** | Low (one expression) but **high false-confidence risk** — the residual §1.2–1.5 defects are the silent-accounting class, the hardest to detect post-launch. | Moderate. Touching `exitVault`'s payout arms and the cap gate is money-path surgery. The paired-only subsystem (§3.4) **must not be touched** and sits adjacent to sites that must be. | **Lowest of all four.** No arithmetic changes at all. The only risk is that a wrong 18-dec token gets wired instead — which the same `require` catches. | **Highest.** Six+ contracts, three of which are money paths under active development on this branch. High collision risk with in-flight CS-1/CS-2 work. |
| **What it forecloses** | Nothing permanently, but establishes a partial fix that later work must finish — the worst position to defend in an audit. | Non-Transmuter integrations of a non-18-dec paired asset remain unsafe; the vault surface still needs O4 later. | **Forecloses real mainnet USDC as the paired asset** — the single biggest strategic cost. Requires an 18-dec wrapper (e.g. a wrapped-USDC ERC-4626 or a purpose-deployed 18-dec stable) with its own trust, liquidity, and integration surface. Directly contradicts `DeployFullSystem.s.sol:280`. | Nothing. Strictly the most general. |
| **Honest read** | **Not recommended standalone.** Only defensible as stage 1 of a committed path to O4. | A coherent stage 1 of O4 *if* O4 is committed to. Standalone it ships a half-fixed system. | Cheapest, safest, most restrictive. Turns a critical exploit class into a config constraint. **Its cost is entirely strategic (no native USDC), not technical.** | The right long-term answer. Its cost is entirely schedule and EIP-170, not correctness. |

**Cross-cutting notes for whichever option is picked:**

1. **Follow the house pattern: cache, don't call.** All three existing
   `DecimalNormalizer` consumers read a cached/stored decimals value rather than
   calling `IERC20Metadata.decimals()` per-op (§2.2). For the paired asset the
   value is fixed at construction, so an `immutable` is strictly better than the
   `LtvDisco`/`Cdp` mapping pattern — inlined into bytecode, no storage slot.
2. **Never silently default to 18.** `LtvDisco.sol:3242` and `Cdp.sol:4099` both
   fall back to `18` when decimals were never captured. For the paired asset that
   fallback would **reintroduce exactly this bug**. It must revert instead.
3. **Do not touch the paired-only subsystem** (§3.4) under any option.
4. **Do not "fix" `settleProtocolPayment:932-940`** — it is already correct.
5. **O3 is compatible with all of O1/O2/O4** and can ship *first* under any of
   them, since a later normalizing fix simply relaxes the constraint.

---

## 5. Recommended deploy-time tripwire (independent of the option chosen)

**This is the one action recommended for immediate execution**, in the spirit of
`315db6e3` (disco-oracle wiring: mis-wire class made deploy-fatal). It is correct
under **every** option in §4, so it can land before the option is decided and does
not prejudge it.

**Location:** `script/DeployFullSystem.s.sol::_assertConformance` (`:1088-1346`) —
the file's established home for wiring invariants, currently containing **zero**
decimals assertions.

**Shape — a self-relaxing gate:**

```
// G-DEC: the Transmuter's swap math and both vault families' peg-book NAV
// assume decimals(pairedAsset) == decimals(CDT). Nothing in the contracts
// enforces it. Until a normalizing option lands, equality is MANDATORY.
// After one lands, the Transmuter exposes pairedScale() and this gate
// self-relaxes without further edits to this script.
if (s.pairedAsset != address(0)) {
    uint8 pd = IERC20Metadata(s.pairedAsset).decimals();
    uint8 cd = IERC20Metadata(s.cdt).decimals();
    bool normalizerWired = false;
    try ITransmuterDecimalAware(s.transmuter).pairedScale() returns (uint256 sc) {
        normalizerWired = (sc != 0);
    } catch { /* selector absent ⇒ pre-fix bytecode ⇒ equality required */ }
    require(pd == cd || normalizerWired,
        "G-DEC: pairedAsset decimals != CDT decimals and no normalization wired");
}
```

**Why this shape and not `require(pd == 18)`:**

| Option chosen | Behaviour of the gate |
|---|---|
| **None yet (today)** | `pairedScale()` selector absent ⇒ `catch` ⇒ hard `pd == cd`. **Wiring real 6-dec USDC becomes deploy-fatal.** Exactly the desired outcome. |
| **O3** | Passes trivially; the ctor `require` is the belt, this is the suspenders. |
| **O1 / O2 / O4** | `pairedScale()` exists and is nonzero ⇒ gate relaxes automatically. **No edit to this script needed when the fix lands.** |

A flat `require(pd == 18)` would silently need reverting under O1/O2/O4 — i.e. it
would prejudge the owner's decision. This version does not.

**Two supporting items, both cheap:**

- **T2 — kill the lying mock.** `script/DeployFullSystem.s.sol:289-291` deploys
  an 18-decimal `MembraneToken` *named* "USD Coin"/"USDC" (`contracts/lib/Tokenfactory.sol:9`
  — no `decimals()` override). Rename it (`"Mock Paired 18"`/`"MP18"`) or make its
  decimals explicit. The name is the reason this survived review: every reader,
  test, and sim sees "USDC" and assumes 6.
- **T3 — one 6-decimal test fixture.** Today **zero** tests wire a 6-dec
  paired/deposit asset (§2.5). A single `MockToken6` (the pattern already exists
  at `test/PassiveVenue4626.t.sol:14-19`) instantiated in the `CuratorVault` /
  `Transmuter` suites converts this entire class from invisible to a red test.
  Under O3 it becomes the negative test proving the `require` fires.

**Sequencing recommendation:** T1 + T2 + T3 land **now**, independent of the §4
decision. They cost no runtime bytes, cannot regress money paths, and make it
impossible for this class to ship silently while the option is debated.

---

## 6. Draft row for `specs/CAPITAL_LOSS_SURFACE.md`

*(Draft only — **not** appended to the file. `{OPTION}` is the parameterised slot;
substitute `O1`/`O2`/`O3`/`O4` once the owner rules.)*

**Category A (direct capital-loss vectors) — proposed row `A-DEC`:**

| # | Organ / Contract | Action / Param | Loss mechanism | Required mitigation | Spec invariant |
|---|---|---|---|---|---|
| A-DEC | Transmuter (+ CuratorVault, DeploymentVaultBase, RedemptionEngine, CuratorRegistry) | Wire `pairedAsset` at construction with `decimals() != decimals(CDT)` (e.g. real 6-dec mainnet USDC per `script/DeployFullSystem.s.sol:280`) | The swap (`Transmuter.sol:1819` `received = effectiveOffered`), the LP composition ledgers (`:1235`, `:1401-1402`), the cap gate (`:1319-1323`), the exit payout (`:1621`, `:1630-1671`), both vault families' peg-book NAV (`CuratorVault.sol:650-652`, `DeploymentVaultBase.sol:360-362`), the redemption CDT clamp (`CuratorVault.sol:1057`), the pro-rata walk (`RedemptionEngine.sol:263`) and the curator ranking (`CuratorRegistry.sol:562-571`) all treat CDT and paired raw units as commensurable. With 6-dec USDC every crossing is off by **1e12**: public `transmute(false, …)` pays a depositor ~1e-12 of principal, and the fee-exempt floor-exempt `drawForVault` seam (`:1950-1961`) buys the entire paired reserve for ~1e-12 of its value. | **CAP** — `{OPTION}` makes the invariant structural: {O3: ctor `require(decimals(paired) == decimals(CDT))`; O1/O2/O4: `DecimalNormalizer` canonical-18 conversion at every crossing, with an immutable paired scale captured at construction and **no** silent 18-dec fallback} — **plus** the deploy-fatal `G-DEC` gate in `_assertConformance` (`script/DeployFullSystem.s.sol:1088-1346`), which is correct under every option. | `TR.inv_paired_decimals_normalized` (new), `TR.inv_swap_value_preserving` (new), `CV.inv_total_assets_single_denomination` (new), `CR.inv_aum_comparable_across_vaults` (new) |

**Notes for whoever appends this:**

- The existing mitigation table (`specs/CAPITAL_LOSS_SURFACE.md:15-23`) has no
  code for *"enforced at deploy time by a conformance assertion."* **CAP** is the
  closest fit ("value bounded by a constant baked into the contract code, immutable
  by either owner or governance") and O3 fits it exactly. Consider adding a
  **`CONF`** code — *deploy-fatal conformance assertion, verified by
  `_assertConformance`* — since `315db6e3` established this as a real mitigation
  class the table does not yet name.
- This row is unusual for Category A in that the harmful action is a **deployment
  wiring choice**, not a post-launch admin action. It still satisfies
  `AC.inv_no_unilateral_capital_loss_path` framing: today a single deployer,
  following the script's own written instruction at `:280`, produces total user
  capital loss with no observable window.

---

## 7. What I verified vs what I inferred

### Verified — read the cited lines directly

| Claim | How |
|---|---|
| `Transmuter.sol:1819` is literally `received = effectiveOffered;` under a comment reading `// [STEP 4: 1:1 swap math. We branch on direction.]` | Read `:1750-1840` |
| `Transmuter.sol` contains **no** `decimals()` call, `IERC20Metadata` import, or per-token scaling factor | grep across the file |
| `pairedAsset` set once at `:785`, no setter, `_validateConfig:3148-3156` checks fees only | Read ctor + validator |
| `exitVault` sums `cdtFree + pairedBal` (`:1621`) and pays the same numeric `stake` as either token (`:1630-1671`), with the comment *"denomination-blind value claim"* at `:1638-1639` | Read `:1610-1675` |
| `enterVault:1235` `funds = fundsCdt + fundsPaired`; cap gate `:1319-1323`; ledgers `:1401-1403` | Read all three ranges |
| `drawForVault:1950-1961` — `gated=false, feeExempt=true, publicPath=false`, comment *"1:1, fee-exempt ⇒ usdcOut == CDT converted"* | Read `:1940-1975` |
| STEP-2b LP floor is paired-only and therefore **correct**, and only guards `!cdtIn` | Read `:1799-1807` |
| `CuratorVault.totalAssets():650-652` is exactly `idleLedger + cdtBufferLedger + _venueTotal()` | Read `:640-660` |
| `CuratorVault:1057` `cdtKeep = usdcServed < cdtIn ? usdcServed : cdtIn` | Read `:1045-1080` |
| `CuratorVault:1529-1530` cross-denom `min(amount, claim)` | Read `:1524-1536` |
| `settleProtocolPayment:932-940` correctly uses the Transmuter's returned `cdtReceived` | Read `:925-945` |
| `_liquidCdtBounded:1477-1509` — paired-bound math clean, CDT added only at `:1508` | Read in full |
| `RedemptionEngine:263` pro-rata; `:273` passes one number as both args; `:280-281` slashes the shortfall | Read `:255-290` |
| `CuratorRegistry.realizedRate:562-571` divides CDT `trailing` by asset-dec `reportedAum`; `bucketOf:577-579`; `bucketMembers:587-599` | Read `:555-600` |
| `CuratorRegistry.list:391-395` is **permissionless** (NatSpec says so) | Read `:385-400` |
| `CuratorVaultFactory.createCuratorVault:60-71` has **no modifier**; NatSpec `:58` says instantiation carries no authority | Read `:58-72` |
| `CuratorVault.rebalanceBuffer:1128` is `external nonReentrant` with **no auth**, calls `drawForVault(excess)` at `:1144` | Read `:1115-1160` |
| `DecimalNormalizer` is a pure library, two `internal` functions, identity at 18 dec, stateless | Read all 45 lines |
| `DecimalNormalizer` wired at `Oracle.sol:973`, `LtvDisco.sol:3244`/`:3249`, `Cdp.sol:4099` (imports `:10`, `:21`, `:14`) | grep across `contracts/` |
| KBD entry is at **line 96**, not 67-73, and says both libs are unimported | Read `:90-100` |
| Deploy script `:280` instructs real mainnet USDC; `:289-291` falls back to `new MembraneToken("USD Coin","USDC",owner)`; `MembraneToken` (`Tokenfactory.sol:9`) has no `decimals()` override | Read `:276-295` + grep |

### Inferred / delegated — NOT independently re-read by me

| Claim | Basis | Confidence |
|---|---|---|
| `LiquidationEngine.sol:1181`/`:1204` passes a CDT-denominated `sendAmount` into `repayUserDebt` | Subagent trace, not re-read by me | High — but **verify before costing any option**, since it determines whether `:1529-1530` is a real crossing |
| `DeploymentVaultBase` line numbers (`:360-362`, `:552-553`, `:514-537`, `:506-511`) | Subagent trace | High (structural port of CuratorVault, which I read) |
| Test-suite sweep: zero tests use a 6-dec paired/deposit asset | Subagent grep of `test/` | High |
| `_assertConformance` (`:1088-1346`) contains no decimals assertion | Subagent grep of the isolated function body | High |
| `Cdp.sol:4207-4214` compares asset-dec coverage against CDT-dec debt | Subagent trace only; **I did not read it** | **Medium — explicitly flagged as needing its own pass** |
| Byte-cost estimates in §4 | Engineering judgment. **`forge` was not run** (another agent owns the build) | **Low — must be measured before the option is chosen** |
| Transmuter runtime = 45,331 B vs 24,576 ceiling | Taken from the task brief / prior commit message, not re-measured | Medium |

### Deliberately not done

- **No code was written or modified.** No `contracts/`, `script/`, or `test/`
  file was touched. `forge` was not invoked.
- **No option was selected.** §4 is a cost table, not a recommendation. The only
  recommendation in this memo is the §5 tripwire, which is option-neutral.
- **`DeploymentVaultFactory.sol` and `rulevaults/LqBidderVault.sol` were not
  swept.** `CuratorVault.sol:1713` references an `LqBidderVault.syncAum`
  precedent, so the AUM-mixing pattern of §1.5 plausibly repeats there. **Unverified
  — flagged, not asserted.**
- **Behaviour under a paired asset with >18 decimals** was not analysed. Unlikely
  in practice; would flip the direction of several inequalities in §3.
