# Two pegs open at once: risk research for a market-based peg transition

**Date:** 2026-09-28
**Branch:** `claude/cool-knuth-pwllme` (tree = `aa31a3a5` plus docs)
**Status:** RESEARCH. No contract changed. Answers the owner's question of 2026-09-28: *"The rotation won't be able to force people out of the old Transmuter, but it's likely economically dangerous to have 2 pegs open at once, though I'd prefer a smooth market-based transition if possible. Where do our risks lie?"*
**Companion:** `docs/PEG-DECIMALS-O4-AND-ROTATION-DESIGN.md` Part B. §5 below lists what this research changes there.

---

## 0. Verdict

1. **The danger is not "two pegs". It is two par *inflow* doors.** A par inflow door is a Transmuter that accepts its paired asset in at 1:1 for CDT. While both Transmuters accept their asset at par, the protocol is a free swap between the two assets, and the market will leave it holding whichever asset is weaker (a PSM version of Gresham's law). Keep only one inflow door open, and make the old Transmuter outflow-only. Then an overlap is safe, and the migration can be as slow and market-paced as you like.
2. **The door is wider than the swap code suggests (finding F-PAR, §1).**
   - Today any address can move 1:1 in **both** directions with no fee, no LP floor and no Cdp gate, in a single block. It does this by depositing into a liquid tranche and exiting in the other leg.
   - The swap's STEP-1 gate, its utilization fee curve and its STEP-2b floor are therefore **decorative** against a motivated user.
   - This is a live single-peg issue: it is the Maker March-2023 dynamic, with no fee.
   - With two pegs it becomes an **atomic, flash-loan-fundable** drain of the stronger asset.
   - **It must be decided before any rotation design is final.**
3. **Rotating to a different *quote* (for example USD to EUR or a basket) cannot overlap at all** on the inflow side. Two par doors at different quotes are an arbitrage equal to the FX gap, open even with no depeg. Rotating between assets with the *same* quote (USDC to another USD stable) can overlap, provided only one inflow door is open.
4. **Today's levers cannot close a door during a depeg.**
   - The fee is capped at 5% (`MAX_USAGE_FEE`). USDC fell 13% in March 2023.
   - There is no pause.
   - Every swap-economics setter is `onlyOwner` and dies at `renounceOwnership`.
   - The rotation needs a mechanical door-closer that still works after renounce.

---

## 1. F-PAR: every liquid tranche is a free, two-way, same-block par swap

### 1.1 Evidence

The PoC ran on the unmodified tree with forge 1.7.1 and 6-dec USDC. It lived in a scratch test, reproduced in Appendix A, and was not committed.

| Test | Result |
|---|---|
| Control: `transmute(false, 100_000e6)` by a public swapper after 1 USDC of LP arms the floor | **reverts** (STEP-2b `ExceedsUsdcLpFloor`) |
| Same user: `enterVault(0, 100_000e6, [], [], [])` (untranched ⇒ GLOBAL_SENIOR), then `exitVault(..., WithdrawAs.CDT)` in the same block | **100,000.000000 CDT out, fee 0** |
| Control: `transmute(true, 100_000e18)` by a non-Cdp address | **reverts** (STEP-1 `CdtToPairedRestricted`) |
| Same user: `enterVault(100_000e18, 0, …)` then `exitVault(..., WithdrawAs.PAIRED)` in the same block | **100,000.000000 USDC out, fee 0** |

### 1.2 Why it works, and what the design assumed

- **A paired deposit is credited at 1:1** (`Transmuter.sol:1421`). The exit pays the stake in whichever leg the caller picks (`:1868-1888`), and the stake is a *"denomination-blind value claim"* (`:1876-1879`).
- **No minimum hold, cooldown or exit fee exists.** GLOBAL_SENIOR is never in onboarding (`Collateral.sol:395/800`), so `_requireExitPermitted` passes. An explicit senior tranche on a graduated asset behaves the same way.
- **The register relies on a gate that is switched off.** KBD "Tranche capital IS the swap inventory" (`03-KNOWN-BY-DESIGN.md:22-26`) says composition is steered by *"deposit-gating (`cdt_target_ratio` + alignment)"*. That gate is off by default (`compositionLeeway = 0`), no deploy script turns it on, and `setCompositionTarget` is `onlyOwner` and immediate.
- **Even with the gate on, it does not stop the dangerous direction.** When the pool is CDT-heavy, depositing the paired asset *moves toward* the target and is admitted (`_ensureDepositAlignment`, `:3662-3693`).
- **Nothing registers the round trip as intended.** It is not in KBD. The GS design (`GLOBAL-SENIOR-TRANCHE-DESIGN.md §4.4`) inherits it silently.

### 1.3 Consequence with one peg (true today)

**The paired asset depegs to $p < 1$:**
- Anyone can deposit it and take CDT at par, up to the pool's escrow-free CDT, atomically, with no fee.
- The CDT leg of the pool drains into the impaired asset, and the LPs are left holding it. The swap-path comment at `:2081-2084` already accepts *"tranche LPs bear the depeg on swapped-in flow"*. The round trip removes the fee and the floor that were meant to bound that.

**CDT trades above par:** the reverse round trip is an ungated CDT→paired exit. The Cdp-only STEP-1 gate does not hold.

### 1.4 Options for F-PAR (owner decision, Q-F1)

| Option | Effect | Cost |
|---|---|---|
| **P1 minimum hold:** no exit before N blocks or the next epoch after the last entry | Kills the atomic, flash-funded version. The swap still exists across the hold. | Small. Changes LP UX, and needs a per-(user, tranche) timestamp. |
| **P2 leg-switch pays the swap:** an exit in a leg other than the deposit's composition is charged the same `_currentUtilizationFeeWad` and counts against the STEP-2b floor | Makes the round trip exactly as expensive as the swap it imitates. The floor becomes real. | Needs per-position composition tracking. Medium bytes on a contract that is over the size limit. |
| **P3 proportional exits only** (the leg split follows pool composition, `PROPORTIONAL`) | Removes both leg choice and the first-mover run (R-2) in one rule | LPs lose leg choice. A CDT-only LP gets paired back. |
| **P4 register it as intended** | Honest about a par PSM with no fee | Leaves every §2 risk at full size |

**Recommendation: P1 + P3.** It is the smallest change that makes the door as narrow as the design believed it was, and it also fixes R-2. Under N1 this is a bug fix: instance regression, class detector (an invariant that "no same-block enter→exit changes a user's CDT/paired mix beyond fee"), and CI wiring.

---

## 2. Risk register: two Transmuters open at once

Notation: T_A is the old Transmuter (asset A), T_B is the new one (asset B), same CDT.

| # | Risk | Mechanism (code) | Who loses | Severity with both doors open | With T_A outflow-only (§3) |
|---|---|---|---|---|---|
| **R-1** | **Cross-peg drain (Gresham)** | If A < B by more than gas: A → T_A round trip → CDT → T_B round trip → B, atomically, flash-funded (F-PAR). Without T_B, the dumped CDT would have to be sold on the market, where CDT going under par limits the dump. T_B gives it a par exit, so **the second peg removes the market's brake.** | T_A's LPs (their CDT is replaced by A). CDT holders (the backing mix shifts to A). T_B loses its B inventory, so the new peg is emptied as it launches. | **Critical**, bounded only by T_A's free CDT and T_B's B balance | **Closed.** A cannot enter. |
| **R-2** | **Run inside T_A** | `WithdrawAs.CDT` pays the CDT leg first (`:1882`). The first exiters get CDT and the last hold A. `drawForLiquidation` and `repayUserDebt` also drain CDT (`:2679`, `:3008`). | Slow or passive T_A LPs | High once A is under par | **Closed** by forcing PROPORTIONAL exits in WindDown |
| **R-3** | **Quote mismatch** (the new peg has a different quote, e.g. USD→EUR) | Two par doors at different quotes; the arbitrage equals the FX gap and exists at *zero* depeg | Whichever pool holds the dearer asset | **Critical**, continuous | Closed only if T_A's inflow shuts **in the same transaction** as T_B's activation. **No inflow overlap** for a quote rotation. |
| **R-4** | **Peg-book valuation of T_A-bound vaults** | CuratorVault/DeploymentVault NAV, `trackedAum`, `coverageOf` and redemption serving all value A at 1:1 (`CuratorVault.sol:644`, `:1073-1087`). Impaired A still counts as full coverage (borrowers zero-rated against it), full AUM (ranking) and full NAV (the first redeemer exits at par). | Late vault depositors; the protocol, through free-rate coverage | High if A depegs | Unchanged: these are **position** risks and stay with T_A (ruling R4). Needs the A-price breaker (§3 D5). |
| **R-5** | **HP-68 debt-retiring conversions at par** | A liquidation recall converts a vault's A to CDT at par at T_A and burns it against debt. With A under par, the Cdp is repaid at par with impaired money. | T_A's LPs (they receive A for CDT) | Medium; it is the price of liquidation liveness | Keep HP-68, but make it **oracle-floored**. §3 D5 and Q-F4 cover the trade-off. |
| **R-6** | **Telegraphed rotation** | Activation is 14d+2d public (HP-A22). If the market expects A to weaken, T_A's inflow door is a free 16-day put on A. | T_A's LPs | High | Let governance **close T_A's inflow immediately** (§3 D2). Closing inflow is the safe direction, so it needs no timelock. **Opening** keeps TL. |
| **R-7** | **Levers too weak** | Fee cap 5% (`Constants.sol:43`); no pause; `updateOperationalConfig` is onlyOwner, immediate, and dies at renounce (`:3442`) | Everyone during a depeg after renounce | High | The mechanical breaker (§3 D5) works after renounce |
| **R-8** | **Loss/revenue fan-out across generations** (memo B4) | The fan-out key counts T_A's stake at par even though its inventory may be impaired. So T_A LPs keep a full revenue share and a full share of **CDP bad debt**. That is correct for collateral risk. But peg-asset impairment must never enter the fan-out. Today it cannot: there is no mark, and impairment is not bad debt. | T_B's LPs, if someone later adds a mark-to-market | Low | Invariant: fan-out carries only Cdp-originated loss. Add it as a two-sided test (N10). |
| **R-9** | **CDT's own price during overlap** | Cdp debt valuation uses the CDT oracle when it is safe, else `creditPriceSnapshot`, else the peg (`Cdp.sol:6200-6225`). If CDT trades off-par during a messy overlap, LTVs move for every borrower. | Borrowers near the threshold | Medium | A calmer overlap (one inflow door) keeps CDT at par |
| **R-10** | **Split liquidity / seeding** | Cdp peg-debt borrows and redemptions need B inventory in T_B. A thin T_B reverts `InsufficientPairedBalance` (`:2057`). | Borrowers and lenders (liveness, not loss) | Medium | The minimum-inventory gate (HP-64c) plus the migration gradient (§3 D4) |
| **R-11** | **Wiring blind spots** | CapController counts T_B's CDT as "external". Points and LQ bids for T_B are silently lost. A shared SacrificeLedger reverts T_B's slashes. | Peg-control math; T_B's LPs | Medium | Already covered by memo §B2 (router or per-peg redeploy) |

---

## 3. Design for a smooth, market-based transition

Principle: **never force people out, never let the weak asset in.** The market sets the pace of migration. The protocol sets only which way assets may flow.

| # | Mechanism | How it works | Why it is market-based |
|---|---|---|---|
| **D1** | **Asymmetric doors in WindDown** | At activation T_A becomes *outflow-only*. These are blocked: `enterVault` with paired funds, public paired→CDT `transmute`, and (with F-PAR fixed) any leg-switch that brings A in. These stay open: exits, `claimRefill`, `untoggleLqBid`, and CDT→A where it exists today. | Holders leave when they choose. Nobody is forced out, and nobody can make T_A buy A. |
| **D2** | **Close inflow fast, open slowly** | Governance may put T_A into *inflow-closed* **immediately** as soon as a rotation is proposed (a safe-direction action, like a fee cut). Activating T_B keeps TL + GOV + CAP (HP-A22). | Removes the 16-day free put (R-6) without adding an admin lever that can cause loss |
| **D3** | **Pro-rata exits in WindDown** | T_A exits are PROPORTIONAL only (F-PAR option P3, scoped to WindDown if you don't want it globally) | No run (R-2). Every T_A LP takes the same A:CDT mix. |
| **D4** | **Migration gradient instead of a date** | Revenue is already split by capital at risk (memo B4), so yield follows stake. Add points and a revenue boost for T_B stake during a window. Optionally let T_A move to WindDown **automatically** when T_B's inventory passes X% of the two combined. | Timing is set by where LPs actually put money. T_B's inventory is earned, not decreed (HP-64d). |
| **D5** | **Oracle depeg breaker, per Transmuter, mechanical** | If the paired asset's oracle price falls below 1 − band (e.g. 0.99 on a TWAP), then **every** A→CDT path on that Transmuter shuts automatically, including HP-68 recalls (Q-F4). It reopens automatically on recovery. This is GHO's `OracleSwapFreezer` precedent (`RESEARCH-STRUCTURAL-TAX-COMPARISON.md:94`). It works after renounce. | Price-triggered, not governance-triggered. Answers R-4, R-5 and R-7 for the single-peg case too. |
| **D6** | **Quote rotations: no overlap** | For a quote change, D1 happens **in the same transaction** as T_B's activation. Outflow from T_A stays open indefinitely. | The FX gap (R-3) never gets a window |

**D5 has a real cost: liquidation liveness.** If A→CDT is shut, a liquidation that recalls an A-denominated vault cannot convert A to CDT at the Transmuter. There are two resolutions:
- **(a)** The recall falls back to selling A on the market through the liquidation queue, at market price. That is correct pricing, but it needs a route.
- **(b)** HP-68 conversions stay open below the band at oracle price rather than par, which breaks R1 (always 1:1) for that one path.

(a) keeps R1 intact. **Q-F4.**

---

## 4. Answering "can we avoid 2 pegs open at once?"

- **Yes for inflow, no for outflow, and outflow is not the danger.** Under R4, positions in T_A must stay exitable, so T_A is "open" for as long as anyone holds a position there.
- With D1 + D3 + D5, what stays open is only outflow at par. At worst that hands the market A at par for CDT, and only when A is richer, which is harmless to T_A's LPs.
- The economically dangerous state (two inflow doors at par) exists for **zero** blocks if D1 fires in the activation transaction. D2 lets inflow close earlier still, when the market has seen the rotation coming.
- **F-PAR must be fixed first.** Otherwise "outflow-only" is not enforceable: a leg-switching round trip is an inflow door that does not look like one.

---

## 5. Changes this makes to `PEG-DECIMALS-O4-AND-ROTATION-DESIGN.md` Part B

| Memo section | Change |
|---|---|
| B4 "Blocked in WindDown" | Add: `enterVault` with **any** paired funds, and any leg-switch exit that brings A in (after F-PAR). Exits are forced to PROPORTIONAL (D3). |
| B3 activation | Add D2: immediate governance-only "inflow-closed" on the incumbent. For a quote change, D1 runs in the activation transaction (D6). |
| B4 / HP-68 | Make it subject to the D5 breaker (Q-F4). |
| B7 rows | **HP-A25**: the D5 breaker band and oracle source (CAP: code-constant band; oracle failure fails *closed* for inflow). **HP-A26**: immediate inflow-close (safe direction; states why it needs no TL). |
| New prerequisite | F-PAR fix (P1 + P3), before W8 |

---

## 6. Questions for the owner

| # | Question | Default |
|---|---|---|
| **Q-F1** | F-PAR: fix it (P1 + P3), or register the same-block par round trip as intended? | Fix it, P1 + P3 |
| **Q-F2** | P3 (proportional-only exits) globally, or only in WindDown? | Only in WindDown, plus P1 globally |
| **Q-F3** | D5 breaker band and oracle | 1% on a 30-minute TWAP; oracle failure closes inflow |
| **Q-F4** | During a breaker trip, liquidation recalls of A-vaults: (a) market sale through the liquidation queue, or (b) HP-68 at oracle price? | (a) |
| **Q-F5** | D4 automatic WindDown threshold X% | 60% |
| **Q-F6** | Are quote rotations (USD→non-USD) in scope, or only same-quote asset rotations? | Both, with D6 for quote changes |

---

## Appendix A: F-PAR PoC (scratch test, not committed)

It extends `test/TransmuterPairedDecimals.t.sol` (6-dec USDC, CDT 18-dec, `usage_fee` 1%). It runs with `forge test --skip test/CuratorAprRate.t.sol --match-test test_scratch -vv`. Both tests PASS on `aa31a3a5`.

```solidity
contract ScratchParBypass is TransmuterPairedDecimalsTest {
    function test_scratch_gsRoundTripIsFeeFreeFloorFreePar() public {
        _enter(ALICE, 500_000e18, 0, GS, 500_000e18);   // CDT LP
        _enter(BOB, 0, 1e6, GS, 1e18);                  // arms the STEP-2b floor
        vm.startPrank(SWAPPER);
        usdc.approve(address(tr), type(uint256).max);
        vm.expectRevert();
        tr.transmute(false, 100_000e6, SWAPPER);        // control: floor blocks the swap
        vm.stopPrank();
        uint256 cdt0 = cdt.balanceOf(SWAPPER);
        _enter(SWAPPER, 0, 100_000e6, GS, 100_000e18);  // same USDC as an untranched deposit
        _exit(SWAPPER, GS, tr.userTranches(SWAPPER, GS, false), Transmuter.WithdrawAs.CDT);
        assertEq(cdt.balanceOf(SWAPPER) - cdt0, 100_000e18); // par, fee 0, same block
    }
}
contract ScratchParBypassReverse is TransmuterPairedDecimalsTest {
    function test_scratch_cdtToPairedViaGsIsUngated() public {
        _enter(BOB, 0, 500_000e6, GS, 500_000e18);      // USDC LP
        vm.prank(ALICE); cdt.approve(address(tr), type(uint256).max);
        vm.prank(ALICE); vm.expectRevert();
        tr.transmute(true, 100_000e18, ALICE);          // control: STEP-1 gate
        uint256 u0 = usdc.balanceOf(ALICE);
        _enter(ALICE, 100_000e18, 0, GS, 100_000e18);
        _exit(ALICE, GS, tr.userTranches(ALICE, GS, false), Transmuter.WithdrawAs.PAIRED);
        assertEq(usdc.balanceOf(ALICE) - u0, 100_000e6); // ungated CDT→USDC at par
    }
}
```

Output: `CDT out for 100k USDC in (same block): 100000000000000000000000` and `USDC out for 100k CDT in (same block): 100000000000`.

**Limits of this evidence:**
- The PoC uses `collateral_contract = 0` and the default `compositionLeeway = 0`. With the Collateral wired, `isAssetInOnboarding(GLOBAL_SENIOR)` is false (`Collateral.sol:800`), so the path is the same. That was **read, not run** on the full deploy.
- The flash-loan-funded cross-peg version (R-1) is **not yet demonstrated** end to end. It needs two Transmuters, which the O4 work will make testable. It is the first test I would write under W8.
