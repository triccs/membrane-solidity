# Disco Family-Level LTV Keying — Design Memo

**Date:** 2026-08-16 · **Repo:** membrane-solidity (branch `feat/auction-liquidation-fee-and-modes`, off master `a3189fe`)
**Scope:** A family-level keying layer for `LtvDisco` / `Collateral` so a *series* of tokens that share an economic identity (canonically **Pendle PT maturities**, e.g. `PT-sUSDe-*`) can onboard autonomously — sharing one LTV-discovery pool and one 90-day lock across every quarterly maturity, instead of each maturity restarting discovery from 40% under a fresh 90-day no-withdraw lock whose duration is the PT's entire lifetime.

**This is a memo only. No family-keying code was written.** It records the design decisions and the on-chain facts they rest on. Every mechanism here is a PROPOSAL pinned to the existing autonomous-onboarding chassis (`Collateral.sol` + `LtvDisco.sol`, Stream 1 / Phase O). Nothing here is applied. The Pendle interface facts in §4/§11 were **verified on-chain 2026-08-16** (source read from `pendle-finance/pendle-core-v2-public` + live `eth_call` on Ethereum mainnet); the one residual uncertainty is flagged **TO-VERIFY**.

---

> ## ⊘ Revision 2026-08-16 — owner Rulings C, D, E (decision record; superseded mechanisms are struck, not deleted; the findings behind them stay cited)
>
> **Ruling C (family creation via CURATION, not a deploy-pinned SY allowlist).** DFK-D2 concluded "family creation cannot be permissionless" and pinned the SY allowlist immutably at deploy. **That mechanism is superseded** — but the *trust gap it found is real and stays cited* (a genuine Pendle PT can wrap a lying SY; §2/§4/DFK-D2). The replacement: new families are created through the **Disco curation process** — a curator **proposes** the family binding (PT family ↔ SY ↔ Pendle market) as a **staked vote**, stake at risk behind the binding, everyone can vote behind it with stake, same skin-in-the-game economics as LTV discovery (slash exposure disciplines lying about which SY is genuine). Full flow and the malicious-binding bound: **new §12**. Supersedes DFK-5 and DFK-6's "deploy-pinned SY set"; amends DFK-1/DFK-4.
>
> **Ruling D (generalize to curated collateral metadata).** Family-keying is abstracted beyond PTs into a **curated metadata registry**: `(denom → typed info entries)` — family id, bound Pendle market, any adapter-specific data — where entries are curated/staked exactly as in Ruling C, and **adapters read them** instead of anything being built deeply into the protocol. PT support becomes **one adapter family** consuming metadata keys; a future exotic collateral is **new adapters + new keys, zero core changes**. Registry interface + adapter-consumption sketch: **new §13**.
>
> **Ruling E (no liquidation delay inside the onboarding window).** Autonomous assets inside the 90-day window get **no liquidation delay** (the per-position instant-mode toggle already exists on this branch — `LiquidationEngine._instantMode`). The open UX problem — adding a window asset to an existing position would strip the *whole* position's delay — and the recommended resolution: **new §14**.

---

> ## ⊘ Revision 2026-08-16 (second batch) — owner Rulings G, H + custody notes (decision record; struck text is superseded, not deleted)
>
> **Ruling G (solo-position rule ADOPTED).** Windowed (onboarding) assets live in **their own positions**; regular/seasoned assets live in theirs — a window asset may not share a position with any other collateral until it graduates. Rationale (owner, verbatim-close): *onboarding assets being riskier would put the other assets at risk, AND being buoyed by other assets bypasses their test as collateral.* This promotes §14 recommendation (i) from RECOMMENDED to **RULED** — see new **DFK-15** and the updated §14. (This is the same solo-position rule that CollateralSwap CSM-13 defers to for swap-into-window containment.)
>
> **Ruling H (the family binding rides the ONBOARDING WINDOW).** The family-binding activation flow **is** the onboarding window — a family proposal is made *during* the asset's onboarding, and the window itself **doubles as the challenge/vote period**: stake accumulates behind the binding across the window, and the binding **activates at window graduation**. There is **no separate challenge-primitive timeline** — the window IS the challenge period. Additionally: any **EXISTING** (already-listed) asset can later be voted (staked vote) **into** an existing family. This reshapes §12's propose→challenge→activate flow — see the updated §12, §9, **DFK-12** (amended) and new **DFK-16**.
>
> **Note (param custody — feeds the oracle stack; DFK-17).** The 4626 adapter clamp params (`maxYieldPerSecondWad`, `redeemDivergenceToleranceWad`) are today **caller-supplied DATA** at permissionless factory deploy. This is safe **only** because Oracle wiring is currently owner-gated. **Before ANY autonomous wiring ships**, these must become **template-fixed defaults or curated metadata entries** (the §13 registry) — a permissionless deployer choosing its own clamp is a toothless clamp. Recorded at §13 and DFK-17.
>
> **Shipped context (declared-rate ≤100%-of-yield bound).** As shipped 2026-08-16: `CuratorRegistry.declareRate` bounds `rateWad ≤ 1e18` (revert `DeclaredRateAboveOne`, `CuratorRegistry.sol:551-563`, error def `:288`) — the declared rate is a **SHARE of realized venue yield** (1e18 = 100% of incoming yield), never a freestanding rate. Noted where §13 touches curated venue/adapter economics.

## Verdict

**Feasible on the existing chassis: YES, and it does not touch the frozen core — but "trustless membership" has a hard limit that Pendle's own design imposes.** The autonomous-onboarding path already exists end-to-end (`LtvDisco._bootstrapAsset` → `Collateral.maybeOnboard`, Stream 1 / Phase O) and already contains the two primitives family-keying needs: (1) a stake-weighted LTV read that is a pure function of two per-key totals (`queryAverageLTV` = `assetTotalMbrn/assetTotalVT`, `LtvDisco.sol:1721-1736`), and (2) an on-chain **factory-provenance check** used to authenticate oracle routes (`V3PoolSelector.routeIsCanonical(v3Factory, route)`, consulted at `LtvDisco.sol:2709`). Family-keying is: (a) a `denom → familyId` indirection in front of the two stake totals so a maturity reads the *family's* pooled discovery, and (b) the same canonical-factory authentication pattern re-pointed at the **Pendle** factory to prove machinery-provenance.

**The correction the on-chain research forces:** Pendle's `createYieldContract(SY, expiry)` is **permissionless over `SY` with zero SY-authenticity validation** (`PendleYieldContractFactoryUpg`, verified). So `isPT(token) == true` proves "this is a genuine Pendle PT for *some* SY" — it does **not** prove the SY genuinely wraps sUSDe. An attacker can permissionlessly run a fake SY (one that lies in `yieldToken()`/`assetInfo()`) through the real canonical factory and obtain a token with `isPT() == true`. There is no on-chain SY registry to close this. Therefore **family membership decomposes into a trustless part (Pendle-machinery provenance, §4 step 3) plus an irreducibly non-trustless part (a pinned known-good SY allowlist, §4 step 4)**. The immutability thesis is preserved for *adding maturities* — no owner adds a maturity, a new PT self-proves against the pinned family — but the *family definition itself* (which SY addresses are "really sUSDe") must be pinned at deploy; it cannot be autonomously discovered. This is the design's central honest limit (DFK-D2).

The other number that gates safety is the **per-family LTV ceiling** (DFK-9): the global 90% hard cap leaves too little margin against observed PT clearing discounts (~7%), so each family carries a ceiling set below the global cap at family creation.

---

## 1. Problem statement (why per-denom Disco fails for PT)

Every Pendle PT maturity is a distinct ERC-20 at a distinct address, hence a distinct `bytes32 denom` (the denom *is* the token address cast to `bytes32` — `LtvDisco.sol:3124`, `address(uint160(uint256(asset)))`). Under the current per-denom model:

- Each maturity is a fresh asset. `assetTotalMbrn[denom]` / `assetTotalVT[denom]` start at zero (`LtvDisco.sol:331,349`), so `queryAverageLTV` returns 0 and `Collateral.currentMaxLTV` falls back to `temp_ltv` (`Collateral.sol:341-344`).
- Autonomous onboarding stamps `temp_ltv ≤ MAX_STARTING_LTV = 40%` (`Constants.sol:175`) and a `block.timestamp + 90 days` no-withdraw window (`Collateral.sol:198`, `ONBOARDING_WINDOW_DURATION`, `Collateral.sol:59`).
- **`currentMaxLTV` returns `temp_ltv` for the entire window** (`Collateral.sol:335-336`): the maturity is stuck at ≤40% LTV for 90 days regardless of how much Disco discovery the *underlying* already has.

A 90-day lock on a token whose useful tradable life is ~90 days (quarterly maturity) means **PT collateral never leaves discovery before it expires** — the lock IS the PT's lifetime. Per-denom discovery is structurally wrong for a token series where every member is economically the same collateral (PT-sUSDe of any maturity is a claim on the same sUSDe, differing only in duration/discount). Owner-based adds — the obvious fix — are ruled out by the immutability thesis (the autonomous path has "NO owner / governance step", `Collateral.sol:32-36`).

## 2. What we are keying on — the family

**Family** = the set of PT tokens that wrap the same underlying yield asset (canonically sUSDe). `PT-sUSDe-*` maturities differ only in `expiry()`. The obvious key — `keccak256("PENDLE_PT", PT.SY())` — is **wrong**, and the on-chain research says why: Pendle does **not** guarantee one SY per underlying. Verified on mainnet — Pendle deployed a *distinct SY per maturity* from 2024 through Feb-2026, then *began reusing one SY across successive maturities* from May-2026 (two 2026 sUSDe PTs share SY `0xbf98480425a29197e5d99d003017f63a1e595d02`; a 2024 PT used a different SY). So a family spans **a set of SY addresses over time**, not one.

**The family is defined by a pinned SY allowlist, not a derived hash:**

```
familyId          = keccak256("PENDLE_PT_FAMILY", underlyingSymbolOrId)   // e.g. "sUSDe"
knownFamilySY[familyId] = { SY_a, SY_b, ... }   // the set of SY addresses this protocol vouches for as this underlying
```

Why an allowlist and not `keccak(SY.yieldToken())`: `SY.yieldToken()` (verified to return the real sUSDe address `0x9D39…3497` for a genuine SY, and `assetInfo()` returns `(TOKEN, USDe, 18)`) is **self-reported by the SY contract** and enforced by no Pendle protocol code. Hashing it would let a fake SY that lies in `yieldToken()` mint itself into the sUSDe family. The only sound anchor is the protocol pinning *specific SY addresses* it has itself checked. New SY addresses for an existing family (Pendle rotating SY, as they did in 2026) are admitted by extending the pinned set — see DFK-D2 for how that composes with the immutability thesis.

The family is the unit of: LTV discovery (shared stake pool), the onboarding lock (served once), and the LTV ceiling (DFK-9). A maturity is a *member* that resolves all three through its family, and is admitted only if its `SY()` is in `knownFamilySY[familyId]` **and** it passes the Pendle-machinery provenance gate (§4).

## 3. Storage change — family id → aggregated stake

The design keeps **all bootstrap/oracle state per-denom** (routes, decimals, V3 pool discovery, the onboarding window, `temp_ltv`, the price oracle) — the bootstrap path genuinely needs the literal token address (`LtvDisco.sol:3119-3135`, decimals cache + V3 route discovery are per-token and cannot be shared). It pools **only the LTV-discovery stake** at the family level.

**New storage (`LtvDisco`):**

```solidity
mapping(bytes32 => bytes32) public familyOf;          // denom → familyId (0 = standalone, legacy behavior)
mapping(bytes32 => uint256) public familyTotalMbrn;    // replaces per-denom read in queryAverageLTV
mapping(bytes32 => uint256) public familyTotalVT;
mapping(bytes32 => uint256) public familyLtvSupplyFloor; // per-family, replaces assetLtvSupplyFloor read
mapping(bytes32 => uint256) public familyLtvCeiling;   // DFK-9 — per-family cap below the global 90%
```

**Resolution rule (read side).** `queryAverageLTV(denom)` resolves through the family:

```solidity
bytes32 fam = familyOf[asset];
if (fam == 0) { /* legacy per-denom path — unchanged */ }
uint256 raw   = familyTotalMbrn[fam];
uint256 totVt = familyTotalVT[fam];
uint256 floor = familyLtvSupplyFloor[fam];
// ... identical math to LtvDisco.sol:1733 ...
uint256 ltv = MembraneMath.mulRatio(raw, DECIMAL_FRACTIONAL, totVt);
uint256 ceiling = familyLtvCeiling[fam];               // DFK-9
uint256 cap = ceiling != 0 ? ceiling : MAX_LTV_HARD_CAP;
if (ltv > cap) ltv = cap;
return ltv;
```

Every maturity in the family reads the **same** `raw`/`totVt`, so the whole family shares one discovered LTV. `familyOf[denom] == 0` preserves today's exact per-denom behavior for non-family assets (back-compat, mirrors the `assetLtvSupplyFloor` default-0 convention, `LtvDisco.sol:376`).

**Write side (the load-bearing decision — see §10, DFK-D1).** Deposits/unstakes must accumulate into the *family* totals, not the denom totals. Two implementations:

- **(A) Re-key stake at the family level.** A staker deposits "to the family"; `assetTotalMbrn`/`assetTotalVT` and their ~15 mutation sites (`LtvDisco.sol:782-784, 999-1001, 1117-1119, 1462-1463, 1631-1640`, per the survey) are re-pointed at `familyTotalMbrn[fam]`. Cleanest read semantics; largest blast radius; the per-deposit key `keccak(asset, slot, user, depositId)` must fold `fam` in place of `asset`.
- **(B) Keep per-denom stake, aggregate on read.** Leave deposits per-denom; make `familyTotalMbrn[fam]` a maintained sum (increment on every per-denom mutation). Smaller diff to the deposit path, but the sum must be kept exact across slashing (`depositLossIndex`, `LtvDisco.sol:327`) and the rate-assurance hook (`lastVTRate`, `LtvDisco.sol:352`) — a reconciliation surface.

**Recommendation: (A).** The family is the real economic pool — a staker backing PT-sUSDe means "I vouch for sUSDe-PT risk," not for one maturity. Re-keying makes stake *fungible across maturities* natively (a stake placed while only DEC exists automatically backs MAR when it lists), which is the entire point; (B) reintroduces a per-denom↔family sum that the slashing index makes fragile.

## 4. Trustless family membership — provenance, not permission

A new PT must **prove** it belongs to the family. The repo already ships the exact pattern for the trustless half: `V3PoolSelector.routeIsCanonical(v3Factory, route)` (`LtvDisco.sol:2709`) rejects any oracle pool not minted by the canonical Uniswap V3 factory. We re-use that shape against the **Pendle** factory. The verified Pendle interfaces (from `IPPrincipalToken.sol` + `PendleYieldContractFactoryUpg.sol`, live-checked on mainnet):

```solidity
interface IPendlePrincipalToken {         // selectors verified with `cast sig`
    function SY() external view returns (address);       // 0xafd27bf5
    function factory() external view returns (address);  // 0xc45a0155 — immutable, = deploying factory
    function expiry() external view returns (uint256);   // 0xe184c9be
    function isExpired() external view returns (bool);
}
interface IPendleYieldContractFactory {
    function isPT(address) external view returns (bool);
    function getPT(address sy, uint256 expiry) external view returns (address);  // SY,expiry → PT
}
```

**Check (family join), executed inside a permissionless `joinFamily(bytes32 denom, bytes32 familyId)`:**

1. Decode `token = address(uint160(uint256(denom)))` (same cast as `LtvDisco.sol:3124`).
2. `sy = IPendlePrincipalToken(token).SY(); fac = IPendlePrincipalToken(token).factory();`
3. **Trustless machinery-provenance gate:** `require(canonicalPendleFactory[fac])` — an **allowlist** of every historical canonical factory (verified: factory addresses are NOT stable — sUSDe PTs from 2024 report `yieldContractFactoryV3 = 0xdF36…9122`, 2026 PTs report `V6 = 0x3E6E…4637`; a single hardcoded factory would reject older/newer maturities). Then `require(IPendleYieldContractFactory(fac).isPT(token))`. Equivalently `getPT(sy, expiry) == token`; both are true only if `token` was genuinely CREATE2-deployed by `fac`. **This half is cryptographically sound** — verified live: `isPT(0x5a19fa…bbb) == true` and `getPT(0xbf98…5d02, 0x6a7d0900) == 0x5a19fa…bbb`.
4. **Non-trustless family-identity gate (the trust anchor):** `require(knownFamilySY[familyId][sy])` — the pinned SY allowlist from §2. **This is the step that cannot be made trustless**, because Pendle's factory is permissionless over SY (a real Pendle PT can wrap a fake SY). Optional defence-in-depth: read `IStandardizedYield(sy).yieldToken()` and require it equals the family's expected underlying — useful but self-reported, so it *supplements*, never *replaces*, the allowlist.
5. `familyOf[denom] = familyId`. The family must already exist (created at deploy, §9) — a *new family* is never created by a permissionless join, precisely because family creation requires the non-trustless SY pinning + the DFK-9 ceiling, neither of which a caller can supply trustlessly.

The `canonicalPendleFactory` allowlist is **code-immutable, deploy-time** (same status as `v3Factory`, `LtvDisco.sol:2709`) — it authenticates *machinery* and is safe to hardcode. **⊘ AMENDED (Ruling C):** the `knownFamilySY` set is **no longer** deploy-time — it is the **curated staked binding** of §12/§13 (proposed + bonded, not a governance knob and not a deploy arg). Adding a maturity is permissionless; *defining or extending* what a family is now goes through curation stake (§12), not a redeploy.

> **TO-VERIFY (one residual item):** the research read the public interfaces and found **no** on-chain SY-registry / `isValidSY()` in `IPCommonSYFactory.sol` (only `deploySY`/`deployUpgradableSY`), but could not run an authenticated whole-repo code search to rule out an SY registry elsewhere. If such a registry exists, step 4 could be partially strengthened; the design does **not** depend on it existing (the allowlist stands regardless). Everything else in §4 is verified, not assumed.

## 5. Lock inheritance — the family serves the 90 days once

**Rule (DFK-7):** the 90-day no-withdraw window is a property of the **family's discovery maturity**, not the token. A maturity joining a family whose discovery is already established inherits the family's remaining window — which, for an established family, is **zero**.

Concretely, `Collateral.currentMaxLTV` gates on the window *before* consulting Disco (`Collateral.sol:335-336`), so lock inheritance requires the window itself to be family-derived. Proposed `maybeOnboard` change for a family member:

```
familyWindowEnd = familyDiscoveryStart[fam] + ONBOARDING_WINDOW_DURATION   // set when the family's FIRST member onboarded
onboarding_window_end = min(block.timestamp + 90 days, familyWindowEnd)
```

- **First maturity of a new family:** `familyWindowEnd == block.timestamp + 90 days` → full lock (discovery genuinely starts now).
- **Nth maturity, family > 90 days old:** `familyWindowEnd` is in the past → `onboarding_window_end` collapses to "already ended" → the maturity is out-of-window on day one and `currentMaxLTV` immediately returns the **family's discovered LTV** (capped by DFK-9), skipping the 40%/90-day purgatory entirely.
- **Nth maturity, family still mid-discovery:** inherits the *remaining* window — shortened, not reset.

This is the payoff: an established `PT-sUSDe` family onboards each new quarterly maturity at the family's real, discovered LTV from block one.

**Abuse case & why the two-part gate closes it.** The attack is: mint a token, call it a "maturity" of an established family, and inherit its high LTV to over-borrow against worthless collateral. Two attacker tiers, closed by the two halves of §4:

- *Totally fake token (not a Pendle PT at all).* Closed by the **trustless** gate (§4 step 3): `isPT(token)` is false, `familyOf` never gets set, it falls back to the standalone 40%/90-day path.
- *Real Pendle PT wrapping a fake SY.* This is the subtle one the research surfaced — `createYieldContract` is permissionless, so an attacker **can** get `isPT() == true` for a PT over an SY that lies about being sUSDe. The trustless gate does **not** stop this. It is closed only by the **non-trustless** gate (§4 step 4): the attacker's fake SY is not in `knownFamilySY[familyId]`, so the join reverts. 

The security reduction is therefore precise and honest: **lock inheritance (and high-LTV inheritance) is safe iff the pinned SY allowlist is correct** — the Pendle factory provenance is necessary but *not sufficient*. This is why the SY allowlist is code-immutable and deploy-pinned (§4), and why creating a *new* family can never be permissionless (§4 step 5): a permissionless family-creator could pin its own malicious SY and self-authorize. The whole trust of the feature concentrates in one auditable deploy-time list.

## 6. Voted-LTV margin guard — per-family ceiling below the global cap

**The problem, in the actual code.** `max_LTV` (the liquidation/insolvency threshold — `CdpInternal.insolvent`, `CdpInternal.sol:329-335`, position is bad-debt when `debt/collateralValue > max_LTV`) equals `queryAverageLTV`, capped at `MAX_LTV_HARD_CAP = 90%` (`Constants.sol:23`). Borrowing is allowed only up to `max_borrow_LTV = max_LTV − BORROW_LTV_GAP`, `BORROW_LTV_GAP = 3pp` (`Constants.sol:30`, applied at `Cdp.sol:1263-1264`). So at the global cap: liquidation at 90% LTV, borrow-max at 87%, a **3pp** borrow→liquidation cushion, and a **10pp** liquidation→bad-debt price cushion.

PT collateral is liquidated by selling the PT, and **observed PT clearing discounts reach ~7%** (owner's Morpho backtest). A 90% cap for PT is under-margined: the discount can consume most of the liquidation→bad-debt cushion before the auction clears.

> **TO-VERIFY / reconcile (the "×1.04 → 6.4% margin" framing):** the design brief frames liquidation threshold as `maxLTV × 1.04` with a resulting 6.4% margin at the cap. The shipped code uses an **additive** `BORROW_LTV_GAP = 3pp`, not a multiplicative 1.04, and `insolvent()` triggers at `max_LTV` directly (no ×1.04). The *conclusion is unchanged* (90% is too high for 7%-discount collateral), but the specific "6.4%" number is from the owner's earlier mental model and does not match `Constants.sol` as written. Reconcile which framing governs before pinning the ceiling value.

> **⊘ MECHANISM UPDATED 2026-08-16 (Rulings C & H; DFK-D3).** "Set at family creation... immutable thereafter" stands and is CORRECT — but read "family creation" as the **curated staked binding at activation** (§12), NOT a deploy constant. The ceiling is a **proposal parameter the curator bonds behind** (`keccak256("family.ltvCeiling")`), contested during the onboarding/challenge window, then frozen at activation. Launch families are baked at deploy (frozen before renounce); every post-launch family gets its ceiling from the binding vote. There is no owner/governance write path and no live-oracle derivation. See DFK-D3 (§10) and §12.

**Proposal (DFK-9): per-family LTV ceiling.** `familyLtvCeiling[fam]`, set **at family creation** from backtest-style evidence (the family's worst observed clearing discount + a safety band), and **immutable thereafter** (immutability thesis — it is a property discovered at listing, not a governance dial). It composes with the existing cap logic by tightening it: in `queryAverageLTV` the cap becomes `min(familyLtvCeiling[fam], MAX_LTV_HARD_CAP)` (§3 read snippet). Because it caps `max_LTV`, both downstream LTVs inherit it for free — `max_borrow_LTV = ceiling − 3pp`, and the liquidation threshold = `ceiling`. Example: a family with a 7% observed discount takes `familyLtvCeiling = 80%` → liquidation at 80%, borrow at 77%, and the liquidation→bad-debt price cushion widens from 10pp to 20pp, comfortably covering a 7% clearing discount plus auction slippage.

The ceiling is a **maximum**, not a floor: real-time Disco discovery still moves `max_LTV` *below* it via stake, exactly as today. DFK-9 only guarantees discovery can never push a PT family above a listing-time safety line that the global 90% cap sets too loosely.

## 7. Maturity lifecycle — how family stake rolls at expiry

A PT reaching `expiry()` becomes redeemable 1:1 for underlying and stops trading as discounted collateral (auto-redeem to underlying is a **separate module**, out of scope here). The Disco question is narrow: what happens to the family stake and the expiring member's denom state?

**Rule (DFK-11): stake stays with the family; the member's denom is retired from reads.**

- **Family stake is untouched.** Because stake is keyed by `familyId` (§3, option A), an expiring maturity holds **no denom-local stake to unwind** — `familyTotalMbrn/VT` belong to the family and continue backing the surviving/future maturities. Nothing is slashed, nothing is withdrawn, no rate-assurance event fires (`_assertRateNonDecreasing` is undisturbed because the family totals do not move). This is the structural advantage of family-keying: a maturity rolling off is a non-event for the discovery pool.
- **The expired denom is retired from collateral reads.** `Collateral` should stop returning a live `max_LTV` for an expired PT so no *new* borrow uses it as collateral. Cleanest hook: `currentMaxLTV(denom)` returns 0 (→ CDP treats as unusable) once `IPendlePrincipalToken(token).isExpired()` is true (selector verified — `isExpired()` exists on `IPPrincipalToken`). Existing positions holding the expired PT are handled by the auto-redeem module (out of scope) — Disco does not need to force-unwind them.
- **The family persists across the gap.** A family with no *currently-live* maturity (all expired, next not yet listed) keeps its `familyTotalMbrn/VT`, `familyLtvCeiling`, and `familyOf` history, so the next quarterly listing (§5) inherits an established, still-funded discovery with zero re-bootstrap. Stakers are never forced to migrate stake every quarter — which, under per-denom keying, they would be.

**Open detail (DFK-OQ-3):** whether stakers may unstake from a family whose last live maturity has expired and whose next has not listed. Leaning yes (no lock is active), but this interacts with the DFK-7 window if unstaking drains the pool below `familyLtvSupplyFloor` right as a new maturity inherits — the new maturity would then see `queryAverageLTV == 0` and correctly fall back to `temp_ltv` + a fresh window. That fallback is *safe* (it just means discovery genuinely lapsed), so no special handling is required; document it as expected.

---

## 8. Settled/proposed decisions (stable IDs — cite as DFK-N, never renumber)

All entries are PROPOSALS pending owner ratification unless marked RULED.

| ID | Decision | Rationale |
|---|---|---|
| DFK-1 | **Family = a set of SY addresses for one underlying**, not a derived hash. `familyId = keccak256("PENDLE_PT_FAMILY", underlyingId)`; the SY set is `knownFamilySY[familyId]`. **AMENDED 2026-08-16 (Ruling C):** the set is no longer *deploy-pinned* — it is established (and extended) by a **curated staked binding** (§12), not a deploy arg. The rest stands. | VERIFIED: Pendle does not guarantee one SY per underlying (per-maturity SY pre-2026, reused SY from 2026); and `SY.yieldToken()` is self-reported, so it cannot be the trust anchor — which is *why* curation stake, not a derived hash, anchors the trust. |
| DFK-2 | **Per-denom bootstrap state stays per-denom** (routes, decimals, oracle, window, `temp_ltv`). Only LTV-discovery stake pools at the family level. | Bootstrap needs the literal token address (V3 discovery, decimals — `LtvDisco.sol:3119-3135`); it cannot be shared. |
| DFK-3 | **`familyOf[denom] == 0` ⇒ legacy per-denom behavior**, unchanged. | Back-compat; mirrors the `assetLtvSupplyFloor` default-0 convention (`LtvDisco.sol:376`). |
| DFK-4 | **Membership = trustless machinery-provenance (`isPT` + factory allowlist) AND a curated SY binding.** Adding a *maturity* is permissionless; the *family definition* is **curated (staked), not deploy-pinned**. **AMENDED 2026-08-16 (Ruling C):** "non-trustless SY allowlist" → "curated staked SY binding (§12)". | VERIFIED: `createYieldContract` is permissionless over SY, so `isPT` proves Pendle-machinery but not sUSDe-identity; the SY binding is the irreducible trust anchor — now supplied by staked curation instead of a deploy arg. |
| DFK-5 | ~~**Creating a new family is NOT permissionless.** Families are created at deploy (or by a redeploy) with their SY allowlist + DFK-9 ceiling.~~ **SUPERSEDED 2026-08-16 (Ruling C):** family creation is **permissionless-but-staked** via the Disco curation flow (§12, DFK-12) — a curator proposes the binding with stake + bond, a challenge/vote window runs, then the binding activates. It is not owner-gated *and* not free: the stake-at-risk is what replaces the deploy-time human judgment. | The DFK-4 attack (a creator pinning its own malicious SY) is now bounded by **slash exposure + the onboarding containment** (borrow ≤ Transmuter tranche stake during window), not by forbidding creation — see §12. |
| DFK-6 | ~~**`canonicalPendleFactory` allowlist and `knownFamilySY` sets are code-immutable, deploy-time**, like `v3Factory`.~~ **AMENDED 2026-08-16 (Ruling C/D):** the `canonicalPendleFactory` allowlist stays code-immutable/deploy-time (it authenticates *machinery*, the trustless half — same status as `v3Factory`). The **SY binding** moves out of deploy-time into the **curated metadata registry** (§13) as staked entries. | Factory provenance is cryptographic and safe to hardcode; SY *identity* is a judgment call, so it belongs to staked curation, not a deploy constant. Factory addresses are still not stable over Pendle history (V3…V6), so the factory allowlist is a set, not a scalar. |
| DFK-7 | **Lock is a family property; new maturities inherit the remaining window** (`min(now+90d, familyWindowEnd)`). Established family ⇒ zero lock. | The 90-day discovery has already been served by the family; re-serving it per maturity makes PT collateral unusable within its lifetime. |
| DFK-9 | **Per-family LTV ceiling set at creation, immutable, below the global 90% cap.** Composes as `min(familyLtvCeiling, MAX_LTV_HARD_CAP)` inside `queryAverageLTV`. | 90% under-margins PT collateral whose clearing discount reaches ~7%; caps both `max_LTV` and `max_borrow_LTV` for free. |
| DFK-11 | **At expiry: family stake is untouched; the expired denom returns `max_LTV = 0` from reads.** The family persists across the inter-maturity gap. | Family-keyed stake means a roll-off is a non-event for discovery; retiring the denom blocks new borrows without force-unwinding. |
| DFK-12 | **RULED (Ruling C): a new family is created by a curated staked binding, not a deploy pin.** Flow: *propose (stake + bond)* → *challenge/vote period* → *binding activates* → maturities flow in trustlessly under the §4 machinery checks. Stake behind the binding is slashable; everyone votes with stake, same economics as LTV discovery. **AMENDED (Ruling H, DFK-16): the challenge/vote period IS the onboarding window** — proposed during onboarding, contested across that window, activated at graduation; no separate challenge timer. Detail + malicious-binding bound: §12. | The SY trust gap (DFK-D2) is real and irreducible, but it can be *priced* (stake-at-risk) instead of *pinned* (deploy arg) — curation moves the human judgment on-chain and disciplines it with slash exposure. Riding the onboarding window makes the adversarial clock and the discovery clock the same 90 days. |
| DFK-13 | **RULED (Ruling D): family-keying generalizes to a curated collateral-metadata registry** `(denom → typed entries)` — `familyId`, bound Pendle market, adapter-specific data — curated/staked per DFK-12. **Adapters read the registry**; PT support is one adapter family; new exotic collateral = new adapters + new keys, **zero core changes**. Interface + adapter-consumption sketch: §13. | Keeps PT/Pendle specifics out of the frozen core; the protocol learns new collateral types by adding an adapter + metadata keys, not by editing `Cdp`/`Collateral`/`LtvDisco`. |
| DFK-14 | **RULED (Ruling E): assets inside the 90-day onboarding window get NO liquidation delay.** Reuses the per-position instant-mode already on this branch (`LiquidationEngine._instantMode`, `LiquidationEngine.sol:458`). To avoid a window asset stripping a whole mixed position's delay (verified harm case), **window assets are SOLO-POSITION-ONLY until seasoned** (now RULED separately under Ruling G — **DFK-15**, §14). At graduation the stamped `max_threshold_to_delay = 95e16` (`Collateral.sol:208`) should drop to the standard 4e16. | Delay eligibility must be a clean single-asset property, matching the borrow-cap containment; the value-weighted position-wide `avgMaxThresholdToDelay` scalar (`Cdp.sol:3831-3839`) otherwise blends a window asset into seasoned collateral. |
| DFK-15 | **RULED (Ruling G): SOLO-POSITION rule — windowed assets live in their own positions, regular assets in theirs.** A window asset may not share a position with any other collateral until it graduates. Promotes §14 recommendation (i) from RECOMMENDED to RULED. CollateralSwap CSM-13 defers to this rule for swap-into-window containment (mixed-position swap-in reverts; whole-position conversion is a fresh window position). | Owner, verbatim-close: onboarding assets being riskier would put the other assets at risk, AND being buoyed by other assets bypasses their test as collateral. (Also gives DFK-14's instant-mode a clean single-asset carrier and matches the `requireBorrowAllowed` tranche-cap containment.) |
| DFK-16 | **RULED (Ruling H): the family binding rides the ONBOARDING WINDOW.** A binding is proposed *during* the asset's onboarding; the window doubles as the challenge/vote period (stake accumulates behind the binding across it); the binding **activates at window graduation**. **No separate challenge-primitive timeline** — the window IS the challenge period. Additionally, any **existing** listed asset can later be voted (staked) into an existing family. Reshapes §12; amends DFK-12. | Reuses time already elapsing (the 90-day discovery window) as the adversarial period instead of bolting on a second timer; the same skin-in-the-game stake that discovers LTV also adjudicates the SY-identity claim, within one window. |
| DFK-17 | **NOTE (owner, 2026-08-16): 4626 adapter clamp params must not stay caller-supplied before autonomous wiring.** `maxYieldPerSecondWad` / `redeemDivergenceToleranceWad` are today caller-supplied DATA at permissionless factory deploy — safe ONLY because Oracle wiring is owner-gated. Before any autonomous wiring ships they must become template-fixed defaults or curated metadata entries (§13 registry). | A permissionless deployer choosing its own clamp is a toothless clamp; the clamp only has teeth if its bounds are curated/fixed, not self-selected. Feeds the oracle stack — see §13. |

## 9. Family creation — where the ceiling and window come from

> **⊘ AMENDED 2026-08-16 (Rulings C & H).** "Created at deploy" is superseded by the **curated staked binding** in §12 — a family is created permissionlessly-but-staked (propose + bond → challenge/vote → activate), not baked as a deploy arg. **Ruling H (DFK-16):** the challenge/vote period **is the onboarding window** (proposed during onboarding, contested across it, activated at graduation — no separate challenge timer), and any existing listed asset can later be voted into a family. The *fields* below still describe what a family record holds; read "deploy-pinned" as "fixed by the curation binding at activation (window graduation)" throughout this section. The DFK-9 ceiling (below) is now a **proposal parameter the curator bonds behind**, not a deploy constant — see §12 and DFK-D3.

A family record's fields (established at binding activation, §12):

- `knownFamilySY[familyId]` — the SY allowlist (§2 / DFK-1), the trust anchor.
- `canonicalPendleFactory` — the shared factory allowlist (DFK-6).
- `familyLtvCeiling[familyId] = <backtest-derived value>` (DFK-9) — **the one value that requires evidence**, and a genuine judgment call (see §10, DFK-D3). Candidate sources, in preference order: (a) a per-underlying constant baked at deploy for the launch set (immutable, no discretion); (b) derived on-chain from the PT's own discount at listing (`1 − PT_price/underlying_price` via the bootstrapped oracle) plus a fixed safety band. (a) is more conservative and fully trustless; (b) adapts but imports an oracle read into a safety parameter.
- `familyLtvSupplyFloor[familyId]` — seeded from the same dust-protection rationale as `assetLtvSupplyFloor` (`LtvDisco.sol:372-378`) so a 1-wei family stake cannot peg the family LTV to its ceiling.

The discovery-window anchor is set on the **first member's** onboarding, not at family creation: `familyDiscoveryStart[familyId] = block.timestamp` is stamped the first time a maturity of that family passes `joinFamily` + bootstrap (an empty pre-created family has no discovery clock running). Every subsequent maturity inherits from that anchor per DFK-7 (§5).

## 10. The three hardest design decisions

**DFK-D1 — Re-key stake by family (A) vs. read-time aggregation (B).** *Recommendation: (A), re-key.* The family is the true stake pool; re-keying makes a stake placed under one maturity automatically back every sibling — the mechanism the whole design exists to produce. (B)'s per-denom→family running sum has to stay exact across the `depositLossIndex` slashing path (`LtvDisco.sol:327`) and the `_assertRateNonDecreasing` rate hook, which is precisely where a maintained-sum invariant is most fragile. The cost of (A) is real — ~15 mutation sites (`LtvDisco.sol:782-784, 999-1001, 1117-1119, 1462-1463, 1631-1640`) plus the per-deposit key derivation (fold `familyId` where `asset` is used today) must be migrated and re-verified — but it is a mechanical, one-time migration against a well-bounded set, and it yields the simpler steady-state invariant. **This is the highest-blast-radius decision; it needs the full formal stack (Quint model of family stake conservation + invariant fuzz) before code.**

**DFK-D2 — Membership cannot be fully trustless; the SY binding is the irreducible trust anchor.** ~~*Recommendation: accept the two-part gate ... and pin the SY allowlist immutably at deploy for the launch family set.*~~ **SUPERSEDED IN MECHANISM 2026-08-16 (Ruling C) — the FINDING stands, the FIX changes.** The finding is unchanged and still the load-bearing fact: `PendleYieldContractFactoryUpg.createYieldContract` is **permissionless over SY with no authenticity check**, so `isPT(token) == true` provably means "genuine Pendle PT for *some* SY" but *not* "genuine sUSDe" — a real Pendle PT can wrap a lying SY, and there is no on-chain SY registry to close this. So membership *decomposes* exactly as stated: a trustless machinery half (`isPT` + factory allowlist) plus an irreducibly non-trustless family-identity half (which SY is genuinely sUSDe). **What changes is how the non-trustless half is supplied.** The superseded recommendation pinned it at deploy (owner judgment, immutable list, redeploy for any new underlying). Ruling C instead **prices** that judgment: the SY binding is proposed as a **staked curation vote** (§12), stake-at-risk behind the claim, slashed if the binding proves fraudulent — the same skin-in-the-game economics as LTV discovery. This *keeps* DFK-D2's honest limit (defining the family is not trustless) while removing its two costs: (a) no owner deploy-time judgment is required, and (b) a genuinely new PT underlying no longer needs a redeploy — a curator can bond a new family on-chain. The residual trust is not eliminated (impossible, per the finding); it is **relocated from an immutable deploy list to a slashable stake**, which is the strongest on-chain substitute for the missing SY registry. See §12 for the propose→challenge→activate flow and the precise bound on what a malicious binding can steal.

**DFK-D3 — How the per-family LTV ceiling is set (DFK-9).** ~~*Recommendation: a deploy-time immutable per-underlying table for the launch set (option (a) in §9), not an on-chain-derived value ... an underlying absent from the table gets the most conservative ceiling until evidence justifies more.*~~ **SUPERSEDED IN MECHANISM 2026-08-16 (Rulings C & H; owner ruling "it's all autonomous") — the SAFETY THESIS stands, the UPDATE PATH changes.** The load-bearing safety argument is unchanged: a ceiling that protects against liquidation-discount tail risk must NOT depend on a live oracle read (option (b) imports oracle-manipulation surface into the one parameter whose job is to be conservative), so a ceiling is a value *discovered at listing*, not a governance dial. What changes is **who supplies it and when.** The superseded text implied an owner/governance-maintained table with a post-deploy "admit new underlyings" gap that was left to an unnamed (implicitly owner) update path — an "owner-gated for now" resting state the ruling forbids. Corrected design of record:

- **Launch families:** the ceiling is **baked at deploy**, immutable — genesis basket, frozen before renounce (shape 1).
- **New families post-launch:** the ceiling is **set at family creation through the curated staked binding vote** (§12, DFK-12), NOT by any owner/governance write and NOT by a live oracle read. **The binding proposal carries its DFK-9 ceiling as a bonded parameter** (`keccak256("family.ltvCeiling")` in the propose payload, §10 / the propose ABI at `LtvDisco`), so a curator stakes-and-bonds behind the whole package — SY allowlist + ceiling together — and the challenge/vote window (= the onboarding window, Ruling H) can contest the number before it activates. A too-loose ceiling is slash-exposed exactly like a fraudulent SY binding. This closes the old "brand-new underlying has no trustless ceiling source" tension: the trustless source is **slashable stake**, the same substitute Ruling C uses for the missing SY registry (shape 3). There is no owner/governance table to maintain and no "conservative interim default until an admin updates it" — the ceiling is fixed by the binding at activation and immutable thereafter.

(Consistent with §9 line "the DFK-9 ceiling is now a proposal parameter the curator bonds behind, not a deploy constant" and the DFK-5 supersede.)

## 11. External-interface verification status

The repo has **zero** Pendle references today (grep clean across `contracts/`, `docs/`, `specs/`). The following were **verified on-chain 2026-08-16** (source read from `pendle-finance/pendle-core-v2-public` `main`, plus live `eth_call` on Ethereum mainnet) — they are no longer assumptions:

| Ref | Status | Fact |
|---|---|---|
| DFK-ext-1 | **VERIFIED** | `PT.SY() → address` (selector `0xafd27bf5`), `PT.YT()`, `PT.factory() → address` (`0xc45a0155`, immutable = deploying factory), `PT.expiry() → uint256` (`0xe184c9be`), `PT.isExpired() → bool`. All on `IPPrincipalToken`. |
| DFK-ext-2 | **VERIFIED (and it changed the design)** | SY is **not** guaranteed one-per-underlying: per-maturity SY pre-2026, reused SY from May-2026. Family key is a pinned SY *allowlist* (§2 / DFK-1), not `keccak(SY)`. |
| DFK-ext-3 | **VERIFIED** | `expiry()` / `isExpired()` as above; used for the lock window (§5) and expiry retirement (§7). |
| DFK-ext-4 | **VERIFIED** | `PendleYieldContractFactoryUpg` exposes `isPT(address) → bool`, `getPT(SY, expiry) → PT`, `getYT(...)`. `createYieldContract(SY, expiry)` is **permissionless with no SY-authenticity check** — the finding that forces the SY allowlist (DFK-D2). Factory addresses are **not stable** (V3 `0xdF36…9122`, V6 `0x3E6E…4637`) → factory allowlist (DFK-6). |
| DFK-ext-5 | **VERIFIED** | `PT.factory()` exists and is immutable; used as the machinery-provenance cross-check (§4 step 3). |
| DFK-ext-6 | **TO-VERIFY (residual)** | Whether any SY registry / `isValidSY()` exists elsewhere in the Pendle repo (not found in the read interfaces; an authenticated whole-repo code search was not possible). The design does **not** depend on it — the SY allowlist stands regardless. |

---

## 12. Family creation by curated staked binding (Ruling C — supersedes DFK-5 / DFK-D2's fix)

**The problem Ruling C solves.** DFK-D2 proved the SY-identity half of membership is *irreducibly non-trustless* (a real Pendle PT can wrap a lying SY; DFK-ext-4). The superseded fix pinned the SY set at deploy — safe, but it required owner judgment and forced a redeploy for every genuinely new underlying. Ruling C keeps the *decomposition* (trustless machinery gate + non-trustless identity anchor) and replaces the *anchor's supply* with **staked curation**: the identity claim "this SY genuinely wraps sUSDe" is asserted by a curator who **stakes behind it and can be slashed if it is a lie** — exactly the LtvDisco skin-in-the-game economics already used to discover LTV.

**The existing curation machinery it reuses.** LtvDisco already runs stake-weighted discovery: `submitDeposit(asset, slot, amount, …)` (`LtvDisco.sol:674`) stakes MBRN, mints VT, and records a per-slot backing deposit; the LTV read is a pure ratio `assetTotalMbrn/assetTotalVT` (`queryAverageLTV`, `LtvDisco.sol:1721-1736`); and stake is **slashed pro-rata via `depositLossIndex`** (`LtvDisco.sol:1622-1624`) when — and only when — the wired `Auction` contract sells that pool's MBRN to cover a bad-debt shortfall for the asset (gated `NotAuction()`, `LtvDisco.sol:1585`). A fraudulent family binding is exactly the event that produces such a shortfall: positions borrow against the fake-SY PT, it proves worthless, they liquidate into bad debt, the auction sells the binding's stake. So the *slash trigger already exists* and lands on the right stake — no new slashing primitive is required, only that the family binding's stake be the pool the auction draws from for that family's assets.

**⊘ AMENDED 2026-08-16 (Ruling H): the binding rides the onboarding window — no separate challenge primitive.** An earlier draft of this section assumed the flow needed a *new* standalone `challenge`/vote-window primitive (a repo-wide search found none — zero `challenge`/`Challenge` matches in `contracts/*.sol`; the closest shapes are (a) **route voting** `proposeRoute`/`voteRoute`/`unvoteRoute` `LtvDisco.sol:2470/2500/2520`, permissionless + stake-weighted but **immediate**, and (b) the **unstake request→wait→complete** window `LtvDisco.sol:873`→`958`, a real time gate but for withdrawal). **Ruling H removes that need:** the challenge/vote period **is the asset's own onboarding window** — the 90-day discovery clock that is already running. The binding is *proposed during onboarding*, stake accumulates behind it *across that same window*, and it *activates at window graduation*. So the only genuinely new machinery is the propose/activate bookkeeping and the stake-weighted endorsement tally — the **timer is reused**, not rebuilt, and there is no second adversarial clock to reconcile against the discovery clock.

**Proposed flow — `proposeFamilyBinding` (during onboarding) → window doubles as challenge/vote → activate at graduation:**

1. **Propose (stake + bond), during onboarding.** A curator calls `proposeFamilyBinding(familyId, sy, pendleMarket, familyLtvCeiling)` *while the asset is inside its onboarding window* and posts (i) a **refundable bond** (anti-spam, forfeited only if the proposal is successfully challenged as provably wrong — e.g. `isPT`/factory provenance fails, or `market.readTokens().PT` disagrees) and (ii) **backing stake** into the family's LtvDisco pool (the same VT-minting `submitDeposit` shape, now keyed by `familyId`, per DFK-D1 option A). The machinery half is checked *at propose time* as a fail-fast: `require(canonicalPendleFactory[PT.factory()])` + `require(isPT(sy-derived PT))` (the §4 step-3 trustless gate) so an obviously-fake binding can't even be proposed.
2. **The onboarding window IS the challenge/vote period (Ruling H).** No fixed extra window opens — the binding contest runs across the *existing* onboarding window (the same 90-day discovery clock, §5 / `familyDiscoveryStart`). During it: anyone may **vote behind the binding with stake** (adding to the pool, endorsing the SY-identity claim and thereby taking slash exposure), and anyone may **challenge** — a challenge that shows a machinery-provenance failure is objective and refunds the challenger from the proposer's bond; a challenge on *identity* grounds ("that SY does not really wrap sUSDe") is adjudicated the only way it can be — by stake, i.e. counter-staking against activation. Net endorsement stake must clear a floor (mirror `assetLtvSupplyFloor`, `LtvDisco.sol:372-378`) for the binding to pass.
3. **Activate at window graduation.** When the onboarding window ends, if net endorsement clears the floor and no objective challenge succeeded, the binding activates (writes `knownFamilySY[familyId] += sy`, the bound market, and `familyLtvCeiling[familyId]`, DFK-9). From then on **maturities flow in trustlessly**: each new PT self-proves through the *unchanged* §4 `joinFamily` machinery gate (`isPT` + factory + `SY() ∈ knownFamilySY[familyId]`).
4. **Existing assets can be voted in later (Ruling H).** Family membership is not only established at onboarding: any **already-listed** asset can subsequently be voted (staked vote) **into** an existing family — same stake-weighted endorsement + slash exposure, applied to a seasoned denom rather than a fresh one. Extending an existing family with a rotated SY (Pendle's 2026 reuse, DFK-ext-2) is this same later-vote path.

**What a malicious binding can steal, and the exact bound.** Suppose an attacker successfully activates a binding for a fake SY (out-staking honest challengers). The damage is **not** unbounded, because it composes with the existing onboarding containment:

- **During the family's onboarding window**, borrow against the new asset is capped by `Collateral.requireBorrowAllowed(asset, …, lentIntoTranche)` (`Collateral.sol:405-421`, reverts `BorrowExceedsTrancheCap`), where `lentIntoTranche = trancheTotalStaked(asset)` read from the **Transmuter** via `Cdp._lentIntoTranche` (`Cdp.sol:1104-1121` → `Transmuter.sol:904`). So **total borrow against the fake collateral ≤ the Transmuter tranche stake for it during the window** — the system cannot lose more to it than tranche capital already standing behind it. *(Note: this tranche stake is a distinct pool from the LtvDisco curation/vote stake in step 1 — the containment is Transmuter-side, the slash is LtvDisco-side; both bound the attacker, on different pools.)*
- **The attacker's own curation stake is slashed** when that bad debt is auctioned (`depositLossIndex`, `LtvDisco.sol:1622-1624`) — they pay for the lie pro-rata with every other endorser of the binding.
- **The DFK-9 per-family LTV ceiling** (a proposal parameter the curator bonds behind) caps how much can be borrowed per unit of the fake collateral even after the window.

So the theft bound is: **≤ (Transmuter tranche stake during the window) of protocol loss, against which the binding's own slashable curation stake is forfeited.** The attack is capital-inefficient by construction — an attacker must out-stake honest curators *and* stand tranche capital *and* eats the slash — which is precisely the LTV-discovery economics Ruling C wanted (lying about which SY is genuine costs you your stake). This is the honest, priced version of DFK-D2's limit: membership identity stays non-trustless, but the trust is now *collateralized* rather than *assumed*.

## 13. Curated collateral-metadata registry (Ruling D — generalizes §12 beyond PTs)

**Ruling D abstracts family-keying into a general facility.** PT/Pendle specifics should not live in the frozen core (`Cdp`/`Collateral`/`LtvDisco`). Instead, a **curated metadata registry** holds typed, staked entries per denom, and **adapters** read them. PT support becomes *one adapter family*; a future exotic collateral is *new adapters + new keys, zero core changes*.

**Registry shape (`CuratedCollateralMetadata`):**

```solidity
// A typed entry is (denom, key) -> bytes value, curated/staked exactly as §12.
// key namespaces are per-adapter, e.g. keccak256("pendle.familyId"),
// keccak256("pendle.boundMarket"), keccak256("pendle.syAllowlist").
interface ICuratedCollateralMetadata {
    // ---- read side (adapters call these; pure indirection, no trust in caller) ----
    function get(bytes32 denom, bytes32 key) external view returns (bytes memory value, bool active);
    function getAddress(bytes32 denom, bytes32 key) external view returns (address);   // typed helpers
    function getUint(bytes32 denom, bytes32 key) external view returns (uint256);
    function isActive(bytes32 denom, bytes32 key) external view returns (bool);

    // ---- proposal / stake lifecycle (the §12 flow, generalized off PTs) ----
    function propose(bytes32 denom, bytes32 key, bytes calldata value, uint256 ceilingOrParam)
        external payable returns (uint256 proposalId);   // posts bond + backing stake
    function voteFor(uint256 proposalId, uint256 stake) external;    // endorse with slash exposure
    function challenge(uint256 proposalId, bytes calldata proof) external;  // objective (machinery) or staked (identity)
    function activate(uint256 proposalId) external;       // after window, if endorsement clears floor
    // slashing is NOT here: it is the existing LtvDisco depositLossIndex path (§12), keyed by the
    // same family/denom pool the auction draws from, so a bad entry burns its backers' stake.
}
```

**Key namespaces are the extension point.** The registry itself is dumb typed storage + the §12 staked lifecycle; it knows nothing about Pendle. Meaning is assigned entirely by *which keys an adapter reads*. For the PT launch family:

| key | value | consumed by |
|---|---|---|
| `keccak256("pendle.familyId")` | `bytes32 familyId` | the PT adapter's `joinFamily`/read path (replaces `familyOf`) |
| `keccak256("pendle.syAllowlist")` | encoded `address[]` (or per-SY boolean entries) | §4 step-4 identity gate (replaces `knownFamilySY`) |
| `keccak256("pendle.boundMarket")` | `address market` | the depth-gate addendum (`readTokens`/`readState`, `PT-LIQUIDITY-GATE-ADDENDUM.md` §1) |
| `keccak256("family.ltvCeiling")` | `uint256` | DFK-9 ceiling in `queryAverageLTV` |

**How an adapter template consumes it.** An adapter is a thin, per-collateral-type read shim that turns registry entries into the values the core already expects (an LTV, a price route, a family id) — it holds the *type-specific logic*, the core holds none:

```solidity
abstract contract CollateralAdapter {
    ICuratedCollateralMetadata immutable reg;
    // Every adapter answers the same core-facing questions; only the body differs.
    function familyOf(bytes32 denom) public view virtual returns (bytes32);
    function admissible(bytes32 denom) public view virtual returns (bool);   // machinery + active-entry checks
}

contract PendlePTAdapter is CollateralAdapter {
    function familyOf(bytes32 denom) public view override returns (bytes32) {
        return reg.getUint(denom, keccak256("pendle.familyId")) ... ; // registry indirection
    }
    function admissible(bytes32 denom) public view override returns (bool) {
        address token = address(uint160(uint256(denom)));
        // trustless machinery half stays in the adapter (was §4 step 3):
        if (!canonicalPendleFactory[IPendlePrincipalToken(token).factory()]) return false;
        if (!IPendleYieldContractFactory(...).isPT(token)) return false;
        // identity half is the curated registry entry (was knownFamilySY):
        (, bool active) = reg.get(denom, keccak256("pendle.syAllowlist"));
        return active && _syInAllowlist(token, denom);
    }
}
```

A future exotic collateral (e.g. an LST-with-slashing, an RWA note) ships as a **new adapter + new key namespace** and a curated binding — `Cdp`/`Collateral`/`LtvDisco` never change. This is DFK-2 taken to its conclusion: per-denom bootstrap state stays per-denom, family/type semantics move into curated metadata + adapters, and the core stays frozen.

**Migration note.** Under Ruling D, the §3 `familyOf`/`knownFamilySY`/`familyLtvCeiling` storage stops being LtvDisco fields and becomes registry entries the PT adapter reads; the §3 stake pooling (DFK-D1) is unchanged (it is still keyed by `familyId`, now sourced from the registry). The DFK-D1 re-key-vs-aggregate decision and its Quint conservation obligation are unaffected.

> **⊘ Param-custody note (owner, 2026-08-16 — DFK-17; feeds the oracle stack).** The registry is also the intended home for a currently-unsafe parameter class. The **4626 adapter clamp params** — `maxYieldPerSecondWad` and `redeemDivergenceToleranceWad` — are today **caller-supplied DATA at permissionless factory deploy**: whoever deploys the adapter picks its own clamp bounds. This is safe **only** because Oracle wiring is still **owner-gated** (a self-clamped adapter cannot enter the oracle stack without owner action). **Before ANY autonomous wiring ships, this must change** — the clamp params must become **template-fixed defaults** or **curated metadata entries** in this registry (a `keccak256("oracle4626.maxYieldPerSecondWad")` / `…redeemDivergenceToleranceWad` key namespace, curated/staked exactly as §12), read by the adapter instead of taken from the deployer. A permissionless deployer choosing its own clamp is a **toothless clamp** — the bound only has teeth if it is fixed or curated, not self-selected. This is the same "identity/params must be curated, not self-asserted" principle as the SY binding (DFK-D2/§12), applied to the oracle-adapter safety params.
>
> **Shipped context (declared-rate ≤100%-of-yield bound).** Adjacent in the venue-yield/adapter economics this registry curates: as shipped 2026-08-16, `CuratorRegistry.declareRate` bounds `rateWad ≤ 1e18` (revert `DeclaredRateAboveOne`, `CuratorRegistry.sol:551-563`; error def `:288`). The declared rate is a **SHARE of realized venue yield** (`1e18` = 100% of incoming yield), never a freestanding rate — and ranking uses the *trailing realized* rate, not the declared value (`CuratorRegistry.sol:547-550`). Same shape as the clamp point above: a curator-supplied economic parameter is bounded/interpreted by protocol code, not taken at face value.

## 14. No liquidation delay inside the onboarding window (Ruling E)

**Ruling.** An autonomous asset inside its 90-day onboarding window gets **no liquidation delay** — it is liquidated at threshold (instant), not given the grace timer. The primitive already exists on this branch: a **per-position instant-mode toggle** in the liquidation engine.

**The instant-mode machinery (verified, this branch):**
- `mapping(bytes32 => bool) internal _instantMode;` — `LiquidationEngine.sol:458`; self-keyed by `_timerKey(msg.sender, positionId)`, flipped by `setInstantLiquidationMode(positionId, instant)` (`LiquidationEngine.sol:688`, refuses the flip while a timer is armed or the position is already at risk, `:690`/`:695`), read via `instantLiquidationMode(owner, positionId)` (`:702-704`).
- At liquidation time the mode selects the threshold (`LiquidationEngine.sol:1291-1294`): instant mode uses `avgMaxLtv` directly; delayed mode uses `_immediateThreshold(avgMaxLtv, avgMaxThresholdToDelay)` = `avgMaxLtv × (1 + avgMaxThresholdToDelay)` (`LiquidationEngine.sol:2065-2068`). Instant mode also forbids arming a timer at all (`:1370-1372`, `InstantModeNotLiquidatable`).

So "no delay for window assets" is expressible: make a position holding a window asset behave as instant-mode (threshold = `avgMaxLtv`, no timer) until the asset seasons.

**The harm case (verified — this is the real UX problem).** Delay eligibility today is **not** a per-asset property — it is a *single position-wide scalar*, `avgMaxThresholdToDelay`, computed as the **collateral-value-weighted average** of every asset's `max_threshold_to_delay` (`Cdp.sol:3831-3839`), consumed once per liquidation classification (`LiquidationEngine.sol:1294`, `2065-2068`). There is no per-asset carve-out. Therefore, if window assets are made delay-ineligible (their `max_threshold_to_delay` → 0 / instant) and one is **added to an existing seasoned position**, the value-weighted blend pulls the *whole* position's delay band down — stripping the grace timer from the seasoned collateral too. The owner explicitly does **not** want threshold rules to patch this (e.g. "delay only if <50% of the position is onboarding") — those are gameable and ugly.

**Candidate resolutions:**

| # | Resolution | Assessment |
|---|---|---|
| (i) | **Window assets are SOLO-POSITION-ONLY until seasoned.** Delay eligibility becomes effectively a single-asset property: a window asset must sit alone in its own position, so its instant/`ttd=0` never blends with seasoned collateral. | **RULED (Ruling G, DFK-15).** Clean — no threshold math, no per-asset accounting. Matches the existing **borrow-cap containment** (`requireBorrowAllowed` already bounds a window asset's borrow to its Transmuter tranche stake, `Collateral.sol:405-421`; a solo position is the natural unit for that containment and for the §12 slash bound). Cost: no mixing a window asset with other collateral during its 90 days — acceptable, since a fresh unproven asset *should* be isolated while it seasons. |
| (ii) | **Per-asset delay: the position keeps its delay only on the non-window portion.** | Rejected as default — requires replacing the single `avgMaxThresholdToDelay` scalar (`Cdp.sol:3831-3839`) and its single-threshold consumption (`LiquidationEngine.sol:1294`) with per-asset threshold accounting through the whole liquidation path. Large blast radius on the frozen liquidation core for a case (i) sidesteps entirely. |
| (iii) | **Full-position toggle** (a window asset flips the whole position to instant). | This **is** the harm case — it strips seasoned collateral's delay. Rejected. |

**RULED (Ruling G, DFK-15): (i), solo-position-only until seasoned.** Windowed assets live in their own positions; regular/seasoned assets in theirs. Owner rationale (verbatim-close): *onboarding assets being riskier would put the other assets at risk, AND being buoyed by other assets bypasses their test as collateral.* This is the only option that keeps delay eligibility a clean single-asset property without touching the liquidation core, and it composes with both the borrow-cap containment and the §12 slash bound (a window asset's risk is already meant to be isolated). (ii)/(iii) are rejected as recorded above. CollateralSwap **CSM-13** defers to this rule: a swap *into* a window asset inside a mixed position must revert, while converting an entire position to the window asset is a fresh window position and is allowed.

**Corollary — revisit the stamped default.** With window assets delay-**ineligible** anyway, the onboarding stamp `stamped.max_threshold_to_delay = 95e16` (`Collateral.sol:208`, commented "conservative default") is both **wrong-signed and moot**: `95e16` yields the *widest possible* delay band (`threshold ≈ avgMaxLtv × 1.95`, i.e. near-never immediate) — the opposite of "no delay" — and it is dead weight while the asset is forced instant under (i). **Recommend the stamp move to the standard `4e16`** (`threshold = avgMaxLtv × 1.04`, the 4% band the addendum's recovery-margin math already assumes, `PT-LIQUIDITY-GATE-ADDENDUM.md:88-95`) **at window graduation**, so a graduated asset lands on the normal band rather than the anomalous 95% one.

> **Note / delta on Ruling E's phrasing:** `4e16` is **not** currently a named constant anywhere in `contracts/` (grep-confirmed absent; only `95e16` appears, once, at `Collateral.sol:208`). "The standard 4e16" is the owner's *designated* post-graduation value, matching the `+4%` buffer baked into `_immediateThreshold` usage and the addendum's `0.86 × 1.04` recovery-margin derivation — not an existing shared constant. Implementation should introduce it as a named constant (e.g. `STANDARD_THRESHOLD_TO_DELAY = 4e16`) and apply it at graduation, rather than cite a constant that does not yet exist.

---

*Next per owner: (1) **DFK-D2 fix is now curation (Ruling C, §12), not a deploy pin — and per Ruling H (DFK-16) the challenge/vote period IS the onboarding window, so there is no separate challenge timer to build** — the propose/activate bookkeeping rides the existing 90-day discovery clock (route-voting `LtvDisco.sol:2470` gives the stake-weighted-vote shape; the timer is reused, not rebuilt). Confirm the family binding's stake is the pool the auction slashes via `depositLossIndex`, and add the **existing-asset later-vote-in** path (Ruling H). Residual DFK-ext-6 stays non-blocking. (2) Decide DFK-D1 (re-key vs. aggregate) and, if re-key, scope the ~15-site stake migration with a Quint conservation model — unaffected by Ruling D. (3) Under Ruling D, move `familyOf`/`knownFamilySY`/`familyLtvCeiling` into the `CuratedCollateralMetadata` registry (§13) consumed by a `PendlePTAdapter`; keep the core frozen. **Also move the 4626 adapter clamp params (`maxYieldPerSecondWad`/`redeemDivergenceToleranceWad`) off caller-supplied deploy data into template-fixed or curated-registry entries before autonomous wiring (DFK-17, §13).** (4) Reconcile the ×1.04-vs-3pp framing in §6 and fix the DFK-9 ceiling source (DFK-D3) — now a curator-bonded proposal parameter, not a deploy constant. (5) **Ruling E + Ruling G (DFK-15):** implement **solo-position-only window assets** (§14 (i), now RULED — windowed assets in their own positions, regular in theirs) and add `STANDARD_THRESHOLD_TO_DELAY = 4e16` applied at graduation, replacing the `95e16` stamp (`Collateral.sol:208`). CAPITAL_LOSS_SURFACE rows for the curated family binding (the staked membership gate + its theft bound), the LTV-ceiling parameter, the window-asset solo-position rule, and the 4626 clamp-param custody (DFK-17) are N2 obligations before any handler.*
