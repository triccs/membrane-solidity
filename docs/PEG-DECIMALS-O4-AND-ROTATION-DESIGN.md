# Paired decimals end-to-end (O4) and peg rotation (W8): design memo

**Date:** 2026-09-28
**Branch:** `claude/cool-knuth-pwllme`, cut from `claude/blissful-mendel-6k25wq` @ `aa31a3a5` (contains `716853f2`)
**Status:** ⚠️ **MEMO ONLY: AWAITING OWNER REVIEW.** No contract, test, or script was changed. The byte figures in §A6 come from a throwaway prototype that was built in a scratch worktree and then discarded.
**Supersedes:** the open option choice in `docs/PAIRED-ASSET-DECIMALS-DESIGN.md` §4 (this memo proposes O4; the choice is yours). It also refines `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A13–A14 (HP-60..69) under the 2026-09-28 rulings.

**Owner rulings this memo builds on (2026-09-28):**
- **R1.** The Transmuter is **always 1:1**: one CDT for one whole unit of its paired asset. The peg does not float.
- **R2.** The peg **asset** changes over time. A peg switch deploys a **new** Transmuter. `pairedAsset` and `pairedScale` stay `immutable`.
- **R3.** On rotation, the post-debt-minting infrastructure (vaults, and sinks such as the q-racing `TransmuterSenioritySink`) is re-deployed and re-connected to the new Transmuter.
- **R4.** Positions, including the global senior, stay with the Transmuter they were opened in.

Consequence of R1–R4: every Transmuter instance must be correct for any paired decimals, and so must every contract that crosses CDT↔paired against it.

---

## 0. The "an earlier branch already fixed this" check

| Where | Result |
|---|---|
| All 11 branches on `origin` (checked again today) | Only `claude/blissful-mendel-6k25wq` (the base, `716853f2`) has decimal handling in `contracts/Transmuter.sol`. **None** has it in `contracts/vaults/*`, `RedemptionEngine`, `CuratorRegistry` or `CuratorAllocator`. `git log --all -S pairedScale` finds only `716853f2`. |
| `feat/coverage-containment-curatorvault` (named in the 2026-09-07 memo) | Not on `origin`. The containment commits (`3f6dc4a9`, `78258f96`, `05543b02`) are in history and contain no decimals work. |
| MembraneFinance fork | Not reachable from this session (`list_repos` does not show it). |

**Most likely explanation:** the "earlier fix" is `716853f2` itself, which is the Transmuter-only step (option O2). **Question Q0 (§C):** if there is another branch with vault-side decimals work, please point me to it before implementation starts, so I reconcile with it instead of duplicating it.

---

# PART A: paired decimals, end-to-end (option O4)

## A1. Unit convention (one rule for the whole system)

- **Canonical unit = CDT base units (18-dec).** Every cross-contract amount, every registry ledger, and every CDT-side comparison is canonical.
- **ERC-4626 surfaces stay in `asset()` units.** That means `totalAssets`, `convertTo*`, `deposit`/`withdraw`/`redeem`, and the share math. The standard requires it, and share price must not jump by 1e12.
- Each contract that holds a paired amount converts **at its own boundary** with an immutable pair captured at construction, not per operation:
  - `up = 10**(18 − d)` and `down = 1` when `d ≤ 18`
  - `up = 1` and `down = 10**(d − 18)` when `d > 18`
  - `toCdt(p) = p·up/down` and `toAsset(c) = c·down/up`. Both floor.
- **Range:** `0 ≤ d ≤ 36`, and construction reverts outside it. There is **no silent 18 fallback**: a token without `decimals()` reverts construction, which is the existing Transmuter behaviour.
- **Rounding rule:** every conversion floors **against the party receiving value**. Each site in §A3 names the attacker direction, per N10.
- **Paired-only accumulators stay in paired units:** `cumulativePairedDeposited`, `cumulativePairedSwappedIn`, `deployedPairedAsset`, `pendingPairedRevenue`, `drawnOf`, `retiredOf`. The 2026-09-07 memo §3.4 applies unchanged.

`lib/DecimalNormalizer` computes `10**k` on every call. The two-immutable form costs one `MUL` and one `DIV` with no exponentiation. I use the immutable pair. `DecimalNormalizer` stays in use where decimals are **not** fixed at construction (Oracle, LtvDisco, Cdp).

## A2. Transmuter: any decimals (work item 1)

| Change | Detail |
|---|---|
| Constructor | Replace `if (pd > cd) revert` with `if (pd > cd + 18) revert InvalidSwapFunds()`. Set `pairedScale = up` (the name and meaning are kept for `d ≤ 18`, so the G-DEC gate and existing tests read the same) and a new `immutable pairedDown = down`. |
| All 9 conversion sites | Replace `x * pairedScale` / `x / pairedScale` with `_toCdt(x)` / `_toPaired(x)` (two internal helpers). The sites are: enter sum `:1421`; alignment `:3670`, `:3672`; effective target `:3642`, `:3647`; exit `:1862`, `:1905`; STEP 4 `:2042`; rate history `:3540`; `vaultInfoForAcquisition` `:3570`. |
| `cumulativeVolume` | Stays mixed-raw. It is analytics only, with no reader that gates value. I document it and do not convert it, to save bytes. |

**Direction check for d > 18** (new behaviour; every site floors against the receiver):
- A paired deposit is credited `floor(p/down)` CDT of stake. The sub-unit paired dust stays in the pool.
- A paired exit pays `v·down`, which is exact.
- A paired→CDT swap receives `floor(p/down)`, and reverts at zero (`InvalidSwapFunds`).
- A CDT→paired swap receives `c·down`, which is exact.
- The shortfall guard counts `floor(pairedBal/down)`. It under-counts, so it reverts rather than overpays.

## A3. Vault family, engine, registry, allocator, Cdp consumer (work item 2)

Current EQ-DEC sites were re-traced on `aa31a3a5`. The line numbers below are current.

**A structural fact changes the picture:** `CuratorAllocator` (`:66-71`, HP-A21) admits **only 18-dec** CDT/paired assets. Every CuratorVault-side crossing is therefore **latent** today. The same gate makes `DeployFullSystem` revert on a 6-dec paired asset, so a 6-dec Transmuter cannot currently be deployed in the full system. O4 removes that gate. It is the last step, after every site below converts.

### A3.1 CuratorVault: captures `(up, down)` in the constructor

For a paired vault the constructor now **requires** `asset == ITransmuter(drawTracker).pairedAsset()` and copies that Transmuter's `(pairedScale, pairedDown)`. Today `drawTracker` is never validated, so this also closes the "vault bound to the wrong Transmuter" hole. A CDT vault has `up = down = 1`.

| Site | Fix | Attacker direction (N10) |
|---|---|---|
| `totalAssets` `:644` | `idle + toAsset(cdtBufferLedger) + venues` | A depositor wants NAV **high** at redeem and **low** at deposit. The buffer floor under-states NAV by < 1 asset unit, which is dust in the pool's favour. The test bounds NAV from both sides against a hand-computed dollar value. |
| `_refillBuffer` `:723`, `rebalanceBuffer` trigger `:1153` | Compare the CDT buffer to `toCdt(target)` | A curator wants the trigger **early** (a free draw) or **never** (hoard CDT). Both sides of the threshold are pinned. |
| `rebalanceBuffer` booking `:1175-1183` | Book `toCdt(usdcOut)` against `excess` | Today with 6-dec the baseline drops by about the whole `excess`, which suppresses the performance fee. |
| `serveRedemption` `:1064-1098` | The engine passes **CDT-value** amounts. The vault serves `toAsset(take)` asset units and returns the **CDT value served**, `toCdt(paid)`. The CDT clamp and gain/loss book use CDT on both sides. | The lender wants to be paid more than `take` and the vault wants to keep more CDT. The test is two-sided on (paid asset, kept CDT). |
| `retrievableCdt` `:1398`, `_liquidCdtBounded` `:1526-1556` | `min(toCdt(principal), cdtBuffer + toCdt(netPaired))`. Today `netCdt` is paired units that were never scaled. | The borrower wants it **high**, so the LE over-recalls and reverts. The protocol wants it **low**, so the liquidation under-recovers. Both bounds are pinned. |
| `repayUserDebt` `:1596-1696` | The `amount` claim is in CDT. `claim = toCdt(convertToAssets(shares))`. The buffer leg is CDT. The idle leg gathers `ceil(stillNeeded/up)` asset. `valueSpent` is in **asset** units: `toAsset` of the buffer part rounds **up**, then the idle part is added. | The user wants **fewer** shares burned for the debt repaid. `valueSpent` rounds up, which is against the user. Pinned both ways. |
| `coverageOf` `:1501` | Return `toCdt(depositPrincipal[user])`, which is CDT value. **This fixes the Cdp consumer (`Cdp.sol:5945-5992`) with 0 Cdp bytes.** | The borrower wants coverage **high**, which zeroes their rate. Today with 6-dec it reads 1e12× **low** (fail-safe). After the fix the test asserts it is exactly the dollar value. |
| `settleProtocolPayment` `:952-958` | **Unchanged.** It already uses the Transmuter's return value. | — |

### A3.2 DeploymentVaultBase: same sites, same fix

The sites are `totalAssets` `:360`, `maxWithdraw` `:455`, `retrievableCdt` `:488`, `_liquidCdt` `:514-536`, `repayUserDebt` `:552-626`, `_deployExcess`/`_refillBuffer` `:655`/`:677`, the `rebalanceBuffer` trigger `:703`, `_payout` CDT fallback `:748` (this one pays 1e-12 of value today), and the `compoundRewards` `credited` field `:1013`. `(up, down)` goes in proxy-initialized storage, because the base is behind a proxy and cannot hold immutables. The initializer requires `asset == transmuter.pairedAsset()`.

**⚠️ Size blocker (Q2):** `DeploymentVaultUSDe` is **24,180 B, with 396 B of headroom**. Roughly 10 conversion sites in the base will very likely push it over EIP-170 (estimate +400 to 700 B, **unmeasured** until built). There are three ways forward:
- **(a)** Convert the base and buy the bytes back in USDe. There is no known cut today.
- **(b)** Make the DeploymentVault family **18-dec-only** for its paired asset. The factory and initializer would `require(decimals == 18)`, fail closed, with 0 bytes on the base. The factory is per-peg anyway (§B2), so a non-18 peg would simply get no DeploymentVault family until (a) is done.
- **(c)** Convert only the value-moving sites (`_payout`, `repayUserDebt`, `retrievableCdt`, `_liquidCdt`) and fail-close the rest.

**My recommendation is (b).** Under CS-3 containment, coverage only counts listed CuratorVaults (`DeploymentVaultFactory.canonicalVenue` requires `isListed && redemptionExposed`). DeploymentVaults are therefore not on the coverage path. A fail-closed 18-dec gate is the honest state until someone funds the bytes.

### A3.3 RedemptionEngine

- The engine quantizes each vault's `take` **down** to a whole served-asset unit, `take −= take % up` (for `d ≤ 18`). The vault's conversion is then exact, and the shortfall slash can never fire on rounding dust. If it could, an honest curator would be slashed for 1 wei.
- The leftover CDT (< 1 unit per vault) rolls to the next vault or bucket, and the claim ledger keeps it.
- The slash is `take − got`, CDT against CDT. Today it is CDT minus paired, which slashes innocent 6-dec vaults.
- The pro-rata split `:292` and the AUM cap `:293` become commensurable once `trackedAum` is canonical (A3.4).
- `servedAsset`'s `(up, down)` is captured immutably in the constructor.

### A3.4 CuratorAllocator and CuratorRegistry: canonical AUM, zero registry bytes

- The registry already treats `trackedAum` as "CDT-value WAD" (`:258`). Its `aumCap` (CDT), `realizedRate` (CDT payments ÷ AUM), `_totalExposedAum` and the avoidance rate are all correct **iff** `trackedAum` is canonical.
- **So the fix lives entirely in the allocator.** It gets per-asset `(up, down)` and calls `creditAum(vault, toCdt(received))` and `debitAum(vault, toCdt(principalDebited))`. Its own share book stays in asset units.
- **Rounding direction:** a curator wants its rate **high** (a higher bucket is walked later and pays less φ), so it wants AUM **under**-stated. For `d > 18`, credit therefore rounds **up** and debit rounds **down**. For `d ≤ 18` both are exact.
- HP-A21's 18-dec admission is **removed** and replaced by "asset ∈ {CDT, pairedAsset}, `decimals ≤ 36`, `(up, down)` captured". **This is a CAPITAL_LOSS_SURFACE edit (N2)**: the HP-A21 row is amended **before** the handler (§A7).
- **Registry: 0 bytes.** Ranking across two Transmuters with different decimals compares canonical rate with canonical rate. The side-by-side test in §A5 proves it.

### A3.5 Cdp

| Path | Verdict |
|---|---|
| Peg debt (`_increaseDebt` `pegDebt=true`, `:1934-2044`) | **Correct as is.** Every amount it records or compares (peg segment, debt minimum, `totalBorrowedAgainstAsset`, supply-cap `debt_total`, `requireBorrowAllowed`, mint) is in CDT. The only crossing is inside `transmute`, which converts. There is one residue: `amount mod up` CDT (< $1e-6 at 6-dec) stays in the Transmuter as dust and is charged to the borrower's debt, and `amount < up` reverts. For `d > 18` the result is exact. **No Cdp change. Tests at 6, 18 and 24 dec.** |
| Coverage (`:5945-5992`) | Fixed at the source (`coverageOf` returns CDT value, A3.1). **0 Cdp bytes.** |
| `setTransmuterForPeg` | **Never called in `DeployFullSystem`**, so the peg-debt path is disabled in production today. This is flagged, not changed. Rotation (§B) replaces it with the router. |

LiquidationEngine: `sendAmount = min(CDT debt, retrievableCdt)` becomes CDT-against-CDT after A3.1. There is no LE change.

## A4. Deploy tripwire (work item 4)

`_assertConformance` gains a block called **G-DEC**, one per Transmuter instance:
- `T.pairedScale() · T.pairedDown()` equals `10**|dec(CDT) − dec(paired)|`, with the correct side set.
- `dec(paired) ≤ 36`.
- `dec(CDT) == 18`.
- For every vault, the engine and the allocator: the captured `(up, down)` equals its Transmuter's.
- Every paired vault satisfies `asset == T.pairedAsset()`.

Also:
- **T2:** rename the mock to `new MembraneToken("Mock Paired 18", "MP18", owner)`.
- **New:** a `PAIRED_DECIMALS` env var (default 18) makes the sim deploy a mock paired token with that many decimals. CI runs `DeployFullSystem` at **6 and 18**. Today 6 cannot deploy at all (HP-A21).

## A5. Tests (the done-bar)

**Real tokens:** a 6-dec USDC-shaped token, 18-dec, a 24-dec, and fuzzed `d ∈ [0,36]`. No mock stands in for any `contracts/` type.

Every value test asserts **balance deltas** (§7.3) and states the attacker direction in the test body (N10).

1. **Transmuter fuzz** over `d`, amount and path. Each case is bounded two-sided against the 1:1 rule (1 CDT ⇄ 1 whole paired unit):
   - `transmute` both directions
   - `drawForVault` / `retireForVault`
   - exit in `PROPORTIONAL`, `CDT` and `PAIRED`
   - The bound is `value_out ≤ value_in` and `value_in − value_out < 1 unit + fee`.
2. **Vault NAV and ranking invariants** (a handler-driven invariant suite on CuratorVault plus a 6-dec Transmuter):
   - `totalAssets` sits within ±1 asset unit of the hand-computed dollar value.
   - `coverageOf` equals `toCdt(principal)`.
   - `realizedRate` equals the dollar rate within 1 wei of rounding.
3. **Side-by-side test:**
   - Setup: Transmuter A (6-dec) and Transmuter B (24-dec) are both live. Each has a CuratorVault and pays the same dollar APR. One registry and one allocator.
   - Each Transmuter is 1:1.
   - `realizedRate(vA) == realizedRate(vB)` within rounding.
   - Doubling B's dollar payment moves only B up a bucket.
   - A redemption walk across both pays each lender the right token and slashes nobody.
4. **Cdp peg debt at 6, 18 and 24 dec:** the borrower receives `floor(amount/up)` (or `amount·down`), and debt is `amount`.
5. **Deploy sims at 6 and 18.** Negative tests for `d = 37` and for a missing `decimals()`.

Suite scope: `forge test` excluding `test/CuratorAprRate.t.sol`, which is broken at base.

## A6. Bytes: measured and estimated

| Contract | Baseline (B) | Δ | Source |
|---|---|---|---|
| Transmuter | 52,195 | **+233** (measured) | prototype build (§A6.1) |
| CuratorVault | 21,986 (2,590 headroom) | est. +500 to 900 | estimate |
| DeploymentVaultUSDe / 4626 / AaveV3 / YearnV2 | 24,180 / 22,141 / 21,833 / 22,413 | option (b) about 0; (a) est. +400 to 700 each | estimate; **(a) breaches USDe** |
| RedemptionEngine | 7,198 | est. +100 to 200 | estimate |
| CuratorAllocator | 4,231 | est. +300 to 500 | estimate |
| CuratorRegistry, Cdp, LiquidationEngine | 16,550 / 57,070 / — | **0** | design choice |

`scripts/check-sizes.sh` fails on **any** growth of the trio. **A Transmuter increase therefore needs your explicit OK to re-baseline (Q1).** Otherwise it has to be offset. The offset exists in Part B: moving W4 draw/retire out of the Transmuter to the router (HP-66) removes `drawForVault`, `retireForVault`, `drawnOf`, `retiredOf` and `_requireListedVault`.

### A6.1 Transmuter prototype measurement

Measured 2026-09-28 with forge 1.7.1 and solc 0.8.28 (via_ir, 200 runs), on `aa31a3a5` plus the §A2 change. The change adds an immutable `pairedDown`, a 0..36 range check, and the `_toCdt`/`_toPaired` helpers at all 9 sites. The prototype worktree was discarded.

| | Runtime (B) | Initcode (B) |
|---|---|---|
| Baseline (`aa31a3a5`, matches `audit/size-baseline.txt`) | 52,195 | 54,127 |
| Prototype | 52,428 | 54,445 |
| **Δ** | **+233** | **+318** |

The other rows in this table are estimates until built. Each will be measured and stated in its commit.

## A7. CAPITAL_LOSS_SURFACE rows (N2), written into the register before any handler

| Row | Change |
|---|---|
| **GS-A2** amend | The constructor accepts `0 ≤ d ≤ 36` (was `d ≤ 18`). Add the `pairedDown` immutable and the d > 18 floor directions. Remove "vault family NOT converted". |
| **HP-A21** amend | Admission becomes "CDT or paired, `decimals ≤ 36`, `(up, down)` captured, credits and debits canonical". The rounding direction goes against the curator's rate. The mitigation stays **CAP**. |
| **DEC-A1** new | Vault/engine/allocator `(up, down)` is captured once from the bound Transmuter. It is immutable (a proxy-init slot for DeploymentVault). Construction reverts if `asset ≠ T.pairedAsset()`. Mitigation: **CAP** plus **CONF** (G-DEC). **CONF** is a new mitigation code, "deploy-fatal conformance assertion", as proposed in the 2026-09-07 memo §6. **Q3.** |

## A8. N1: this is a bug fix, so three artifacts

1. **Instance:** the 6-dec regressions in §A5 (pasted RED on base, per §7).
2. **Class detector:** `scripts/check-paired-crossings.py`, wired into `forge test`'s CI job. It greps `contracts/` for `cdtBufferLedger`/`cdt`-named quantities added to or compared with `asset()`/`idle`/`venue` quantities without passing through `toCdt`/`toAsset`. **Plus** the invariant in §A5 item 2, parametrised over `d`.
3. **Wiring:** the G-DEC deploy block and the 6-dec deploy sim in CI.

---

# PART B: peg rotation (W8), reconciled with the 2026-09-28 rulings

## B1. What the rulings change in HP-60..69

| HP | Status under R1–R4 |
|---|---|
| HP-61 (organs bound to one Transmuter) | **Narrowed.** Per-peg infrastructure is redeployed (R3), so only the organs **not** redeployed per peg need indirection. They are enumerated in §B2. The survey found 9 more bindings than HP-61 lists. |
| HP-62 PegRouter | **Kept, and it is load-bearing.** Most core bindings are one-shot or SET-ONCE, and `Cdp.setTransmuterForPeg` dies at `renounceOwnership`. Without a router, no rotation is possible after renounce. |
| HP-63 registry, dedup `keccak256(quoteDenom, pairedAsset)`, `Pending/Active/WindDown` | **Kept**, plus a terminal `Retired` state (B5). |
| HP-64(b) WindDown = exits and retirement only | **Kept.** Under R4 a WindDown Transmuter still **bears loss and earns revenue** on its remaining stake (B4). |
| HP-64(c) gated activation | **Kept** (B3). |
| HP-65 routing by asset | Kept. |
| HP-66 budgets `(vault, pairedAsset)` in the router | **Kept.** This is also the Transmuter byte offset (§A6). **Correction:** A14 says `CuratorVault` codes against the tracker "at a settable address". It is `immutable` (`CuratorVault.sol:255`). Under R3 that is fine: vaults are redeployed per peg, and they are built pointing at the router. |
| HP-67 / HP-68 / HP-69 | Kept (B5). |
| "HP-A11" for the flip row | **Stale ID.** HP-A11 is DiscoCapVoting (`CAPITAL_LOSS_SURFACE.md:151`). The new rows are **HP-A22..HP-A24** (§B7). |

## B2. Organ-by-organ decision

**Legend:**
- **R**: bind to `PegRouter` once at deploy; the router fans out or dispatches.
- **P**: redeploy per peg (R3).
- **—**: not bound.

| Organ | Binding today | Decision | Why |
|---|---|---|---|
| Cdp `transmuterForPeg` | re-settable, owner, dies at renounce; **unwired in the deploy** | **R** | The router forwards `transmute(true, …)` to the Active Transmuter. The Cdp never re-points. |
| Cdp `transmuterJunior`/`Senior` + `_lentIntoTranche` view | one-shot `initialize` | **R** | Loss fans out across all live Transmuters (B4). `trancheTotalStaked` is summed across them. **0 Cdp bytes.** |
| LiquidationEngine `transmuterAssign` | one-shot; dead in production (sink = Cdp) | **R** | The router's `assignBadDebt` accepts only the Cdp, which preserves today's revert-if-LE and the Step-8 auction suppression exactly. |
| RevenueDistributor `transmuter` | SET-ONCE | **R** | The router fans out `addRevenue`, `refillSeniorClaim`, `refillLargestFirst` and `totalOutstandingHole` (B4). |
| CapController `transmuter` | immutable; reads `cdt.balanceOf(transmuter)` | **R + one pre-mainnet redeploy** | The external ratio must net CDT held across **all** live Transmuters. That needs a router view, `cdtHeldByTransmuters()`, which is a small CapController code change. |
| TranchePotAdapter `transmuter` | immutable; `balanceOf − escrow` | **R + one redeploy** | The pot is summed across live Transmuters. |
| LiqQueue `lqTransmuter`, LqProfileRegistry `virtualSeeder`, Transmuter `liquidationConsumer` | SET-ONCE | **R (dispatch)** | Virtual bids are keyed by (Transmuter, user, asset, junior). `drawForLiquidation` dispatches to the bid's origin Transmuter. **Q5** covers a user holding legs in both. |
| PointsSystem `transmuter` | one-shot | **R** | Without it, the new Transmuter's LPs earn 0 points silently, because the awards sit in a try/catch. |
| SacrificeLedger | one-shot, `onlyTransmuter` | **P** | It must be per-instance. A shared ledger makes every new-Transmuter slash revert. G-DEC/G-ROT asserts `ledger.transmuter == T`. |
| CuratorRegistry | shared (ranking across pegs, per the task) | **Shared, 0 bytes** for ranking (§A3.4). `servedAssetDenom` is a single value: **Q6**. | |
| CuratorAllocator | immutable `pairedAsset`; the registry's sole `curatorAllocator` is one-shot | **Shared, one redeploy** | Admits any asset that has a live Transmuter in the router, with `(up, down)` read from that Transmuter. |
| RedemptionEngine | immutable `servedAsset`/`transmuter`; the registry's sole slasher is one-shot | **Shared, one redeploy** | A lender's claim names its served asset (default: the Active peg). The walk skips vaults whose `asset() ≠` the claim's asset. φ is quoted from that asset's Transmuter via the router. |
| DeploymentVaultFactory | immutable; also Cdp's SET-ONCE `canonicalVenue` oracle | **Kept as the coverage oracle.** Paired-vault creation uses a **P** factory per peg. | `canonicalVenue` is registry-based (`isListed && redemptionExposed`), so it already works across pegs. The per-peg factory is only a constructor. |
| CuratorVault, TrancheVault, LqBidderVault, `TransmuterSenioritySink` | immutable | **P** (R3) | New vaults point `drawTracker` at the router. Existing ones stay bound (R4). |
| Acquisition | one-shot | **—** | Not deployed (`acquisition_contract = 0`). Out of scope. |
| Oracle, Collateral, LtvDisco | none | **—** | Peg-agnostic. |

**Net code impact:**
- **New:** `PegRouter` + `TransmuterRegistry` (one contract if it fits).
- **One redeploy each, pre-mainnet, with small code changes:** CapController, TranchePotAdapter, CuratorAllocator, RedemptionEngine.
- **Transmuter:** a SET-ONCE `pegRouter` that is authorized wherever `cdp_contract`/`revenue_distributor` is authorized today, plus a `windDown` flag. W4 budgets are removed (a byte offset).
- **Cdp, LE, RevDist, LiqQueue, LqProfileRegistry, PointsSystem: 0 code changes.** They are bound to the router at deploy.

## B3. Activation: `Pending → Active` (HP-64c)

`register(T)` is permissionless:
- It reverts on an existing `keccak256(quoteDenom, T.pairedAsset())`.
- It runs the **conformance probe**:
  - `T.cdt() == CDT`
  - the G-DEC scale check
  - `T.config().cdp_contract == Cdp` and `revenue_distributor == router`
  - `T.pegRouter() == router`
  - `T.curatorRegistry() == registry`
  - `T.liquidationConsumer() == LiqQueue`
  - `T.sacrificeLedger().transmuter() == T`
  - `T.capController()` is router-aware

`activate(quoteDenom, T)` needs **TL + GOV + CAP**:
- It is proposed by governance through the existing 14d+2d `AccessControl` timelock.
- At execution the probe re-runs, **and** `toCdt(pairedBal(T)) ≥ MIN_ACTIVATION_INVENTORY`, a code constant (**Q7**: I propose 250,000 CDT-equivalent). Minimum LP stake counts too.

On flip, the previous Active Transmuter for that quote moves to **WindDown** in the same transaction.

## B4. The old Transmuter's senior layer and haircut claims during WindDown

Under R4, positions in the old Transmuter keep their risk and reward until the holders exit. Therefore:

| Flow | Rule |
|---|---|
| **Loss** (Cdp `_absorbBadDebt`, `handleAuctionShortfall`) | The router splits `absorbFromJunior(asset, x)` across every **Active + WindDown** Transmuter in proportion to that Transmuter's junior `total_staked[asset]`. Senior is split by `C_T = senior_staked_T[asset] + E_T[asset]`, where E_T is the global senior exposure. A second pass sends a Transmuter's residual to others that still have capacity. Only then does the residual return to the Cdp as a haircut. **Revenue uses the same key** (the GS-A1 symmetry, N10): an LP cannot take revenue from one generation and push loss to another. |
| **Revenue** (`addRevenue`) | Same key, same split. Rounding remainder goes to the largest. `_recordGsWeight` still fires because `msg.sender == revenue_distributor == router`. |
| **Recap** `refillLargestFirst` | The router serves Transmuters in descending `totalOutstandingHole` order, up to `amount`. `totalOutstandingHole()` is the sum. `refillSeniorClaim(asset)` splits pro rata by per-Transmuter outstanding for `asset`. |
| **Global senior** | Each Transmuter keeps its own GS (R4). The old GS keeps bearing E on assets that still pay it revenue. The weights decay (30 d half-life) as revenue is split away by the stake key, so old-GS exposure shrinks in step with its revenue. No migration. |
| **Blocked in WindDown** | `enterVault`, `requestTrancheUpdate` add-leg, `toggleLqBid`, public paired→CDT `transmute`, and router draws. |
| **Allowed in WindDown** | `exitVault`, `claimRefill`, `untoggleLqBid`, HP-68 debt-retiring conversions, Cdp CDT→paired redemption. |

## B5. WindDown → Retired (HP-67, HP-69)

`retire(T)` is permissionless and succeeds only when **all** of the following hold:
- **(i)** Router budget outstanding `Σ(drawn − retired)` for `T.pairedAsset()` is 0, **or** another Active/WindDown Transmuter pairs the same asset (HP-67).
- **(ii)** `trancheTotalStaked` over all assets plus GS stake is 0.
- **(iii)** `totalOutstandingHole == 0` and `seniorRefillEscrow == 0`.

A Retired Transmuter leaves the fan-out.

**HP-69 force-retire** (the asset leaves the system entirely) is **GOV + TL** and writes off the residual budget. If stake remains, force-retire is refused. Holders exit first; their exits stay open in WindDown indefinitely.

## B6. The full rotation test (the done-bar for Part B)

1. Start with Transmuter A (6-dec USDC-shaped) Active, fully wired through the router: CuratorVault, sink, LQ virtual bids.
2. Deploy Transmuter B (24-dec). Register it. Activation is refused below minimum inventory and refused with a wrong wire (both checked). Seed it. Timelocked `activate` runs, and A goes to WindDown.
3. New CuratorVault and sink are connected to B. A draw routes to B. A retire of A-asset budget is served by A (HP-65).
4. Throughout, interleave liquidations: an LQ virtual fill from **both** Transmuters, and bad debt that exceeds A's junior (the cascade crosses into B's junior, then senior/GS, then haircut on both, then `refillLargestFirst` recaps both).
5. A's LPs exit, and A's budget closes. `retire(A)` fails before that point and succeeds after it.
6. Deploy sims green.

## B7. CAPITAL_LOSS_SURFACE rows (N2): the design here, the register write before the handler

| Row | Surface | Mitigation |
|---|---|---|
| **HP-A22** | `PegRouter.activate`, the active-pointer flip | **TL + GOV + CAP**: probe plus `MIN_ACTIVATION_INVENTORY` code constant, re-checked at execution |
| **HP-A23** | Router loss/revenue fan-out key | **CAP** (structural): same key both ways. Two-sided invariant `Σ_T share_T == x`, and no Transmuter's share exceeds its capital at risk. |
| **HP-A24** | `forceRetire` / HP-69 budget write-off | **GOV + TL**; refused while stake remains |

---

# C. Questions for the owner (these block implementation)

| # | Question | My default if you just say "go" |
|---|---|---|
| **Q0** | Is there a branch with vault-side decimals work (the MembraneFinance fork, or `feat/coverage-containment-curatorvault`)? | Build from `716853f2`. |
| **Q1** | Transmuter growth from A2 (§A6.1): OK to re-baseline `check-sizes`, or must Part A wait for Part B's W4 removal offset? | Land A with a stated re-baseline; B pays it back. |
| **Q2** | DeploymentVault family: option (a), (b) or (c) (§A3.2)? | **(b)** 18-dec-only, fail-closed. |
| **Q3** | Add a **CONF** mitigation code to the register? | Yes. |
| **Q4** | Canonical unit = CDT 18-dec, with ERC-4626 surfaces in asset units (§A1)? | Yes. |
| **Q5** | LQ virtual bids when one user holds legs in both generations: dispatch per (Transmuter, user), or block `toggleLqBid` on the old Transmuter at WindDown and auto-retract? | Per-(Transmuter, user) dispatch. |
| **Q6** | `CuratorRegistry.servedAssetDenom` (slash-revenue attribution) is single-valued. Should it become per-vault (derived from `asset()`), or stay the Active peg's denom? | Per-vault, derived. |
| **Q7** | `MIN_ACTIVATION_INVENTORY` value. | 250,000 CDT-equivalent. |
| **Q8** | Scope confirmation: Part B makes four one-time pre-mainnet redeploys (CapController, TranchePotAdapter, CuratorAllocator, RedemptionEngine) and adds router authorization to the Transmuter. | Yes. |
