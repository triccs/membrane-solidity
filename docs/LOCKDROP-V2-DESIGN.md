# Lockdrop v2: Genesis Liquidity Program, POL Floor and Venue-Curator MBRN Utility

**Date:** 2026-10-07 · **Status:** design memo. It settles nothing; every choice is listed in §12.
**Paths:** `MAIN` = `/home/user/membrane-solidity`. `CII` = integration checkout `…/scratchpad/cii` (@b45e735b; PoC at ef15d946). `V1` = `/home/user/the-membrane/membrane-core`. `EX` = the exit-auction spec, MAIN docs/POINTS-ALLOCATION-RESEARCH.md §10 (draft `final/exit-auction-section.md`); its decisions are XD1–XD17. "Plan R#" = rulings in MAIN docs/CURATOR-POINTS-ACQUISITION-PLAN.md; §6's R1/R2 are POL-rule readings, not rulings.
**Evidence:** read-only code tracing (cited path:line), plus stdlib sims (`…/scratchpad/lockdrop/cost_model.py` → `out.txt`; `…/scratchpad/polfloor/*.py`). No forge run for this memo. One fact is forge-confirmed: the CDT→paired PoC (§11, P1).

**Inputs merged:** lockdrop design (3 designs × 4 reviews) + its critic + cost model; POL floor and venue-curator synthesis + its critic; exit-priority auction spec (EX) + its critic.

---

## 0. Owner rulings applied in this memo

| # | Ruling (owner, 2026-10-07 unless dated) | Effect here |
|---|---|---|
| O1 | No Aave parking or rehypothecation of bootstrap or lending capital ("any form of Aave rehypothecation is likely bad for us"). | Aave sleeve, standby, crank and venue rules removed. Idle capital stays in-protocol (§4.2). The DeploymentVaultAaveV3 template is not listed at launch (D3). |
| O2 | No points or emission boosts of any kind (gauge, vote-directed emissions, boost-for-routing). A game must benefit users **and**, by existing, the protocol; or it must surface a game already being played. | Usage leg, ×1.15 commit weight, "vest only while staked in LtvDisco" removed. Paired-key and lockdrop stake excluded from curator-bucket points. |
| O3 | Lender exit-priority auction: **liked** (it makes an existing pay-to-win race transparent). Borrower capped-capacity auction: **rejected**. | Exit auction is the lender MBRN pitch, graded DESIGNED (§9; spec in EX). |
| O4 | Curator recall race: a priority lane is conceivable only for illiquid-but-solvent venues and is mostly redundant. Insolvent venues: no lane; immediate pro-rata loss marking plus withdrawal pause. | §8.2. |
| O5 | POL floor: part of the raise becomes protocol-owned lending capital that forgoes yield to lenders (≈10% relative boost) and compounds when small. "Burn MBRN with POL yield" conflicts with no-buyback. | §6; burn is D19. |
| O6 | Raise for lending capital. User-retained ownership is cheaper but rented. Market MBRN to each group honestly. | §7, §9. |
| R9, R11, R14, R16 | Fixed buckets, not conversion rates. Curator weight = protocol yield paid. Supply from zero. No buybacks. Stake-for-discount rejected (R17). | Applied throughout (MAIN docs/CURATOR-POINTS-ACQUISITION-PLAN.md:24-32). |

---

## 1. Bottom line

- **Lockdrop:** do it only as a **small, senior-only, soft-locked Genesis Liquidity Program (GLP)**. Target $3M, hard cap $5M, sized to curator draw capacity. All capital sits in the protocol: raw USDC in escrow before D0, Transmuter senior after. One **fixed 250K MBRN bucket**, pro-rata by $-seconds, with no tiers, boosts or usage leg, and a forfeitable vesting tail.
- **Cost:** MBRN cannot afford a large raise at launch-scale revenue. $5M is infeasible at L10; $20M at G10 costs 42.9% of all MBRN value at 0% parked (T6 parked-0% row; T3's 38.4% assumed 60% parked, pre-O1). Removing Aave raises the realized bill about 1.1× (T2a: 6.50% vs 5.83% of raise), which is small next to valuation (×62) and lock mix (×11.5).
- **Hidden effect of in-protocol capital:** idle program USDC in the Transmuter **lowers** utilization (`util = 1 − paired/tvl`, CII LiquidityStressController.sol:119-123). It masks stress for the whole season, then creates a cliff when the cohort leaves. The design sizes to draw capacity and tapers the exit (§4.2).
- **POL floor:** the owner's rule is coherent only as "forgo above the line, compound below it", and only with a cap. Compounding **does not self-size** to 10%: a compounding POL keeps its share constant, and outside flows set the share (T6). Recommended: a capped **Tithe Floor** with the owner's direction restored (the draft had inverted it), senior. **Sizing conflict:** the boost is b = r·φ ≤ φ, so the ≈10% relative boost needs φ ≥ s_hi = 10%; at the drafted 2–5% of TVL, φ < s_lo = 8%, r = 0, and POL is inventory only (D17/D18). The burn is an owner decision; it is a new buyback policy.
- **Venue curators:** no new MBRN requirement. Their honest MBRN use is the existing Disco seat on the paired key, made safe. Recall: free pro-rata book for solvent venues, loss-mark-and-pause for insolvent ones (O4); no MBRN lane (recommendation).
- **Before any yield or MBRN copy ships:**
  - close the **forge-confirmed CDT→paired 1:1 fee-free path** (P1);
  - revoke stray MBRN `MINTER_ROLE` (P2);
  - fix the "USDC" revenue key (P4);
  - publish a v1 post-mortem **if the reported Oct 1 takeover is confirmed** (P10).

---

## 2. Verdict on the owner's premises

| # | Premise | Grade | Evidence |
|---|---|---|---|
| a | "Raise directly for lending capital" | **Holds with caveat** | Only USDC that curators draw, or that the PSM sells, earns revenue. Revenue per $ of TVL (3.73%) is an upper bound (T5a). **Correction to the draft:** idle USDC inside the Transmuter raises both `paired` and `tvl` (CII Transmuter.sol:3726-3729, :4183-4188), so utilization *falls* and the gate is *disarmed*. The cost is masked stress (against R10/R16, "surcharge must not lag"), then a cliff at unlock. Fix: cap the raise at draw capacity and taper exits (§4.2). |
| b | "Costs less if users retain ownership" | **Holds with caveat** | Per dollar-month, yes. v1 paid 9.9× headline MBRN for each dollar it kept, which equals 22–159 years of v2 rent (T7). Per dollar *retained*, no: v2 keeps nothing at unlock, and 55–70% leaves within 30 days (model retention 45%; industry 40–70%: Turtle; Boyco $3.5B→$646M). v2 buys rent. Permanence costs MBRN as a sale (§7). |
| c | "Costs more because we ask for a stablecoin" | **Untested by the model** (downgraded from "does not hold") | Every premium in the model assumes a stablecoin depositor, so asset type was never varied. What the model does show: valuation (×61.6), lock mix (×11.5), gross-up (×5), multiple (×4) and premium hi/lo (×1.8) dominate; trust premium is ×1.2 at only +3pp (T6, out.txt:225-226) and has not been run at +5–10pp. |
| d | "Barely less than Aave in the worst case" | **Does not hold**; the Aave-parking version is withdrawn (O1) | All-in-protocol senior earns 0.89% at launch revenue, a gap of +2.46pp to Aave at 3.35% (T2a/T2b). With no borrowers and worthless MBRN, senior trails Aave by about the full Aave rate, ≈ −2.1 to −3.4pp/yr (estimate from T2b; T4 was not re-run at 0% parked). Principal risks remain: junior −14.4% under bad debt with reserve 0 (T4-E); CDT payout haircut ≈18 per $1,000 in a crunch at 0% parked (1000 × 0.9 × 2%; estimate, T4b's 7.2 assumed 40% in the Transmuter and was not re-run). As copy it is a performance representation (BlockFi/Gemini pattern). Never use it. |

---

## 3. v1 lockdrop recap

| Item | v1 fact (source) | v2 |
|---|---|---|
| Asset, principal | OSMO only; principal **spent** as POL paired with minted MBRN (V1 contracts/launch/src/reply.rs:1669-1683) | Principal stays the user's, returned in kind |
| Outcome | 112 wallets, 223,632 OSMO (~$69–80K); top 10 = 67.2%; POL pool 1225 drained to 112 OSMO | Publish concentration live |
| Windows | 5d deposit, 2d withdraw-only, **uncapped** (V1 contracts.rs:312) | Decaying withdraw cap (Delphi) |
| Weight | `deposit×(d+1)`, 0–365d, up to 366× dispersion (:534) | One price, no tiers |
| Mid-flight change | LP match cut 10M→1M by admin migration (code 215) | No owner, immutable params, published bytecode hash |
| Claim | Mint + auto-stake; revert if <1 MBRN remains (:437-440); O(n) first claim (:390-397); 20% (2.02M) unclaimed | Liquid, no minimum, O(1), reminders |
| Mint authority | Launch contract kept mint rights; re-minted 7.38M in 2025 | CappedMinter with code-immutable cap (and P2) |
| Supply / takeover | 10M lockdrop, 1M LP, 2M gauge, 9M team. **Reported, owner to confirm:** an Oct 1 2026 governance takeover (props 175–178; osmosis-labs/assetlists PRs 3801/3802) minted ~10B MBRN and ~10B CDT. Sourced by research agents, not independently verified. | v1 MBRN can never convert to v2 (CII DeployFullSystem.s.sol:757 `vesting.initialize(address(0))`; Vesting.sol:358) |

**Keep from v1:** pro-rata allocation (sybil-neutral) and a permissionless one-shot finalize.

---

## 4. Recommended lockdrop: Genesis Liquidity Program (GLP)

### 4.0 Provenance

| Source | Taken | Dropped |
|---|---|---|
| "owned" design (mean 4.50, base) | Senior per-asset basket, no owner, transfer-in-kind handover, never `acquisition_contract`, soft lock, CappedMinter, refill pass-through, exitVault fallback, capital/reward split | Aave sleeve and crank (O1); "default stay" auto-moves |
| "utility" (4.38) | Custody-enforced vesting tail (Leg 2, rEUL pattern) | Disco route (curator-bucket leak, LTV flip); insurance balance (unbuildable: CII Transmuter.sol:1651-1655) |
| "market" (4.38) | Mint-on-claim with self-renounce; junior excluded until a cushion exists | Usage leg (O2, R9/R17; not attributable); floors and uniform clearing; GLOBAL_SENIOR transfer (not transferable: `transferDepositOwnership` calls `_requireValidCollateralAsset`, MAIN Transmuter.sol:3057, and GLOBAL_SENIOR cannot be listed as collateral, MAIN Collateral.sol:396) |
| prior art | Fixed pro-rata pool, no first-come cap, Delphi phase B, pre-published emergency rule | Lock-length weights (v1 saturated; O2) |

**Why each other cut:**
- **Hard principal lock:** needs an emergency-unlock oracle that does not exist (USDC priced at par, oracle/DenomResolver.sol:6-26; no Chainlink tier, Oracle.sol:14-29).
- **Junior at genesis:** reserve is 0 (CII DeployFullSystem.s.sol:365) and the Disco is empty. Two core defects are also open: empty-junior orphan revenue (CII Transmuter.sol:2992-3009, :1522) and wiped-junior zombie supply (:930-958 → :1522-1525).

### 4.1 Phases (all immutable constructor arguments)

| Phase | Time | Rules |
|---|---|---|
| Publish | T−21d → W0 | Bytecode hash, params, audit, fork rehearsal, quote page, v1 post-mortem (if P10 applies). MINTER_ROLE handled per P2. |
| A: open | W0 → +7d | Deposit and withdraw freely. Funds sit as **raw USDC in the escrow**: no yield, disclosed, never rehypothecated. Refunds are instant. |
| B: settle | +7d → +9d | Deposits stay open. One withdrawal per address, capped 50%→0% (linear) of the net balance at B start. Deposits made during B are 0% withdrawable. |
| Close = D0 | +9d | Permissionless `close()`. Above the hard cap, scale-down is pro-rata and refunds come from raw USDC. Accepted USDC enters the Transmuter senior basket in one call. If placement has not succeeded by D0+7d, `claimRefund()` returns 100%. Borrowing opens at D0 (D10). |
| Season | D0 → D0+120d (4 epochs) | MBRN streams per second. Principal exits through the queue (§4.6). |
| Tail | D0+120 → D0+210d | Leg 2 vests only while units stay in the program (custody-enforced). |

**No tiers and no weights.** Short commitments cost 0.18× the even mix (T3a), but the GLP itself (4-month season + 3-month tail) prices near the even mix (§5). The "lock" is the forfeitable tail plus the exit queue. If marketing insists on a hard lock, use one uniform 90-day commit for everyone with **no weight** (D6).

### 4.2 Where capital goes (no Aave)

| Stage | Holding | Rule |
|---|---|---|
| W0 → D0 | Raw USDC in `GenesisEscrow` | No external venue. Phase A/B refunds never wait on anyone. |
| D0 → exit | Transmuter **senior**, per-asset basket via `enterVault(recipient=escrow, fundsCdt=0, paired=x, …, junior=false)` (CII Transmuter.sol:1357) | Size = `min(raise, D_bond/0.70)`, where D_bond is curator draw capacity implied by bonds at D0. Excess over that is scaled down and refunded at D0. Uncommitted capital earns nothing (T5a) and only masks stress. |

**Basket composition (critic #7).** WETH is the only constructor genesis asset (CII DeployFullSystem.s.sol:356-362). sUSDS and scrvUSD are env-gated and wait on an ERC-4626 oracle adapter and a decimal fix (:232-243). Rules:
- **Every basket asset must be a constructor or `addAssetAtInstantiate` asset.** An autonomously onboarded asset is exit-locked for 90 days (`AssetInOnboarding`, CII Transmuter.sol:3936-3942; Collateral.sol:66), which would hard-lock the seed and break the `exitVault` fallback.
- **Fallback if only WETH is live:** the program is 100% WETH-senior, and the pitch says so ("your USDC backs WETH borrowers"). Whether that is acceptable is D5.
- Weights follow launch supply caps among live assets.

**Stress masking and the unlock cliff (critic #1).** The seed holds utilization down for 120–210 days, so the surcharge and acquisition signals stay quiet. When the cohort leaves (55–70% within 30 days), free USDC drains and the gate can arm at once. That puts a surcharge on borrowers and pays acquisition MBRN at the tail end. Mitigations:
- Size to draw capacity (above), so most seed USDC is drawn rather than idle.
- Exit-queue cap of 20% of the pool per 7 days (§4.6). It **spreads** the cliff over about 4 weeks (1 − 0.8⁴ ≈ 59% can leave within 28 days, inside the 55–70% cliff); it does not prevent it. Size the cap from the unlock-cliff model (P13).
- **Required model before launch:** utilization before and after a 60% seed exit, at the queue cap, on the deploy config. Not yet run.
- Owner ruling needed on whether 120–210 days of masked illiquidity is acceptable under R10/R16 (D7).

### 4.3 MBRN allocation (fixed bucket, R9-shaped)

**B = 250K MBRN**, fixed. It is minted only on claim, by a CappedMinter (~30 lines, immutable cap, single caller). Unearned MBRN is never minted. The founder vest is supply-proportional (a 4-year vest that freezes at finalize, CII Vesting.sol:18-30), so the effective maximum is about 272.5K. Disclose it as "≈ +9% founder share", not as "+9% on every mint".

| Leg | Budget | Accrual |
|---|---|---|
| Season stream | 187.5K (75%) | Per second, pro-rata to $-seconds of program units, D0→D0+120. Claimable at each epoch close. |
| Tail (Leg 2) | 62.5K (25%) | Pro-rata to units at D0+120. Vests linearly D0+120→D0+210 while units stay. A withdrawal forfeits pro-rata, and forfeits are never minted. |

**What was cut and why (critic #2–#4):**
- **Usage leg (150K):** removed. `drawForVault` is a pooled swap keyed per vault, not per tranche or depositor (CII Transmuter.sol:2275-2293). The leg therefore paid for draws organic capital would have covered. A depositor who is also a curator could self-draw to unlock it. U* was a hidden owner decision. The leg also needed a sampler that **does not exist**: LSC `checkpoint()` (CII LSC.sol:154) only accumulates surcharge wad-seconds, and `utilizationWad()` is a donation-movable spot read. And it was variable inflation paid to lenders, against R17 and O2.
- **Effect:** with no usage leg and no crank, the GLP needs no sampler.

**Bucket placement versus R9 (D8).** R9's lender split is 25K revenue + 50K acquisition per epoch (MAIN docs/CURATOR-POINTS-ACQUISITION-PLAN.md:24). The GLP is a new fixed bucket outside it. Options:
- (a) A one-off disclosed genesis bucket, with season release capped by the R15 "spend capped by revenue" rule. Any amount withheld by the cap is never minted.
- (b) Count it against the lender buckets for epochs 1–4. Only the 25K revenue bucket is unconditional (4 × 25K = 100K < 250K). Using the 50K acquisition bucket would pay it outside the util+shortfall gate, which contradicts plan R14a. Not viable without a new ruling.

Recommend (a).

**Live quote:** MBRN per $1,000-month for the stream and the tail, shown separately. Never show a price or an APR. Worst-case stream floor at the hard cap: 187.5K / ($5M × 4 months) = 9.4 MBRN per $1,000-month.

### 4.4 Claims and vesting

- `claim()` is O(1), liquid, has no minimum, never expires, and works from Etherscan.
- **Liquid claims open at D0+30**, after the first-market decision (D9).
- There is no program Disco route. Self-deposit into the Disco is allowed behind a disclosure modal. Its points are handled in §4.8.
- The reward contract **reads** escrow checkpoints. The escrow never calls rewards, the Disco or PointsSystemV2 in a path that can revert.
- After D0+210, `finalizeMint()` mints outstanding entitlement and the CappedMinter self-renounces. Unclaimed MBRN then counts in the founder basis (CII Vesting.sol:471); disclose that. Alternative: mint-on-claim forever behind the cap.

### 4.5 Sybil, whales, gas

- Pro-rata by $-seconds with no first-come cap (sybil-neutral, no gas war).
- Hard cap $5M; scale-down pro-rata.
- Minimum $1,000. A handover is 1–4 `transferDepositOwnership` calls at an estimated 0.6–1.2M gas, which is more than a $100 position earns.
- No per-wallet cap: it binds no one and invites splitting. Live top-10 and top-100 share instead.

### 4.6 Principal: exit queue and maturity

- **Wording (critic #6):** principal is always **transferable in kind**. A cash exit depends on Transmuter free USDC. Never say "always withdrawable".
- `requestExit(units)` joins a pro-rata queue settled once per 7 days at one price, capped at 20% of the pool per window. No first-mover advantage. The cap spreads the unlock cliff; it does not prevent it (§4.2).
- Settlement in kind:
  - raw USDC still held (scale-down residue only);
  - per-asset senior shares via `transferDepositOwnership(escrow → user)` (CII Transmuter.sol:3260-3355), which carries basis and join epoch.
- An "unwind to USDC" helper previews the CDT share and fee before signing.
- **Fallbacks:** if a transfer reverts, the escrow calls `exitVault(effectiveUser=escrow, recipient=user)` (caller-authorized, CII Transmuter.sol:1651-1654). Each token is delivered separately with try/skip, and anything skipped stays claimable.
- **Terminal path** after D0+240: pro-rata `balanceOf` plus `userTranches`. No valuation and no dependency on the rewards contract.
- **Refill pass-through:** record units per haircut epoch. `claimRefillAndDistribute(asset)` credits CDT to units held at that epoch, and `withdrawRefill(user)` works forever. Before every handover, loop `claimRefill(asset)` until the cursor reaches `epochId[asset]` (CII Transmuter.sol:1209-1255; 64-epoch bound :309). Senior refill-stamp inheritance through `transferDepositOwnership` is open (CII Transmuter.sol:1225-1243, :1328-1346); the escrow ledger must not rely on it.
- **At D0+210 the default is "stay pooled in the escrow's senior position"**, never an auto-move.

### 4.7 Contract surface

| Contract | Role |
|---|---|
| `GenesisEscrow` | Windows, units (1:1 USDC at D0), placement, exit queue, refill ledger, fallbacks. No Aave code. Views go in a Lens. |
| `GenesisRewards` | MBRN ledger. Invariant `entitled == minted + neverMinted + outstanding`. |
| `CappedMinter` | Sole MINTER for the program; immutable cap B; single caller. |

**Transmuter touch points (existing entrypoints only):** `enterVault` :1357, `transferDepositOwnership` :3260, `claimRefill` :1209, `exitVault` :1638 (fallback only), `vaultInfoForAcquisition` :3726 (read), `epochId[asset]` (read).

**Exclusions:**
- The deployed Transmuter must be the merged one with MAIN's materialize-before-mint (MAIN Transmuter.sol:1335-1350). CII lacks it, which re-opens the refill over-claim.
- The escrow is never `acquisition_contract` (CII :1417, :1652-1667) and never the LtvDisco acquisition slot (LtvDisco.sol:1086-1121).

### 4.8 Interaction with v2 mechanics

| Mechanic | Interaction | Rule |
|---|---|---|
| Stress gate (util ≥ 0.90 AND shortfall within 3d; CII LSC.sol:69-71, :130-136) | Seed lowers util (§4.2) | Disclose masking; model the unlock cliff; queue cap |
| LenderRevenue / PointsSystemV2 (critic #11) | `claim` requires `user==msg.sender` for every bucket except CuratorVested (MAIN PointsSystemV2.sol:397). An escrow `exitVault` fallback or a `_flushPoints` on transfer (CII Transmuter.sol:3303-3306) credits weight to the escrow, which never claims, diluting organic lenders' 25K. | **Exclude the escrow address** in LenderRevenue and PointsSystemV2 (set-once), and in any LenderAcquisition. Program depositors are paid by the GLP bucket only; no double pay. |
| Curator-bucket points via Disco (critic #10) | Every LtvDisco award routes to curator buckets (MAIN PointsSystemV2.sol:250-259). Dropping the program route does not stop self-deposits from accruing it (est. 0.5–0.85M leak over 6 epochs). | Owner rules whether O2 supersedes plan R1 (D13). If R1 survives O2, grade it DESIGNED (V2 unwired) and disclose. If not, block it in PointsSystemV2. |
| Exit-priority auction (EX §10, DESIGNED) | The escrow is a Transmuter user | Program balances never bid (escrow sets `noPrivilegedExit`, EX §10.3). An escrow exit takes the same PROPORTIONAL share as any exit; `r = P/(C_eff+P)` is Transmuter-wide, so there is no per-user denominator to exclude it from. Do not pitch the auction to program depositors during the season. |
| Disco LTV floor (critic #8) | LtvDisco returns 0 below the floor (fallback `temp_ltv`) and ≈ raw/totalVt capped at `MAX_LTV_HARD_CAP` 0.90 above it (CII LtvDisco.sol:1705-1716; Constants.sol:23). **The floor itself is the discontinuity**: crossing it in either direction steps LTV. Every asset floors at `MIN_DISCO_LTV_SUPPLY` = 1000e18 by code (CII Constants.sol:198; LtvDisco.sol:1705-1708); governance can only raise a floor (DeployFullSystem.s.sol:788 writes the same constant for WETH). | Do not claim "floors prevent the cliff". Size floors against the month-by-month supply path (R14: a 100K floor may exceed circulating supply for months and pin LTV). Publish a crossing simulation in both directions. |
| Disco `submitDeposit` | No registered-asset check, only `q.exists && !q.active` (CII LtvDisco.sol:666; `NotCollateral` declared but unused :2362). A deposit under the "USDC" key could take the curator-revenue Disco leg with no slash exposure (PLAUSIBLE). | Prerequisite P4. |
| Revenue routing | Empty junior takes 64% of revenue as orphaned stake | Route the junior share to senior while junior supply is 0 (D15) |

### 4.9 Float and governance

- 272.5K (excluding the unsized POL-lane allocation, §7/D2) is about 14% of month-12 circulating supply (2.0M, MAIN docs/POINTS-VALUE-FLOW-SIM.md:148). It is far more of the early float: epoch-1 circulating is ≤180K under R14. In Disco *stake* terms a cohort can reach 26–40%.
- **Cap-vote gating for program MBRN is not buildable as specified** (critic #9): claims are fungible ERC20 from D0+30, and DiscoCapVoting knows only deposit age and a 14-day commitment (CII DiscoCapVoting.sol:104-108), not provenance. Options: deliver claims as non-transferable vesting balances until D0+210, or drop the gate and publish the cohort's share of Disco stake per asset (D12). The cap-vote pitch cites the vote-weight function (CII DiscoCapVoting.sol:48-69), not the glide guardrails at :109-119.
- MBRN votes in Governance control nothing (CII DeployFullSystem.s.sol:323, :758). Never market "governance".

---

## 5. Cost model and budget

**Valuation rows (T1).** L = launch revenue $0.56M/yr, G = growth $6.2M/yr, M = mature $34.5M/yr. The number is the multiple on Disco cash flow. MBRN cap = Disco share × revenue × multiple. **The owner is betting on G-row pricing at launch.** That is a stated bet, not a recommendation (D11).

**Dominant inputs (T6, $20M, G10, dilution 38.4% at 60% parked, 42.9% at 0%; rows the draft dropped are restored):**

| Input | Swing |
|---|---|
| Revenue scenario launch/mature | ×61.6 |
| Lock mix v1-long/short | ×11.5 |
| No-market gross-up ×5/×1 | ×5.0 |
| Multiple 5×/20× | ×4.0 |
| Junior vs senior | ×2.6 |
| **Premium hi/lo** (synthesis, not market data) | ×1.8 |
| **Trust premium +3pp/0** (`TRUST_PREMIUM = 0.0`, cost_model.py:44, "may dominate" post-exploit) | ×1.2, not run at +5–10pp |
| Parked 0%/95% (now: 0% is the design) | ×1.2 |
| Disco 16%/19.8%, Aave rate, founder share, RevDist cut, tranche yield | ≤×1.2 each |

**Feasibility (T3, even mix, ×3 gross-up, 60% parked, pre-O1).** At 0% parked every MBRN and % cell scales by ≈×1.115 (6.50/5.83; $20M/G10 → 42.9%). Not re-run (P13).

| Raise | L10 | G5 | G10 | G20 |
|---|---|---|---|---|
| $5M | INFEASIBLE (106%) | 436K / 19.2% | 195K / 9.6% | 93K / 4.8% |
| $20M | INFEASIBLE (425%) | 6.08M / 76.8% | 1.14M / 38.4% | 436K / 19.2% |
| $50M | INFEASIBLE | INFEASIBLE | 44.4M / 96% | 1.69M / 48% |

**No-Aave adjustment.** In T2a, "senior, 0% parked" costs 6.50% of raise (even mix), against 5.83% at default placement (+11%), and the gap to Aave widens from +0.99pp to +2.46pp. The GLP (4-month season + 3-month tail) is near the even mix, so the requirement is the even-mix one: 12.71% at default (T3b), ≈14.2% at 0% parked (12.71 × 6.50/5.83; estimate). T3b's 250K at $5M/G5 delivers 7.94%: **it fails** (the draft compared it with a short-mix 7.7%). At the $3M target it is borderline: ≈13.2% vs ≈14.2% on T3b's basis; 250K / ($3M × 7 months) ≈ 11.9 MBRN per $1,000-month vs ≈12 needed (T2c). **250K is borderline at G5 even at $3M; the $5M cap needs G10 or higher** (15.87%). Any downside in valuation or trust breaks it (D2).

**Accretion (T5a, retention 45%, 60% parked):** minimum P/E on Disco cash flow is 24× (even, ×1) or 71× (even, ×3); for the short mix, 4× and 13×. At 0% parked ≈×1.115: about 27× and 79× (even). Even/×3 **never** pays back at ≤23× (T5b).

**Budget recommendation:**
- B = 250K, raise target $3M, streamed structure. A $5M hard cap is defensible only if the owner bets on G10+ (D2, D11).
- No raise above $5M until MBRN trades. Moving the gross-up from ×3 to ×1 is the cheapest lever (about 3×).
- Re-run T2–T4 at 0% parked and trust +5–10pp before quoting any number.
- Reconcile cost_model T1 and the sim's `disco_share_of_interest=0.5` (MAIN tools/simulations/points_value_flow.py:76) with the coded 20% before quoting fundamental value.

---

## 6. POL floor

### 6.1 Verdict on the owner's rule

Two readings: R1 = forgo while POL ≥ ~10% of TVL, compound below. R2 = forgo while small, compound while large. Only R1 is coherent. Sims: r = 8%, E0 = $20M (`polfloor/pol_floor_out.txt` T1–T6).

| Test | R1 | R2 |
|---|---|---|
| Flat, P0 = $2M (s = 9.1%) | Frozen at 9.1%; boost never turns on | Share drains 9.1% → 6.1% |
| Flat, P0 = $10M (s = 33%) | Drifts to 22.4% after 5y | Frozen at 33.3% |
| Decay, P0 = $10M | 33% → 40% even while forgoing all yield | 33% → **55%** (entrenches) |
| Stress month, P0 = $10M | Uncapped R1: boost 16.5% → 31.5% relative, APY 8% → 10.5%. Capped rule (b* = 10%): ≤10% relative, ≈50–90 bps | Boost off when lenders flee |

| Claim | Grade | Numbers |
|---|---|---|
| "Forgo when large, compound when small" | **Holds with caveat** | R1 only, and only with cap, ramp, hysteresis and HWM. The literal cliff flips 4.0×/60 months (p90 = 11), each a step of ≈89 bps at 8%. |
| "10% boost to yield" | **Holds with caveat** | Relative (5% → 5.5%), only as a **cap**, and only once φ ≥ 10% (b = r·φ ≤ φ; §6.3). Uncapped R1 averages 38% and peaks at 50% (66–88% under decay). Against no POL at all it is ≈0 unless inventory raises revenue: under demand-bound revenue the boost is 0.0% and a compounding POL dilutes outsiders by −33%. **T1 (does revenue respond to inventory?) has not been run.** |
| "Compounds itself, self-sizes to a 10% floor" | **Does not hold** | Yield accrues as share price, so a compounding POL holds its share constant (T6). Growth takes 9.1% → 3.0%; bust plus loss → 3.9%. From above it closes at about r/yr: 33% → 10% takes **15 years**. It is a dollar floor and a one-way ratchet. |
| "Floor that never needs re-incentivizing" | **Holds with caveat** | In dollars only, if never wiped (2–3% over 10y in the severe model) and code-locked |
| Junior placement self-sizes | **Holds with caveat** | Share doubles in 5.8y at Jtot = 20%, but takes 21–42% of all protocol revenue, more than the Disco's 19.8% |

**The game it creates (O2 test):**
- **Users benefit:** outside lenders get up to +10% relative yield, paid in CDT. This is yield redistribution, not an emission boost, so O2 does not apply.
- **The protocol benefits by its existence:** inventory that does not run. Liquid coverage of external claims goes 30.0% → 33.3% at P = 10%. It puts a visible cash price on rented TVL: uncapped R1 forgoes ≈0.3 CDT per $ retained ($4.0M over 5y at P0 = $10M); under the recommended cap only ≈$1.0M reaches outside lenders and ≈$3.0M is surplus (§6.4). Re-run pending (P13).
- **A hidden game surfaced:** the exit auction prices *leaving* in MBRN; the tithe prices *staying* in CDT. Publishing both shows the run premium.
- **Bad second-order markets:**
  - The borrow-to-lend loop (Maker eDSR $340M → $1.18B in ~2 weeks). Gate: (1 + b*)·y < min CDT borrow rate + PSM fee.
  - Whales withholding supply to push the share across a share trigger: +3.9% to +6.7% income (adversary F1).

### 6.2 Variants

| Variant | Mean (econ/adv/build) | Fatal | Verdict |
|---|---|---|---|
| **A. Tithe Floor** (SacrificeLedger `setSacrifice`, no exit) | 5.0 | 4 | **Base.** No exit, no lump to snipe, exact b = r·φ. Fatals are fixable. |
| B. Share-time controller | 4.67 | 3 | Share transfers trigger the senior refill-stamp bug; its MBRN funding leg breaks R9 |
| C. Junior first-loss floor | 3.83 | 7 | Reject the mechanics: the gross-up can lose principal up to 100%; the harvest is an exit that fires hardest in a run. Keep the analysis. |

### 6.3 Recommended: capped Tithe Floor, owner's direction restored

**Correction (POL critic #1).** The draft's r = min(1, b*/φ̄) made POL forgo almost everything while small and keep ~80% while large. That is R2, the reading it had rejected. In `crit_inversion.py`, P0 = $2M keeps 9.1% of yield and falls to a 4.3% share in 10y; P0 = $10M keeps 80% and still holds 27.8%.

**Rule:**
- **φ** = POL stake ÷ total stake of the senior tranche it sits in, excluding the escrow (SacrificeLedger is per tranche, `pol_sections.md:62`; §7 escrow exclusion). Proposed; owner confirms (D17). Because b = r·φ ≤ φ, the ≈10% boost exists only once φ ≥ s_hi = 10%.
- **Below the line, compound:** r = 0 while φ̄ < s_lo.
- **Ramp:** r rises linearly from s_lo = 8% to s_hi = 10%. Turn on slowly (3 epoch-aligned closed windows), turn off fast (1 window). No cliff.
- **Above the line, forgo up to the cap:** r = min(1, b*/max(φ̄, φ_spot)) with **b* = 10%** relative. `max` closes the flood-then-leave overshoot (critic #2: a $70M one-window flood gives r = 1 and a realized 33.3% boost; `crit_flood.py`). Re-poke on any share move above a threshold.
- **Loss gate with tolerance:** r = 0 while C_P < HWM − tolerance. Plain R1 sits at $8.53M forever after a loss; the HWM version rebuilds to $10.01M by month 60. **Say plainly:** the gate switches the boost off in loss-driven stress, which is the failure the draft held against R2 (critic #3). Whether a senior haircut counts as a loss is D18.
- **Share switch versus dollar trigger (D17).** The owner's rule is a share switch. That re-opens whale withholding (F1); the ramp shrinks the payoff but does not remove it. The alternative dollar/HWM trigger is not manipulable but drops "compound when small". Recommend the share switch with the ramp, plus a T-whale test (optimal withholding gain must be < 0.5% of income).
- **Re-run T2/T3 with this rule before shipping.** Not yet run.

**Implementation:**
- The holder calls `setSacrifice(Class.Lender, r)` and self-touches with `transferDepositOwnership(this, this, …, 1)`, which is a no-op (CII Transmuter.sol:3296-3320; SacrificeLedger.sol:554-570).
- Per yield event, outside lenders get (1 − φ)(1 + rφ)R.
- The poke is try/catch, so a delisted asset cannot freeze r. The protocol keeper runs the OFF transitions.
- **Build trap (critic #8):** SacrificeLedger reads `sacrificeRatioWad` from the `points` address set once at `initialize` (CII SacrificeLedger.sol:164-170, :196-205). The holder must call `ISacrificeLedger(ledger).points()` dynamically, and PointsSystemV2 must be wired before the ledger at genesis. One `setSacrifice` also sets the Lender-class points sacrifice.

**Permanence:**
1. **Delete the `exitVault` isAcquisition/isCdp any-user bypass** (CII Transmuter.sol:1651-1654, :1667). Nothing in CII calls it from Cdp or Acquisition; the only callers are TrancheVault.sol:708 and LqBidderVault.sol:997, exiting their own positions. This is better than a recipient guard: it saves bytes in an EIP-170-red Transmuter and closes the hole for every user (P5).
2. No `migrateTo`. Parameters (b*, s_lo, s_hi, cadence) are immutable at clone time. The factory registry is deploy-only.

**Placement:** senior, with a permissionless `claimRefill → deposit` passthrough (CII Transmuter.sol:1209-1210). Junior only after a full-wipe re-base. Placement is irreversible once tithe debt exists (:2225-2230). In senior, POL is a last-loss layer (0.2–7 bps of safety). **Its real job is non-running inventory.** Because inventory is pooled, POL is liquidity-subordinated: exiting outsiders take its USDC. Publish free paired inventory ÷ external net claims, never "1 − s".

**Stress behavior:** the capped boost is ≈50–90 bps and arrives one or more epochs late. Free-lane coercion (EX §10.4) makes exit order-independent; neither the tithe nor the auction stops a run. POL never exits and never bids (`noPrivilegedExit`, EX §10.3).

**Interactions:**
- POL is excluded from `awardLenderRevenue` (MAIN PointsSystemV2.sol:250-260). Otherwise it takes 18–67% of the 25K bucket.
- Pre-fill the holder's 10 affiliate slots with excluded sinks (CII Transmuter.sol:293, :1616-1618).
- The LSC stays on gross TVL (CII LSC.sol:119-122).
- POL-backed inventory cannot be drawn into an Aave venue: under O1/D3 the DeploymentVaultAaveV3 template is not listed at launch (CII Transmuter.sol:2275 `drawForVault` serves listed vaults only).

**Tests (with negative controls):**
- **T1** revenue response to inventory, run before any capital is committed;
- T-drain: the bypass is gone;
- T-identity: externals receive (1 − φ)(1 + rφ)R within 1 wei;
- T-flood;
- T-whale;
- T-overflow: 50-year never-exit tithe debt;
- T3 loop gate;
- T-wipe, only if junior.

### 6.4 "Burn MBRN with POL yield": owner decision (D19)

- **It is a buyback.** It conflicts with R13e (MAIN docs/POINTS-ALLOCATION-RESEARCH.md:240), R16e (:563-566) and plan R16 (docs/CURATOR-POINTS-ACQUISITION-PLAN.md:31). R16e's reasoning ("revenue already has owners") arguably does not cover POL's *own* yield, so allowing it is a **new policy**, not a reinterpretation.
- **Cost:** capping the boost at 10% and burning the surplus sends 75% of POL yield to MBRN ($3.0M of $4.0M, flat $10M case), and keeps buying through stress ($0.28M in months 31–36).
- **Risks:** reflexive; sandwichable on a schedule into a market that starts from zero; competes with rebuilding to HWM; makes POL look like MBRN backing, which invites RFV raiders (Rook, Aragon, GIP-150). Sky cut its burn 87% in March 2026.
- **The Tithe Floor cannot burn without an exit path.** Options 2 and 4 below need a separate exit-capable surplus holder (critic #7).

| Use of POL yield | Status |
|---|---|
| 1. Compound up to a hard dollar cap | Default; no ruling needed |
| 2. Above the cap, surplus to the Disco via RevenueDistributor | **A new dividend policy** (a value transfer to token holders, close to a buyback). Needs a surplus holder with a capped yield-skim exit. Owner decision. |
| 3. Tithe to outside lenders | Recommended mechanism (§6.3) |
| 4. Stress: buy exiting lenders' claims at the auction discount | Contradicts "POL never bids". Needs a separate holder. Defer. |
| 5. Burn | Only by a new ruling; only above the dollar cap, never while C_P < HWM, via a rate-limited auction, after an MBRN market exists |

**Recommendation:** no burn. If the owner wants a token link, option 2 is the smaller departure. Label it a dividend.

---

## 7. Lockdrop split: rented vs POL

**Facts:**
- **Rent is cheap and leaves.** Captured yield from a 1-year lock leaves a permanent floor of only 0.05–2.25% of TVL, and costs depositors 100% of their yield (`pol_lockdrop_capture.py`).
- **POL is a sale of MBRN for principal.** Pricing MBRN per $ contributed is a conversion rate, which R9 rejects. MBRN cash-flow value is ≈0.99% of TVL/yr. Selling a 10%-of-TVL floor at 1× fair value means selling 34–50% of post-sale MBRN (5% floor: 20–34%). That is the Olympus/Tokemak pattern: the treasury survives and the token does not.
- **POL earns MBRN holders nothing** unless surplus is routed (§6.4 option 2) or T1 shows inventory creates revenue (0.198·ΔR).

| Lane | Share of raise | What it is | MBRN |
|---|---|---|---|
| **Rent (GLP, §4)** | ~80–90% | User-owned senior units, soft-locked, keep their yield | The fixed 250K bucket, pro-rata $-seconds, forfeitable tail |
| **Long-notice** (optional) | — | User-owned principal with a 6–12-month exit notice | A fixed sub-bucket split pro-rata by $-seconds within the lane. No per-$ multiplier against the rent lane; the sub-bucket size is an owner decision (D2) and disclosed as such. Most of the "non-running" benefit at zero MBRN sale. |
| **Contribute (POL)** | ~10–20% of the raise ($0.3–1.0M at $3–5M). That is 2–5% of TVL only if target lending TVL ≥ $20M, which is not yet stated (D18). | Permanent principal into the Tithe Floor. At φ < 8% the tithe is off: inventory only. | A fixed, capped allocation (not a per-$ price), size TBD (D2), counted in float and dilution; **plain time vesting ≥ 4 years** |

**Corrections applied:**
- **Plain time vesting (POL critic #6, O2).** "Vest only while staked in LtvDisco" is cut. It is a recursive boost: Disco stake earns curator-bucket emissions (MAIN PointsSystemV2.sol:256-257). It would also make the most sell-motivated cohort the first-loss slash asset, and hand it day-one cap votes.
- **Tithe and the rent lane (POL critic #10).** Rent-lane units are ordinary senior deposits, so by default they receive the POL tithe. Protocol capital then subsidizes the cohort that leaves at unlock, on top of its MBRN. Recommend: **the escrow is excluded from the tithe** (POL's φ is computed against non-escrow external stake). Publish tithe cost per $ retained after unlock (D21).
- **Sizing traps.** At E = $20M, P0 = $2M (9.1%) never reaches the ramp under the old rule. Under the corrected rule it compounds, but its share still does not grow (T6). P0 = $10M (33%) dominates for 15+ years. Size POL by inventory and loss role (A* = 0.25–6.75% of TVL), not by the 10% line. A*'s top end exceeds a 5% cap, and any size below 8% forgoes nothing: the owner either accepts POL as inventory only or sizes φ ≥ 10% for the boost (D18).
- **Publish as input to the ruling:** MBRN emitted per $ of permanent floor, for each lane.

---

## 8. Venue-curator MBRN utility

### 8.1 Who has a reason to hold MBRN (corrected)

**Terminology fix (POL critic #4).** In code, `RiskManager` is the emission class for vault curators' settled fees (CII CuratorRegistry.sol:108, :239-242; MAIN PointsSystemV2.sol:283, :311). It is **not** "Disco stakers". "Disco managers" more plausibly means **DiscoVault curators**, whose vault is MBRN-denominated (CII CuratorRegistry.sol:84-88; vaults/DiscoVault.sol). The owner should confirm the terms (D22).

| Group | Code-backed reasons to hold MBRN |
|---|---|
| Disco stakers | Pro-rata revenue (CII LtvDisco.sol:1402-1418, 19.8%); cap-vote weight from time-committed stake (CII DiscoCapVoting.sol:48-69); curator-bucket points with tenure (MAIN PointsSystemV2.sol:250-257; DESIGNED, V2 unwired; D13) |
| DiscoVault curators | The vault asset is MBRN; it opts out of redemption (CII CuratorRegistry.sol:86, :1445). This is the existing template for an MBRN-holding curator, and a paired-key DiscoVault is the natural home for the Disco[paired] seat. |
| Venue (DeploymentVault) curators | **None specific.** Weight is protocol yield paid (R11, :293-313). The skin multiplier reads only the CDT/USDC bond (`_skinMultiplier` :482-484; CII CuratorRegistry.sol:587-599). |

Venue curators receive 69–88% of the 300K curator bucket (≈207–264K MBRN/epoch), which makes them the **largest structural seller**. Nuances:
- They *can* stake in Disco[paired], which their own curator-layer revenue feeds (`servedAssetDenom` is forced to paired: CII DeployFullSystem.s.sol:1516-1519; CuratorRegistry.sol:766-774).
- Their unvested CuratorVestingLedger stack is held involuntarily and is burnable on loss (MAIN PointsSystemV2.sol:320-332 → CuratorVestingLedger.sol:228-261). But the registry hook `_reportLossToPoints` **has no caller** (CII CuratorRegistry.sol:1267); vault-side `reportCuratorLoss` callers do exist (CuratorIncentiveFacet.sol:622; AlignedVaultBase.sol:460).

**Hidden decision (POL critic #5, D23):** if venue curators have no reason to hold MBRN, either shrink their slice of the 300K and pay venue curation more in CDT fees (they already charge fees), or accept them as net sellers. That is an R11 trade-off.

### 8.2 Designs scored

| Design | Mean | Fatal | Verdict |
|---|---|---|---|
| Serve Pledge (MBRN burned per $ shorted, plus stress rebate) | 3.5 | 9 | **Reject.** Anyone can burn pledges for gas; the rebate is stake-for-discount shaped (R17) |
| Conduct Bond (MBRN slashed on liveness faults) | 3.33 | 7 | **Reject the MBRN bond.** Phi trips on `ordinaryRate` and can be induced (CII CuratorRegistry.sol:991-1004; CuratorPhiFacet.sol:169). Keep F2/F4 as unvested-points burns. |
| **Recall Book** (free pro-rata shared-wrapper epochs plus optional MBRN lane) | **4.67** | 4 | **Ship the free book (hardening, no MBRN). Delete the MBRN lane:** insolvent venues get none by O4; for solvent venues O4 calls it mostly redundant, and phi is binary per incident, so it buys nothing (recommendation). |
| Venue Underwriting Seat (Disco[paired] carries venue bad debt) | 4.17 | 6 | **Ship A4 (snipe fix) now. Defer A1** (attribution-steering bribe market as specified) |

**Recall race under O4:**

| Venue state | What priority buys | Mechanism |
|---|---|---|
| Illiquid but solvent | Time only | **Free pro-rata book**, request-weighted, with a reserved slice for RedemptionEngine drains and an LE exemption. An MBRN lane would be redundant: lenders already exit through the Transmuter, borrowers get recalled, and phi is binary per incident (CII CuratorPhiFacet.sol:177), so a partial priority fill avoids $0 of phi. |
| Insolvent | Loss-avoidance ($2K burn against $50–200K dodged in the sim) | **No lane.** Immediate pro-rata loss marking into the wrapper share price plus a withdrawal pause until marked. The hidden game was "exit before the loss is marked". The rate-checkpoint loss gate fires only after mark-down, so it cannot replace the pause. |

**Free book fixes before it ships (pre-mainnet only; wrappers are upgrade-frozen):**
- Allowances backed by escrowed idle, debiting LE and intent draws (CII DeploymentVaultBase.sol:544-629, :894-990).
- TWAP or min-sample instead of a spot snapshot; an Aave flash loan zeroes L_e (CII DeploymentVaultAaveV3.sol:50-55; only if an Aave wrapper is ever listed, moot under D3).
- No mode cliff at τ_in.
- Canonical `venueData` length: the trailing-byte salt makes a private wrapper for $0.001 (CII vaults/DeploymentVault4626.sol:23-29; DeploymentVaultFactory.sol:51).

### 8.3 Recommendation: no new MBRN requirement for venue curators

Their honest MBRN use is the **existing Disco[paired] seat**, made safe.
- **Math:** δ = 0.198. Free-entry depth D* = (δ·R_c − L)/r_m. At $50M AUM and 2% (R_c = $1M), L = 0, r_m = 10%: D* = $1.98M (3.96% of AUM); at L = 10% of R_c, $0.98M. Viable only while L < 0.198·R_c. A1 liability lowers D* by L/r_m and creates no new demand; say so.
- **Not stake-for-discount:** no rate, fee, rank or placement reads MBRN, and the payoff is linear. Residual: a curator with pool share s recovers 0.198·s of its own payments. Bound it by:
  - **mandatory exclusion of the paired key from curator-bucket points** (else it is a recursive boost, O2);
  - keeping allocation-loss slashes out of the Disco cut.
- **Capture:** the core seat directs nothing by vote, so no bribe market forms. Option C (curators voting caps in Disco[X]) socializes losses; hold it until slashing is vote-weighted.
- **Before any A1:** b* counts MBRN by unit, not value (CII LtvDisco.sol:1496-1497), and shortfalls re-cascade into empty tranches (CII Cdp.sol:3374-3414; Transmuter.sol:1000-1010, :1227-1228).
- **Discipline without MBRN (Option 0):** per-unit phi on in-promise shortfall, s_eff = max(0, min(requested, C_v − served_window) − got), replacing the flat 0.05% of AUM per 12h incident. Wire `_reportLossToPoints` for F2/F4 and venue-attributed bad debt; the unvested stack is 3–16× any proposed bond.

---

## 9. Per-group MBRN pitch (all groups)

REAL = code path exists and is wired in deploy. DESIGNED = specified, not built or not wired. VAPOR = no mechanism or rejected. "Must ship" items map to §11.

| Group | Pitch | Status | Must ship to be honest | Two-sentence copy |
|---|---|---|---|---|
| **Lenders** (GLP and organic) | Exit insurance: in stress, bid MBRN for an all-USDC exit at one hourly clearing price; the MBRN is burned. Everyone else gets the same proportional USDC share regardless of order. | **DESIGNED** (EX §10.4; no code) | Open items below; P1 closed; ≈1.0–1.5 KB Transmuter bytes (H3 excluded, EX §10.4); legal read | "In a liquidity crunch, every exit gets the same USDC share of free cash no matter who sends first, and at least half of each new freed dollar joins that shared pool. The rest is sold hourly at one public price for MBRN, which is burned; before this, a bot took it all." |
| Lenders | Disco revenue share as first-loss | Mechanism REAL; value mostly unfunded today. Curator revenue sits under the "USDC" key (CII CuratorRegistry.sol:769-776), and liquidation fees go to the owner (CII DeployFullSystem.s.sol:734). | P4 revenue-key fix plus an integration test; trailing 30-day $/MBRN per asset | "Disco stakers share 19.8% [or 16%, D16] of revenue attributed to their asset, pro-rata, and are slashed first in bad debt. We show the trailing figure, not a promise." |
| Lenders | Cap-vote seat over the assets their USDC backs | REAL (CII DiscoCapVoting.sol:48-69) | P4; cohort concentration panel | "Time-committed MBRN in an asset's Disco votes that asset's supply cap. Raise a cap and your own first-loss grows with it." |
| Lenders | "MBRN lets lenders lower LTV" | **VAPOR / false.** Deposits raise LTV toward the cap (CII LtvDisco.sol:1699-1717) | Never say it | — |
| **Disco risk managers** (Disco stakers) | Pro-rata revenue for first-loss, per collateral | REAL | Fix the G1 backlog snipe on every key at genesis (1-MBRN deposit; CII DeployFullSystem.s.sol:511; LtvDisco.sol:758-771) | "Stake MBRN behind the collateral you understand and earn its share of revenue. You are the first loss after the reserve, so you are paid for being right." |
| Disco risk managers | Curator-bucket points with tenure on Disco revenue | DESIGNED (PointsSystemV2 unwired); **policy open (D13: does O2 supersede plan R1 and the 1.2→2.0 tenure weight?)** | Wire V2; exclude the paired key, POL and the escrow | (withhold until D13) |
| **DiscoVault curators** | Run an MBRN-denominated vault; natural home for the Disco[paired] seat | REAL template (CII CuratorRegistry.sol:84-88) | Owner confirms terms (D22) | "Curate MBRN itself: your vault stakes into Disco seats and earns their revenue share. Same first-loss rules apply." |
| **Venue curators** | Stake in Disco[paired] and earn 19.8% of every curator-layer protocol payment | REAL (snipeable at genesis) | A4 snipe fix; paired key excluded from curator points; P4 (the paired-key junior/senior lender legs park; the Disco[paired] leg delivers via CII RevenueDistributor.sol:932-945 once the Disco is wired) | "The curator layer pays the protocol, and about a fifth [or a sixth at 16%, D16] of that flows to MBRN staked in the paired-key Disco. You know which venues pay, so you can own a share of it." |
| Venue curators | Unvested MBRN burns on provable conduct faults | DESIGNED | Wire `_reportLossToPoints`; per-unit in-promise phi; F2/F4 predicates | "Your vesting MBRN is your track record. Leave phi unpaid or abandon a vault and it burns; serve well and it vests." |
| Venue curators | Fair share of a shared venue in a crunch | DESIGNED (no MBRN) | Free recall book; loss-mark and pause for insolvent wrappers | "When a venue gets tight, every holder gets its fair share each epoch, with no gas race. If it is insolvent, losses are marked to everyone before anyone can leave." |
| Venue curators | Underwriting seat (A1) | DESIGNED, deferred | Value-capped b*, terminal attribution, A3 recovery | (withhold) |
| Venue curators | MBRN priority lane / pledge / conduct bond | **VAPOR** (rejected) | — | — |
| **Borrowers** (honest: weakest group) | MBRN in your asset's Disco holds the LTV ceiling where you borrowed | REAL (Collateral.sol:376-392), but shared and invites free-riding; the floor crossing is itself a step (§4.8) | Floors sized to the supply path; crossing sim both ways | "If your collateral's Disco falls below its MBRN floor, its max LTV falls back and positions can be liquidated without a price move. MBRN staked there holds the ceiling for every borrower on that asset." |
| Borrowers | Revenue hedge on surcharge and undeployed interest | REAL, unverified (small; deployed debt pays 0) | Confirm the surcharge books under the collateral key | "Part of the stress surcharge paid on your asset flows to that asset's Disco. It is a partial hedge, not a discount." |
| Borrowers | Borrower bucket (plan R9 as amended by R13f: 5K/epoch, debt-retired weight; MAIN PointsSystemV2.sol:65 `BUDGET_BORROWER = 5_000e18`) | DESIGNED (PointsSystemV2 unwired) | Wire V2 | "Borrowers earn a small fixed share of each epoch's MBRN for retiring debt into volatility." |
| Borrowers | **Idea to evaluate:** surface the declared-rate notice game. Curator declared-% changes are gated 7 days (`DECLARE_GATE_S`, CII CuratorRegistry.sol:171). Informed borrowers can already lock or refinance around a known pending change. Publish a pending-rate calendar and per-position "rate changes in N days" so every borrower plays it. Any MBRN link would have to pass O2. | **IDEA** (not analyzed) | Confirm in code that segments lock at borrow time; size the edge | — |
| Borrowers | Capped-capacity priority auction | **VAPOR** (rejected, O3) | — | — |
| **MBRN holders generally** | First-loss stake paid with revenue share and cap votes; no buyback; no market at launch | REAL mechanism | Same as the lender rows | "MBRN is the first-loss stake behind each collateral asset, paid with a share of its revenue and a vote on its cap. There is no buyback and no market at launch." |
| **v1 wallets (112)** | None economic | n/a | Post-mortem first if P10 | "v1 MBRN cannot convert to v2, and nothing minted on v1 can reach v2." |

**One-page conflict disclosure:** curators want caps up; the Disco is slashed first; the exit auction burns MBRN. One token cannot be sold as both "insurance" and "≈ Aave".

**Before the lender row can leave DESIGNED.** The 17 exit-critic fixes are applied in EX §10.3; E1–E17 of the earlier draft are retired (E1/E2 disagreed with the final spec). Open items:
- sims S1–S11 (EX §10.8) and the Quint spec for haircut accounting on the stamped CDT reserve (EX §10.4);
- **P1 closure** = EX §10.1 steps 1–3: deposit gates set (bound volume only), H2 always-on for Pool A (stamped shares exit CDT-first in every regime, closing the PoC in and out of stress), and coercion with stamped-CDT reservation while live. P1 counts as closed only when H2 ships and `PocCdtToPairedViaTranche` flips on the DeployFullSystem config (EX §10.7 test 1).

Auction risks to state in the pitch:
- The burn is ≤ d·(1−f)·ΔU: $0–175K per stretch at T = $100M, ≈$0–26K at T = $15M. Small in USD; in MBRN, large relative to emission at launch valuations (EX §10.5).
- Liquid MBRN sits mostly with curators and insiders.
- Coercion alone (f = 1) already ends the race. The auction is a chosen express lane on top, and the "transparent" pitch has to admit that.
- Pool B stays a race.
- It is paid priority redemption on a stablecoin-adjacent facility (legal read).

---

## 10. Complaint pre-emption checklist (polished v2 app)

| Code | Pre-emption |
|---|---|
| C1 whales | Live top-10/100 share; scale-down factor; cohort share of Disco stake per asset; "why no wallet cap" explainer |
| C2 gas / bots | No first-come cap; $1,000 minimum; gas estimate next to expected MBRN; batched settle |
| C3 opaque math | Per-user statement: stream earned, tail vesting, forfeit if exiting now. Formula and addresses published. Founder share disclosed. No APR or price. |
| C4 locks / changed terms | No owner; parameter hash; exit-queue calendar; "if you do nothing" box (stay pooled, never auto-move) |
| C5 points opacity | Program units earn no LenderRevenue or acquisition points (escrow excluded); the GLP bucket is the only pay. Say it on the deposit screen. |
| C6 claim UX | Etherscan guide; no minimum, no auto-stake; reminders (v1 left 20% unclaimed) |
| C7 dump | Liquid claims at D0+30 after the first-market decision; per-second stream; no marketing timed to claim day |
| **C8 wallets** (restored) | Safe/multisig and contract-wallet claim paths tested; warning against CEX deposit addresses (no claim possible); 1271 signatures where needed |
| C9 geo / legal | "Genesis Liquidity Program", never "raise"; geofence with a false-positive appeal path; counsel review |
| C10 ops | Testnet rehearsal including a forced placement failure and the refund path; multisig dry-run; front-end outage drill |
| C11 trust | Post-mortem (if P10); audit; no-conversion proof; P1 fix shipped and disclosed |
| C12 unlock paid in CDT | Settle preview of the USDC/CDT split; "unwind to USDC" helper; plain "cash exit depends on free USDC" |
| C13 haircut / refill | Pending-refill line; refills claimable after leaving |
| C14 basket confusion | Explain "WETH-senior" (or the live basket) in one paragraph |
| C15 organic out-earned program | Show the trailing organic LenderRevenue rate next to the program quote |
| C16 tax | Streamed-MBRN tax notice (jurisdiction-neutral; "consult an adviser"); CSV export of per-second accruals |
| C17 chain choice | State the chain and why; L1 gas vs L2 users is a disclosed decision (D10) |
| C18 counterparty | Name every external dependency of program capital (sUSDS/scrvUSD if in basket, curator venues it is drawn into). No Aave exposure by design (O1; Aave venue template not listed, D3). |
| C19 "you hid the stress" | Dashboard: utilization with and without program USDC, so masking (§4.2) is visible |
| C20 exit coercion | `ExitCoerced` event explainer and FAQ (EX §10.6), once the auction ships |

**Discord combing tags:** code (C1–C20), phase (deposit / withdraw window / claim / post-launch), severity (funds / rewards / friction), resolved yes/no. Look for:
- the uncapped withdraw window and whale bluffs;
- "I got almost nothing" from short locks (366× weight);
- the code-215 mid-window change;
- the auto-stake and <1 MBRN revert;
- the deployer's unclaimable 0.545 MBRN;
- not knowing claims are manual;
- the POL drain and slippage;
- the Feb-2025 staking burn and re-mint (7.38M);
- the docs/code fee mismatch (201 vs 2,051 OSMO);
- takeover fallout, if confirmed.

---

## 11. Launch prerequisites

| # | Prerequisite | Evidence | Gate |
|---|---|---|---|
| **P1** | **Close the CDT → paired 1:1 fee-free path.** `enterVault(CDT, senior)` + `exitVault(PAIRED)` in one transaction, while launch deposit gates are open (CapController cap 0 = unlimited; `setCompositionTarget` never called). It bypasses the `transmute` CDT→paired restriction and the PSM fee. **Program and POL USDC are the inventory drained.** It is the same path the exit-auction adversary used for its flash attack. | **CONFIRMED by forge PoC** on the TransmuterTest fixture: CII test/PocCdtToPairedViaTranche.t.sol @ ef15d946. **Not yet replayed on the deploy config.** | Replay on the deploy config (EX S11); set CapController cap and composition target (EX XD8; these bound volume, they do not close the path); ship H2 always-on for Pool A as specified in EX §10.4; the PoC must return 0 paired for stamped shares (EX §10.7 test 1) |
| **P2** | Revoke MBRN `MINTER_ROLE` from Auction, Staking and v1 PointsSystem. They are granted at CII DeployFullSystem.s.sol:617-621 (MAIN :610-614). Staking and Auction have no mint call site. This contradicts supply-from-zero (R14) and "unearned MBRN never minted", and it is the v1 failure class. | Read | Grant MINTER only to the GLP CappedMinter, PointsSystemV2 and Vesting (Vesting's grant is missing, CII :615-621). Conformance asserts the exact minter set. |
| P3 | Swap v1 PointsSystem for PointsSystemV2 (not in either deploy script; v1 deployed, CII :470), with escrow, POL and the paired key excluded | Read | Deploy sim |
| P4 | Revenue keying: curator revenue under "USDC" (CII CuratorRegistry.sol:769-776; :1235); `submitDeposit` asset check (LtvDisco.sol:666); paired-key lender legs park because `addRevenue('USDC')` reverts (Transmuter.sol:2998; RevenueDistributor.sol:900-917) | Read | Integration test with balance deltas |
| P5 | Delete the `exitVault` any-user bypass (CII Transmuter.sol:1651-1654, :1667) | Read | T-drain |
| P6 | Merged, size-cut Transmuter (EIP-170 red) including materialize-before-mint (MAIN Transmuter.sol:1335-1350) | Known red | `forge build --sizes` |
| P7 | Basket assets live as constructor or instantiate assets (sUSDS/scrvUSD need the 4626 adapter and decimal fix) or the WETH-only fallback accepted (D5) | Read | Deploy sim |
| P8 | Disco LTV floors set per asset before renounce, sized to the supply path (CII LtvDisco.sol:614-617) | Read | Crossing sim |
| P9 | G1 backlog snipe fixed on every Disco key (A4) | Read | PoC |
| **P10** | **Public v1 post-mortem, if the reported Oct 1 2026 takeover is confirmed by the owner** | Reported by research agents; not independently verified | Owner confirms first |
| P11 | Empty-junior routing to senior; junior zombie-supply re-base (only if junior is used) | Read | Tests |
| P12 | SacrificeLedger wired before first stake, after PointsSystemV2 (CII Transmuter.sol:2183-2198; SacrificeLedger.sol:164-170) | Read | Deploy sim |
| P13 | Unlock-cliff model on the deploy config (§4.2); T1 revenue-response; T2–T4 re-run at 0% parked and trust +5–10pp | Not run | Numbers published |
| P14 | First MBRN market decided before marketing (D9) | — | Owner |
| P15 | Fork test plan: real Transmuter, no mocks, balance-delta assertions; forced refund-path rehearsal | — | CI |

---

## 12. Owner decisions (merged, numbered)

| # | Decision | Recommendation |
|---|---|---|
| D1 | Name and framing | "Genesis Liquidity Program"; never "raise" or "≈ Aave" |
| D2 | Size | Target $3M, capped at curator draw capacity, B = 250K, until MBRN trades. 250K is borderline at G5 even at $3M; a $5M cap needs G10+ (§5). Also size the long-notice sub-bucket (if any) and the POL-lane allocation, and count both in float. |
| D3 | **Scope of O1:** does "no Aave" also cover curator venues (DeploymentVaultAaveV3) drawing pooled program or POL USDC? | Apply literally (O1: "any form of Aave rehypothecation is likely bad for us"). Do not list the DeploymentVaultAaveV3 template at launch, so no pooled program, POL or lending USDC can be drawn into Aave. Re-opening needs a new owner ruling, not data alone. |
| D4 | Placement | Senior only. Junior after reserve > 0 plus the zombie-supply and orphan-revenue fixes. GLOBAL_SENIOR after O-GS-1. |
| D5 | WETH-only basket fallback | Accept, with explicit copy; otherwise delay the GLP until sUSDS/scrvUSD land |
| D6 | Lock | Soft lock (20%/7-day queue plus forfeitable tail). If "lockdrop" wording is non-negotiable, one uniform 90-day commit with **no weight** (O2). |
| D7 | Is 120–210 days of masked illiquidity acceptable under R10/R16? | Accept only with the queue cap, draw-capacity sizing and a dashboard showing util with and without program USDC |
| D8 | GLP bucket versus R9 | (a) one-off disclosed genesis bucket with R15 revenue cap; escrow excluded from lender buckets |
| D9 | First MBRN market | Decide before marketing. Default: a small vesting LBA before D0+30 that sells only already-minted, earned MBRN offered by holders. The protocol mints nothing for it (R14; the CappedMinter cap B is unchanged). State who receives proceeds and that none become POL paired with MBRN (v1's drained failure). |
| D10 | Chain; borrowing opens at D0 | Disclose both; borrowing at D0 removes the Disco-backlog race |
| D11 | Valuation row being bet on (L/G/M) | Owner states it. The memo only shows that G5+ is required at $5M. |
| D12 | Program cap-vote weight | Drop the provenance gate (unbuildable). Publish the cohort's Disco share instead, or deliver claims as non-transferable vesting until D0+210. |
| D13 | Does O2 supersede plan R1 (Disco stakers in the curator buckets, ruled 2026-10-02) and the 1.2→2.0 tenure weight (MAIN PointsSystemV2.sol:34)? R1 pays MBRN pro-rata to MBRN stake, the same recursion cut for the paired key; the plan calls tenure "the boost" (plan :217, :415). | Owner call. Recommendation: under O2, drop Disco stakers from the curator buckets (their honest MBRN reward is the 19.8%/16% revenue share). If R1 is kept, record that tenure is exempt from O2 as retention pay (R12), and exclude the paired key, POL and escrow. |
| D14 | Part of the premium in stablecoin (Fluid/Aave Merit pattern) | Not from the program (no treasury); revisit once revenue is live |
| D15 | Empty-junior revenue to senior while junior supply is 0 | Yes (protocol fix) |
| D16 | Disco split: code 20% (19.8% net, CII DeployFullSystem.s.sol:363-365) vs ruling ~16% (R13, plan :28) | **RESOLVED 2026-11-01: 20%** (owner). Code unchanged; the sim (`points_value_flow.py` S9) and research doc now use 20%. Read "[or 16%, D16]" below as 20% / 19.8% net. |
| D17 | POL trigger: share switch (owner's rule, with 8→10% ramp) vs dollar/HWM trigger | Share switch with ramp, `max(φ̄, φ_spot)`, plus T-whale; dollar trigger if T-whale fails. Confirm φ's denominator (§6.3). |
| D18 | POL cap b* = 10% relative; does a senior haircut count as a loss for the HWM gate? | b* = 10%, deploy-blocked by the loop gate (1.1·y < min borrow + PSM fee). Haircut counts; add a tolerance band. **Also:** state target lending TVL and POL size. Below φ = 8% the tithe is off, so either size φ ≥ 10% (the boost the owner asked for) or accept POL as inventory only. |
| D19 | Burn MBRN with POL yield | **No.** It is a new buyback policy. If a token link is wanted, route surplus above a dollar cap to the Disco and call it a dividend (D20). |
| D20 | POL surplus dividend to the Disco | Defer until a surplus holder with a capped yield-skim exit exists |
| D21 | Does rented GLP capital receive the POL tithe? | No: exclude the escrow from the tithe |
| D22 | Terms: "Disco managers" = DiscoVault curators? "Risk managers" = RiskManager class? | Owner confirms; add DiscoVault curators as a group |
| D23 | Venue-curator emission share (69–88% of 300K) | Consider shrinking it toward CDT fee pay (R11 trade-off); otherwise accept them as net sellers with the optional Disco[paired] seat |
| D24 | Recall race | Ship the free book plus insolvent loss-mark-and-pause (O4). Recommend no solvent-venue lane (redundant per O4); owner may re-open it for illiquid-but-solvent venues only. |
| D25 | Option 0: per-unit in-promise phi plus `_reportLossToPoints` wiring | Yes, pre-genesis facet swap |
| D26 | Keep the unvested-points burn on market loss (R12)? | Keep |
| D27–D31 | Exit auction (retired IDs; decided in EX §10.10) | `f` = XD1; edge clause and liveness = XD2+XD4; H3 = XD3 (recommend not adopting); proceeds = XD6 (**recommend** 100% burn in v1, not a buyback since no revenue is spent; no owner ruling yet; alternative a split to free-lane exiters); kill switch = XD9 (one-way `disableLane`, caller a SET-ONCE guardian the owner names, since Governance controls nothing, §4.9). |
| D32 | v1 wallets | No economic recognition; post-mortem only if P10 |
| D33 | Sequencing | No GLP launch before P1–P9 |
| D34 | Legal | Legal read on the GLP and the exit auction before launch |

---

## 13. Top risks

1. **The confirmed CDT→paired path (P1).** Until closed, GLP and POL USDC is exit liquidity for discounted CDT at par, fee-free. It has not yet been replayed on the deploy config.
2. **MBRN is unpriced, with supply from zero.** Fundamental value covers about 3% of the market premium at launch scale. The GLP works only if depositors price growth the program cannot produce alone.
3. **Trust.** If the reported takeover is confirmed, the GLP follows it by weeks; without a post-mortem every complaint becomes C11.
4. **Stray mint authority (P2).** Three contracts hold MBRN MINTER_ROLE in deploy. Every "fixed supply" claim is false until it is revoked.
5. **Core is not deployable.** The Transmuter is EIP-170 red; GLOBAL_SENIOR lives only on MAIN; there is one pre-renounce window for roles and floors.
6. **Masked stress, then a cliff.** In-protocol idle USDC hides illiquidity for the season, and the unwind arms the gate at the tail end.
7. **Revenue wiring.** The "USDC" key, the snipeable Disco key and stranded paired-key lender legs make every yield line false until an integration test passes.
8. **Senior has no cushion.** Reserve 0, Disco empty, junior empty.
9. **Retention.** Expect 55–70% of capital gone within 30 days of the tail end. The GLP buys a bootstrap window, not permanent TVL; POL is the only permanent part, and it is a sale of MBRN.
10. **New-code blast radius.** No owner means bugs are permanent. Mitigations: CappedMinter, capital/reward split, terminal exit, refund path, fork tests without mocks.

---

## 14. Superseded by owner rulings (cut from the drafts)

| Cut | Ruling | Why |
|---|---|---|
| Aave v3 Core sleeve, `AAVE_CAP`, 10% raw buffer as Aave backstop, keeper crank, L2-Aave ban, Aave yield pass-through; listing the DeploymentVaultAaveV3 template at launch | O1 | No rehypothecation. Idle capital stays in-protocol. |
| Premise (d) graded on Aave parking; T4 "senior 60% parked" rows as the headline | O1 | Replaced by the all-in-protocol comparison |
| Usage leg (150K, min-of-samples, U*) | O2, R9/R17 | Variable mint to lenders, not attributable, needed an unbuilt sampler |
| ×1.15 weight for a 90-day hard commit | O2 | A weight boost. A uniform commit with no weight remains possible. |
| POL contribute lane "vest only while staked in LtvDisco" | O2 | Recursive curator-bucket boost; forced first-loss; day-one cap votes |
| Paired-key and lockdrop Disco stake earning curator-bucket points | O2 | Recursive boost (excluded) |
| "Up to 2.0×" tenure copy for Disco stakers | O2 (pending D13) | Withheld until the owner rules whether tenure is a boost |
| Borrower capped-capacity priority auction | O3 | Rejected |
| Any lane for insolvent venues (O4); MBRN lane for solvent venues (recommendation: redundant under O4) | O4 | Free book for solvent venues; mark-and-pause for insolvent ones |
| Draft POL rule r = min(1, b*/φ̄) | O5 | Inverted the owner's direction (forgo-when-small) |
| "Burn MBRN with POL yield" as a ranked option | O5, R16 | Moved to owner decision D19 as a new buyback policy |
| Any per-$ MBRN price for POL contributions | R9 | Conversion rate; fixed capped allocation instead |
| "Disco share 16% is stale, fix the docs" | D16 | A ruling-vs-code divergence for the owner, not a docs fix |
