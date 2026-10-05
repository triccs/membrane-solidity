# Recall Coverage Dataset — Research Data Spec

**Date:** 2026-10-03 (draft, @Trey) · completed 2026-10-04 · chain facts of dataset release 0.2.0 and the gate 1
`tier = raw` run folded in 2026-10-04 · **Repo basis:** `membrane-solidity` master `32056e97`
**Status:** 🔴 **NOT RATIFIED** — data and research spec only. No contract, test or deploy script changes.
Every Membrane-mechanism claim cites `file:line` at `32056e97`. Line numbers in `Cdp.sol`,
`LiquidationEngine.sol`, `CuratorVault.sol` and `Transmuter.sol` drift; the function name is the stable anchor.
**The calibration target is membrane-app's oct10 census (TypeScript, branch `evm-migration`). The draft's
"backtest v5" code was not found. The owner's raw E1 pull is committed at `research/recall-dataset/inputs/oct10/`**
— see §8.1 and OQ-14. Chain facts cite the block-pinned tables of release 0.2.0 as
`research/recall-dataset/data/chain/<event>/<table>` (pulled 2026-10-04; each table's sha256, block range and
endpoints are in that event's `provenance.json`).

---

## 0. Read this first — what the completion changed

Grounding the Oct 3 draft in the contracts and the owner's rulings changed the facts below. Items 1–6 change
the draft's thesis. Items 7–12 change what an article or a curation input can claim. The owner's answers of
2026-10-04 are folded in (Appendix A, rows A39–A46). What the dataset's live chain pulls and audits established
(release 0.2.0, `research/recall-dataset/data/RESULTS.md`) is folded in as facts with their table citations
(Appendix A, rows A47–A61). They change no design decision. Two rules changed to fit them: gate 1's tolerance
at `tier = committed` (§8.2, A56) and the §7.1 enums (A57). Gaps the build exposed are defined only where the
code or the arithmetic decides them (A58, A59). The EV-3 end rule is unchanged; read on chain, it does not
resolve, and it needs a call (MQ-7). Appendix B lists repo defects found on the way.

Two code bases are in play. **master `32056e97`** is the dataset baseline. The **Carry branch**
(`feat/curator-incentives-integration` @ `236cdf97`) holds the current Carry design: fee-free recall, the
curator bond and lender bridge, and a stress surcharge. It forks from master on 2026-09-08 and lacks master's
2026-09-17/19 liquidation changes (B18). It has no 96% class: it caps every asset at 90% and lists sUSDS and
scrvUSD at 88% / 86% with a 4%/8h window. So a `return_leg = carry` line runs master's liquidation path and
listings with the Carry branch's return leg, bonds and rates (§3.3). No branch holds that combination yet.
Every Membrane line names the base it models.

1. **No 8h window at the 96% line, by design.** On master, the launch USD collaterals carry the **no-delay**
   cap (96%, delay buffer 0), owner ruling 2026-09-17 (`script/DeployFullSystem.s.sol:256-271`;
   `contracts/Collateral.sol:424-432`). Owner (2026-10-04): a delay at high LTV cannot be offered safely
   because the keeper fee is too low. On record: at a 96% cap a 4% window puts the immediate threshold at
   99.84% LTV, a 0.16% keeper buffer (`specs/CAPITAL_LOSS_SURFACE.md:296-303`), and the delayed-mode keeper
   ramp is measured from that threshold (`LiquidationEngine.sol:1821-1823`). Recall and sale happen in the
   **same transaction** at the first keeper call past max LTV. The 8h story lives in the delayed class: in code
   an **autonomous listing** gets the 8h timer (`Collateral.sol:348,358`), as the owner recalled (2026-10-04),
   and so does an owner-listed segment at cap ≤ 90%. Autonomous caveats:
   - M ≤ 40% for the first 90 days.
   - On master the keeper ramp is 0 below T = 1.95·M. The owner's 2026-09-17 fee ruling would pay from M. It
     is built off master and not merged (OQ-1).
   - The ruled "no delay inside the onboarding window" (Ruling E) is not built. By ruling, the 8h window
     applies only after graduation.
   - The owner's 2026-09-19 design lets a Disco bootstrap vote set the listing's cap, which could make it
     no-delay (not built, `specs/CAPITAL_LOSS_SURFACE.md` SCI-A1).

   See §3.1 and B12.
2. **Recall is not a per-minute stream, and a partial recall mid-window is thrown away today.** Recall runs
   once inside each keeper `Cdp.liquidate` call. In the delayed class a mid-window recall that neither cures
   nor leaves the post-recall LTV above the immediate threshold is **rolled back** (`TimerActive`,
   `LiquidationEngine.sol:1690`), on both code bases. **Owner direction (2026-10-04), verbatim: "This shouldn't
   roll back if we want users to pay less out of their collateral."** It is not a ruling: not built, not
   scheduled, keeper pay open (OQ-2). A selling call that would raise the LTV also reverts, and its recall rolls
   back with it (`LiquidationRaisedLtv`, `Cdp.sol:2474-2500`). The owner keeps the check as a safety check but
   has not ruled on that rollback. Committing the recall alone, with no sale, would keep the check and follow
   the OQ-2 direction (OQ-12).
3. **Missing the cure by $1 sells about 43% of the collateral at the 96% line.** If the vault returns enough
   to bring LTV back to the max LTV M, nothing is sold. If it returns even $1 less, the engine does not sell
   just enough to reach M: it sells until LTV is 3 points lower (B = 93% for a 96% line).
   - At high LTV, selling collateral is a weak way to lower LTV. Each $1 of collateral sold repays $1 of debt,
     but the position also loses that $1 of collateral. So the debt above 93% of the collateral falls by only
     7 cents (1 − 0.93).
   - To remove $30,000 of that excess on $1,000,000 of collateral, the engine sells about
     $30,000 / 0.07 ≈ $429,000, or 43% of the collateral. At an 88% line each dollar sold removes 15 cents, so
     the sale is 20%.
   - The same $30,000 recalled from the vault repays the debt directly and sells nothing.
   - Fees leave the position at 94.4–95.6%, not 93%. The 3-point gap was sized on ETH/BTC data at a 90%
     ceiling and never re-checked for 96%. And 93% is not a borrow limit on master (OQ-16).

   Owner (2026-10-04), verbatim: "I dont understand this but it sounds wrong, like something we need to fix.
   Likely related to #2?" This is direction, not a ruling (OQ-15, options F1–F4). **Answer to "Likely related
   to #2?": partly.** Both concern a recall that falls short of the cure amount. In #2 the short recall is
   thrown away, but only during an 8h window, and the 96% launch collateral has no window. In #3 the short
   recall is kept, but the sale still aims 3 points below the line. So fixing #2 does not touch the 43% sale.
   Only a change to the restore target does (OQ-15, F1–F3). F4 adds room before the first breach but leaves
   the sale as it is.
4. **The recall venue is a `CuratorVault`, and the return leg depends on the code base.** Recall walks the
   vault's CDT buffer → idle USDC → its withdraw queue (normally `DeploymentVault`s over external venues), then
   converts USDC to CDT. **Owner (2026-10-04), verbatim: "There should be no Transmuter fee on the way back."**
   The Carry branch does this for the `CuratorVault`'s recall conversion (`retireForVault` +
   `convertRecallForVault`, fee-free). Master still pays the 1–5% usage fee. On both, each DV still pays the
   public fee when it pre-converts half its buffer to CDT (§3.3). No code base has a DEX leg, and
   `specs/AUTONOMOUS_COLLATERAL.md` §11.8.3 rules one out. The owner (2026-10-04) describes one for a non-USDC
   deployed asset. That conflict is OQ-17. Today such an asset cannot be deployed through a DV (B3), and on
   master a `CuratorVault` over it returns only its CDT buffer. Model the DEX leg only as the counterfactual
   `dex_nonusdc`. Pendle and DEX exits otherwise model **incumbent legs and Membrane's collateral sale**.
5. **Recall is per position, first-come.** It follows who is being liquidated (owner: reasonable). Each breached
   position draws up to `min(claim, its full debt)` in keeper-call order (`CuratorVault.retrievableCdt`,
   `CuratorVault.sol:1398`). Only losses are pro rata.
6. **No bond pays a borrower's negative spread, but bonds exist.** The Carry design keeps two curator-funded
   pools per paired `CuratorVault`: an **ordinary bond** (≥ 0.05% of tracked AUM) that pays φ charges and is
   slashed on realized venue loss (pro rata in code, B17), and a **lender bridge** (≥ 14 days of carry) for
   lender-yield shortfalls, whose vault debit is not wired (`specs/SPEC_MAP.md:623-625` @ `236cdf97`). Master has
   neither on `CuratorVault`. An earlier version of this spec said "bonds were dropped"; that copied a
   2026-09-06 board line, likely superseded by the 2026-09-11 paired-bond rulings (B19). The draft's "curator
   bonds pay first" is replaced (§14, OQ-5, OQ-11).
7. **E1 barely touched USD loops on Aave:** Aave priced USDe and sUSDe from capped feeds, so USDe-family
   collateral saw only a handful of liquidations (3 events, $39.9K per kaskad, confirmed on chain; 2 accounts,
   $19.9K in the membrane-app census). On Morpho one USD-loop market breached: sUSDe/USDT at LLTV 91.5%,
   2 liquidations, 199,951 USDT repaid, no bad debt (MQ-7, answered; §5).
8. **In E4 the PT spot fell 2.45% by the last manipulation and 2.93% at its low, but the oracle had moved only
   −0.54% at the first liquidation** (read on chain). The 19 borrowers liquidated sat at health factor
   1.0053–1.0238 at t0 (§5).
9. **Covered deployed debt accrues 0% on both code bases.** The 2026-09-06 charge `max(0, a − o_v)` is not built
   anywhere. On the Carry branch, undeployed debt also pays a stress surcharge while the Transmuter is ≥ 90%
   used and lenders were recently under-served. Every Membrane line runs every rate scenario its code base
   allows (§4.6).
10. **The shipped flagship rule vaults are CDT-denominated and cannot host recall.** Curation inputs apply to
    new USDC rule vaults and to Disco backing (§1, §10 P2).
11. **Near the 96% line, partial liquidation can lock up.** The monotone check plus the keeper ramp and
    `liqFee` block every partial sale of a no-delay position above about 97.5% LTV, even at zero sale
    discount, until LTV reaches 100% (OQ-12). The owner keeps the check.
12. **The draft's harness was not found. The spec calibrates on membrane-app's oct10 census instead.**
    The census is TypeScript (`lib/position-sim/curePath.ts`, `scripts/build-evidence.ts`, branch
    `evm-migration` @ `28c674d`). The draft's "backtest v5" code is in no repo. "v5" survives only as a UI stamp. The census
    credits no recall and applies a 4%/8h window to every asset. The owner's raw E1 pull is committed at
    `research/recall-dataset/inputs/oct10/` since 2026-10-04. The census re-run on it reproduces `evidence.json`
    byte for byte, and gate 1 passes at `tier = raw` on 2,350/2,350 rows (§8.2). No TheGraph user-base script
    exists; release 0.2.0 builds positions from chain instead (§8.1, OQ-14).

The biggest open decisions are **OQ-15** (the restore size at 96%), **OQ-2** (whether a partial recall commits,
and who pays the keeper for it) and **OQ-5 / OQ-11** (bond slash pro rata or first-loss).

---

## 1. Purpose and users

One dataset measures how much of a position its venue can return before Membrane sells collateral, during
the events where that matters. It is the data layer under the exit forecaster's recall-covered vs exposed
split.

It has three jobs:

- **Win loopers now.** Free, wallet-connected forecasts and replays show a looper what their venue returns
  in a crisis. The wallet is the contact record.
- **Run early curation.** Curators are assumed to arrive only above a TVL threshold (OQ-6), so early
  curation is autonomous vaults and models. HP-58 (`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:369`) names three
  automated curation surfaces: deployment-vault rotation templates, the tranche/LQ wrapper vault, and Disco.
  This data feeds two of them and one owner step:
  - **Rule vaults** (automated rule-based vaults, HP-55) over deployment venues. Every parameter is fixed at
    construction (`contracts/vaults/rulevaults/RotationStrategist.sol:8-31`), so this data picks each new
    rule vault's venue set, cadence, max shift and per-venue caps.
  - **Disco backing**, which sets each collateral's target max LTV (`Collateral.targetMaxLTV` →
    `LtvDisco.queryAverageLTV`, `Collateral.sol:523-563`; curated `DiscoVault.openBacking`,
    `contracts/vaults/DiscoVault.sol:451`). This data's safe LTV is a Disco-backing input per collateral.
  - **The owner's pre-renounce coverage allowlist** (a manual owner step, not an HP-58 surface;
    `DeploymentVaultFactory.registerCanonicalCoverageVault`, `:241-252`).

  There is no per-venue LTV parameter: safe LTV is per (collateral, `CuratorVault`) in the forecaster and per
  collateral in Disco. The global ceilings are 90% and 96% (`contracts/lib/Constants.sol:23,32`). What
  "models" means operationally (an off-chain model running a `DiscoVault` or a `CuratorVault` allocator) is
  OQ-13.
- **Compound after launch.** Recall outcomes, forecast intent and the autonomous vaults' track record are
  first-party data that ratings providers cannot collect.

The data is a funnel: no paywall, no API product.

| User | Decision | What the data gives them |
| --- | --- | --- |
| Loopers (paying; marketed to first) | Which venue and LTV for a USD loop; whether to move it off Aave or Morpho | Recall-covered vs exposed split on their wallet; replays of their loop through past events |
| Autonomous curation (internal) | Constructor parameters of new rule vaults; Disco backing per collateral; coverage allowlist inputs | Recall outcomes by `CuratorVault`, external venue, position size and window class; safe LTV |
| Curators (after the TVL threshold) | Which venues to list, at what parameters | The same data, plus the autonomous vaults' track record and aggregated demand |

The TVL threshold is a **go-to-market assumption, not a protocol gate**: listing is permissionless, and the
only TVL-like constant is the bond-free AUM tier `BASE_CAP = 100_000e18` per vault
(`contracts/CuratorRegistry.sol:130`) on master. On the Carry branch a paired `CuratorVault` has no bond-free
tier (§4.4).

**Loopers** here means same-denomination positions: USD-yielding collateral against USD debt. The incumbent
shape is a recursive loop (for example sUSDe collateral, USDC debt, re-bought). The Membrane shape is a
**carry**: USD collateral C, CDT debt D taken as peg debt (delivered as USDC,
`Cdp.increaseDebt(..., pegDebt=true)`, `Cdp.sol:1882-1898`), and deployed principal P ≤ D deposited through
`CuratorAllocator` into a coverage-eligible `CuratorVault` registered on the position (max 3,
`Cdp.registerDeploymentVenue`, `Cdp.sol:3220-3297`). Recall reaches only P. A Membrane position that swapped
its CDT into more collateral has P = 0 and nothing to recall. Every cell reports P/D.

---

## 2. Terms and symbols

One symbol per quantity. Bare "coverage" and bare "window" are banned in this spec: both collide with repo
names.

| Symbol / term | Meaning | Repo name / source | Do not confuse with |
| --- | --- | --- | --- |
| C, D, L | Collateral value (USD), CDT debt (USD at CDT = $1), LTV = D/C | CDP gate uses raw D/C (`CdpInternal.sol:323-330`) | Engine's credit-price-scaled LTV (`Cdp.sol:5170-5171`), differs when CDT ≠ $1 |
| L′ | Post-recall LTV at a call | `LiquidationEngine` Step 2 reads after Step 1.5 | venue liquidity (Λ) |
| M | Max LTV = the liquidation line (value-weighted) | `avgMaxLTV` / `currentMaxLTV` | draft's "liq_LTV" (same quantity; dropped) |
| B, g | Restore target of a partial sale: B = M − g; g = 0.03 absolute. **Not a borrow limit on master**: `increaseDebt` and `withdraw` check D/C ≤ M (`Cdp.sol:2008,1852`; OQ-16). Only the sale target and the recall-only fee base read B | `max_borrow_LTV`, `BORROW_LTV_GAP = 3e16` (`Constants.sol:34-39`) | draft's "borrowable_LTV" (dropped: B is not what a borrower can borrow) |
| w | Per-asset delay buffer: 0 (no-delay class), 0.04 (owner-path volatile), 0.95 (autonomous listing) | `max_threshold_to_delay` (`Collateral.sol:50,348`; `DeployFullSystem.s.sol:254`) | the draft's constant "1.04" |
| T | Immediate threshold T = M·(1 + w) | `LiquidationEngine._immediateThreshold` (`:2554-2557`) | draft's "hard trigger" |
| W | The protocol delay: 8h, counted from the **arming call**; 0 in instant mode | `_liquidationDelay`, constructor arg `8 hours` (`DeployFullSystem.s.sol:199`) | onboarding window (90d), exclusion window (14d), `breach_to_sale_s` |
| `breach_to_sale_s` | Measured time from breach to the selling call in a replay (null when cured) | this spec | W |
| P | Deployed principal the position can recall (owner's claim in the `CuratorVault`) | `CuratorVault.depositPrincipal`, `retrievableCdt` (`:1398-1404`) | CS-1 carry coverage (`coverageOf`) |
| E_t, E | E_t = CDT recalled at keeper call t, net of the Transmuter fee. E = Σ committed E_t over the replay (all episodes, §4.1) | `LiquidationEngine` Step 1.5 balance delta (`:1474-1513`); e_v = the part of E_t delivered by `CuratorVault` v (§4.2) | the draft's E_v(W) |
| R_cure | Cure amount: D − M·C | recall-only lane (`LiquidationEngine.sol:1623`) | — |
| R_liq | Collateral-sale target that restores LTV to B | `_getRepayQuantities` (`:2663-2737`) | — |
| X | Exposed slice: debt repaid by selling collateral at a call | — | fees (reported separately) |
| RC | Recall coverage: share of the episode's liquidation repayment funded by recall | *new term* | CS-1 coverage, bond coverage |
| Λ | Liquidity left at an external venue in a block (start or end) | §6.3 | L′ |
| `CuratorVault` | ERC-4626 vault that holds P and is the recall venue | `docs/GLOSSARY.md` | "curator vault", "yield venue" |
| `DeploymentVault` (DV) | Wrapper that deploys a `CuratorVault`'s USDC into one external venue | variants `DeploymentVaultAaveV3`, `…4626`, `…YearnV2`, `…USDe` | — |
| External venue | Aave v3 reserve, MetaMorpho / Euler / Vault V2, sUSDe, Pendle market | — | the `CuratorVault` |
| Exit model | Off-chain model of what a venue returns (was "exit adapter") | on-chain counterpart: each DV variant's `_venueLiquid()` (`specs/AUTONOMOUS_COLLATERAL.md` §11.8.1) | oracle adapters (`contracts/oracle/`) |
| Return leg | How recalled USDC becomes CDT: `master` (public `transmute`, 1–5% fee), `carry` (fee-free `retireForVault` / `convertRecallForVault`), `dex_nonusdc` (counterfactual). The `replays.return_leg` value also names the code base a line models (§3.3) | §3.3 | the `transmuter_state` table (§7.1) |
| Rule vault | Automated rule-based vault (HP-55), parameters immutable | `contracts/vaults/rulevaults/` | "Omakase selection" (human tier, HP-60) |
| oct10 census | The external harness: membrane-app `lib/position-sim/curePath.ts` + `scripts/build-evidence.ts` at `evm-migration` @ `28c674d`. No version numbers; the draft's "v5" is a UI stamp (§8.1) | external, §8.1 | P0…P3 |
| P0…P3 | Build phases of this dataset (draft's "v0"…"v3") | this spec | harness versions (none exist) |
| EV-1…EV-4 | Events (draft's E1…E4; same order). EV-4s = E4's synthetic repricing path | this spec | informal adversarial labels "E4–E8" in `specs/CAPITAL_LOSS_SURFACE.md` |
| Cell | One scored unit, keyed by `cell_key` (§7.1) | this spec | — |

The text keeps the draft's E1–E4; tables and data use `EV-1`…`EV-4`.

---

## 3. The mechanism the dataset measures (grounded)

### 3.1 Window class and M

The class is fixed at listing by the immutable LTV cap (`Collateral._noDelay`, `Collateral.sol:424-426`). A
position never mixes the two classes (`Collateral.sol:789-792`). M itself is the Disco-voted target. It falls
back to `temp_ltv` during an autonomous listing's 90-day onboarding window, while no Disco oracle is wired, and
while the Disco pool is below its supply floor. It is clamped to the cap and glided ≤ 5pp per 14 days
(`Collateral.sol:522-563`; `LtvDisco.sol:1701-1723`). Launch listings have no onboarding window.

| Class | Listing | w | W | M range to run (MQ-5) | Assets today |
| --- | --- | --- | --- | --- | --- |
| **No-delay** | cap > 90% (≤ 96%) | 0 | **0**: recall and sale in the first keeper call past M | bootstrap `temp_ltv` (sUSDS 88%, scrvUSD 86%) and the 96% cap | sUSDS, scrvUSD listed at cap 96%. syrupUSDC configured the same, not listed while its supply cap is 0 (`DeployFullSystem.s.sol:247-248,1119`) |
| Delayed, owner path | cap ≤ 90% | 0.04 by convention | 8h from arming; T = 1.04·M | 86% and the 90% cap | WETH placeholder (`:272`, temp 80%), ATOM (core script) |
| Delayed, autonomous | `maybeOnboard`, cap 90% default | 0.95 | 8h from arming; T = 1.95·M. Above 100% for M > 51.3%: no practical immediate threshold, and the keeper ramp (measured from T, `LiquidationEngine.sol:1821-1823`) is 0 at every LTV below T, so the keeper gets the stipend only; an insolvent position only arms the timer (B12) | ≤ 40% (`temp_ltv`, `MAX_STARTING_LTV`, `Constants.sol:189`) for the 90-day onboarding window, then glided ≤ 5pp/14d toward the Disco target (≤ 90%; 86% at the earliest about day 219, 90% about day 230) | Any autonomously onboarded asset (`Collateral.sol:348,358`). A USD token qualifies if it is not already wired (`Cdp.sol:1132-1135` blocks sUSDS and scrvUSD; syrupUSDC is open while its launch listing is skipped), passes the fee-on-transfer probe, and has a Uniswap V3 TWAP route to USDC/USDT/DAI/WETH (`LtvDisco.sol:3074-3099,3135-3143`). No asset-type or Pendle gate in code. Collateral is locked for 90 days (`Cdp.sol:1747`); borrowing is capped at the Transmuter tranche stake (`Collateral.sol:841-855`). Ruling E (no delay inside the window, 2026-08-16) is not built (`docs/DISCO-FAMILY-KEYING-DESIGN.md:202`) |
| Undetermined | not listed | — | — | run all three classes | sUSDe, PT-sUSDe, PT-reUSD (no deploy-script listing) |

Why no delay at the 96% line (owner, 2026-10-04): a delay at high LTV cannot be offered safely because the
keeper fee is too low. At a 96% cap a 4% window leaves a 0.16% keeper buffer before insolvency
(`specs/CAPITAL_LOSS_SURFACE.md:296-303`; `Collateral.sol:64-68`), and the monotone check would lock partial
sales above about 97.5% anyway (OQ-12). The 8h story lives in the delayed class: autonomous listings, and
owner-listed segments at cap ≤ 90% with w = 4% (pre-renounce only, `Collateral.sol:279-283`). For an autonomous
listing, Ruling E removes the delay inside the 90-day onboarding window; today's code still arms it there.

Opt-in: the owner of a **delayed-class** position can switch to instant mode while healthy
(`setInstantLiquidationMode`, `LiquidationEngine.sol:890-901`; reverts while a timer is armed or L > M). A
no-delay position can never obtain a delay.

### 3.2 Recall at a keeper call

| Fact | Evidence |
| --- | --- |
| Recall runs only inside a permissionless `Cdp.liquidate` call that passes the CDP gate L > M | `Cdp.sol:2256,2330-2346`; engine is Cdp-only (`LiquidationEngine.sol:1040-1072`) |
| It asks for **up to the full debt**, not the restore target: per venue `min(retrievable, D − already repaid)`. The restore target exists on master (`_getRepayQuantities`: current LTV down to B), but Step 2 computes it **after** Step 1.5, so recall never sees it. Owner direction (2026-10-05): ask only for that amount (OQ-18) | `LiquidationEngine.sol:1314-1320,1451-1454,1748-1761,2700-2737`; test `test/Stream4/VenueRecall_InstantLane.t.sol:286` |
| Venue order is the position's `deployedTo[]` (≤ 3); per venue the view gets 150k gas and the call 500k | `LiquidationEngine.sol:410-412,1412,1430,1458`; `Cdp.sol:207` |
| The engine applies its own CDT **balance delta**, never the venue's return value | `LiquidationEngine.sol:1474-1513`; `test/Stream4/VenueRecall_BalanceDelta.t.sol` |
| Cure: if post-recall L′ ≤ M, the recall commits, any timer is cleared, nothing else is seized, and the keeper is paid from collateral | recall-only lane, `LiquidationEngine.sol:1603-1657`; `test/regression/StableRecallCureKeeperPaid.t.sol` |
| Delayed class, first call: if its recall cures (above) no timer is armed; otherwise if L′ > T it sells at once (Immediate); otherwise it arms the 8h timer (unpaid) and the recall commits | `LiquidationEngine.sol:1111-1131,1695-1723` |
| Delayed class, later calls: the recall commits at any call whose recall cures, and at the break (L′ > T) or expiry call. A mid-window call that does not cure and leaves L′ ≤ T reverts `TimerActive`, and the recall rolls back (read from code; not test-pinned) | `LiquidationEngine.sol:1590-1596,1661-1745,1690`; `Cdp.sol:2370` (no try/catch) |
| Liquidation is open in [t_arm + 8h, t_arm + 16h). The first call at or after t_arm + 16h clears the stale timer. In the same call it then cures if its recall reaches R_cure, sells at once if L′ > T, or re-arms a fresh 8h | `LiquidationEngine.sol:1590-1594,1623-1657` |
| T is tested on the **post-recall** LTV. With a timer armed, a call where L > T but the recall pulls L′ to ≤ T without curing reverts: the position cannot be liquidated until expiry | `LiquidationEngine.sol:1576,1690` (not test-pinned; OQ-2) |
| **Monotone check.** Any call that changes the position (not timer-only, not frozen, not a full close) reverts `LiquidationRaisedLtv` if post-call D/C > pre-call D/C. The recall rolls back with it. With E = 0 this blocks every sale whose total haircut (sale discount + keeper ramp + stipend + `liqFee`, per dollar repaid) exceeds 1/L_pre − 1: **3.95% at L_pre = 96.2%**. A partial recall relaxes the bound. The keeper ramp grows with L, so ramp + `liqFee` alone reach the bound at L = (1 + ref)/(2 + liqFee): **97.5% at M = 96%**. Above that no partial sale can commit until L ≥ 100%, where the seize-all close skips the check | `Cdp.sol:2321-2329,2435,2474-2500` (owner-ruled 2026-09-17); `test/Cdp.t.sol:1602`; OQ-12 |
| Liquidation is blocked while any collateral price is unsafe and for 1h after a protocol unfreeze | `Cdp.sol:2349-2352,2264-2272` |

### 3.3 Return path and caps

Two code bases define the return leg. Every Membrane line carries `return_leg = master | carry | dex_nonusdc`,
which also names the code base it models:

- **master `32056e97`**: the dataset baseline.
- **carry**: `feat/curator-incentives-integration` @ `236cdf97`. Its `CuratorVault` recall conversion is
  fee-free, in line with the owner's statement of 2026-10-04, verbatim: "There should be no Transmuter fee on
  the way back." Each DV still pays the public fee when it pre-converts its buffer (table below). It forks from master at `3203e8f5` (2026-09-08) and lacks master's no-delay
  class, paid recall-only lane and monotone check (B18). It caps every asset at 90% (`Constants.sol:23` @
  `236cdf97`) and lists sUSDS and scrvUSD at 88% / 86% with a 4%/8h window (`DeployFullSystem.s.sol:250-262` @
  `236cdf97`). The ask up to the whole debt and the `TimerActive` rollback are the same on both.
- **What a `carry` line runs.** Master's liquidation engine and listings (§3.1, §3.2: the 96% no-delay class,
  the paid recall-only lane, the monotone check, and the 1-day ban of §3.4) with the Carry branch's vault,
  return leg, bonds and rates (this section; the Carry loss, frozen-venue and bridge rows of §3.4; the §4.2
  carry leg; §4.6 MR-CARRY). No branch holds this combination until a merge (B18). Never run or publish a line
  from the Carry branch's own liquidation engine or listings. Its 12h ban that keeps the pointer and coverage
  (§3.4) conflicts with master's 1-day ban: run it only as the sensitivity `policy_scenario = carry_ban_12h`.
- **dex_nonusdc**: a `carry` line whose deployed asset first passes through the §6.2 DEX model (counterfactual,
  OQ-17).

```
position.deployedTo[] ─► CuratorVault (ERC-4626; borrowers and lenders share one share price)
                           │  CDT buffer (1:1) → idle USDC → withdrawQueue (≤ 10 entries, venueCap each)
                           │  master: any ERC-4626 accepted · carry: new entries must be DeploymentVaultFactory vaults
                           ▼
                         DeploymentVault (DV): pays from USDC idle, then its external venue
                           │  (its CDT buffer half is paid as CDT, which a USDC CuratorVault does not credit — B7, both)
                           ▼
                         external venue (Aave v3 reserve, ERC-4626 vault, Yearn v2, sUSDe)
   USDC gathered ─► master: Transmuter.transmute(false) — public path: usage fee 1% → 5%, LP floor, inventory;
                            a failed conversion is caught → CDT buffer only
                    carry:  Transmuter.retireForVault(≤ live draw exposure) + convertRecallForVault(rest) —
                            fee-free, LP-floor-exempt, inventory only; a failed conversion is not caught → vault ban (§3.4)
```

**No DEX or AMM leg on either code base, for any asset.** The DV factory accepts only USDC or CDT
(`DeploymentVaultFactory.sol:322-324` master; `:148-149` carry). On carry a canonical `CuratorVault`'s asset must
equal the Transmuter's paired asset (`CuratorVaultFactory.sol:329-352`). `specs/AUTONOMOUS_COLLATERAL.md` §11.8.3
says "No DEX swaps in this path, ever" on both. A deployed asset other than USDC (USDe/sUSDe, USDT, USDS) has
**no recall path today**: the DV factory refuses it (B3), and on master a `CuratorVault` over it fails its
conversion and serves only its CDT buffer. The owner's DEX return leg for a non-USDC deployed asset
(2026-10-04) conflicts with §11.8.3 and has no design (OQ-17). Model it only as `return_leg = dex_nonusdc` (the
§6.2 DEX model chained to the Transmuter), never as current or planned behaviour.

| Bound on deliverable CDT | master `32056e97` | carry `236cdf97` | Evidence |
| --- | --- | --- | --- |
| Owner claim | Ask capped at `depositPrincipal[owner]` (probe), then at the owner's pooled share value. Keyed by **owner**, shared across that owner's positions | Same; the probe first deducts the vault's senior fee liabilities (`owedProtocol` + unfunded curator fees) | master `CuratorVault.sol:1398-1404,1590-1604`; carry `CuratorVault.sol:662-668,1642-1650,1735-1745` |
| Probe haircut | Fixed 5% (`MAX_USAGE_FEE`) before the live fee is charged | **Still 5%**, although execution is fee-free (B15) | master `CuratorVault._liquidCdtBounded`, `:1546-1551`; carry `CuratorIncentiveFacet.sol:489-491` |
| Gas | The probe skips the rest of the queue when less than 75k gas is left before an entry, and returns the CDT buffer alone when less than 40k is left for the Transmuter tail, inside the engine's ≤ 150k view stipend. A gas-cut walk can collapse the ask to the buffer. The existing gas test (`test/CS3CoverageGas.t.sol:299`) uses CDT-denominated vaults, which skip the tail; measure a USDC vault over real DVs with `{gas: 150_000}`. Until then run two bounds: every entry counted, and buffer only whenever more than one entry is queued. Call stipend 500k | Same floors; call stipend 1.2M | master `CuratorVault.sol:220-240,1525-1537`, `LiquidationEngine.sol:412`; carry `CuratorIncentiveFacet.sol:479,483`, `LiquidationEngine.sol:354-355` |
| DV instant liquidity | Aave: `min(aToken bal, USDC.balanceOf(aToken))` (B1). ERC-4626: `min(maxWithdraw, previewRedeem(bal))` (B2 for Vault V2). Yearn v2: idle only. sUSDe: **0 whenever the cooldown is on** | Same | `DeploymentVaultAaveV3.sol:52-56`; `DeploymentVault4626.sol:51-53`; `DeploymentVaultYearnV2.sol:75-81`; `DeploymentVaultUSDe.sol:143-148` |
| Transmuter LP floor | `cumulativePairedSwappedIn + (offered − fee) ≤ cumulativePairedDeposited`, enforced once `cumulativePairedDeposited > 0`: a **lifetime budget** shared with every public USDC→CDT swap. The probe reads 0 room as buffer-only | **Execution exempt**; the probe still applies the public room and still reads 0 room as buffer-only (B15) | master `Transmuter.sol:2005-2007,2019-2027,2135`, `CuratorVault.sol:1545`; carry `Transmuter.sol:1874-1879,2286-2322`, `CuratorIncentiveFacet.sol:485-489` |
| Transmuter inventory | `cdt.balanceOf(transmuter) − seniorRefillEscrow ≥ received` | Same; the only execution bound | master `Transmuter.sol:2085-2087`; carry `:1952-1954` |
| Retire budget | — | `retireForVault` ≤ `drawnOf − redeemedOf − retiredOf`; the rest goes through `convertRecallForVault` (primary-factory vaults only) | carry `Transmuter.sol:2289-2296,2315-2322`; `CuratorVault.sol:1786-1792` |
| Transmuter fee | `usage_fee + (MAX_USAGE_FEE − usage_fee)·u²`, u = swapped-in / deposited; deploy 1%, cap 5%; borne by the liquidated borrower through the share burn. A `swapAllowlist` exemption and a fee-free `retireForVault` exist, but recall uses neither | **0** (`feeExempt = true`); shares burned for the value delivered | master `Transmuter.sol:2385-2405,1993-1996,2359-2378`, `DeployFullSystem.s.sol:582`, `CuratorVault.sol:1641,1657-1687`; carry `Transmuter.sol:1853-1863`, `CuratorVault.sol:1775-1802,1819-1839` |
| Fee paid on both | A DV pre-converts its CDT buffer half through the public fee path (`rebalanceBuffer`); the cost falls on the DV's depositors | Same | `DeploymentVaultBase.sol:711` master, `:709` carry |

There is no Transmuter "band": the `CreditPriceController` bands were removed 2026-07-21
(`CdpInternal.sol:465-469`).

Competing claimants on one `CuratorVault`: other breached positions (first-come), depositors who withdraw, and
the RedemptionEngine walk. **No priority rule exists between them** (`docs/STRESS-ACTOR-MATRIX.md:84-96`). A
lender redemption pays USDC out but leaves CDT in the vault buffer 1:1, less the fee the RedemptionEngine
withholds (`CuratorVault.sol:1073-1086`), which recall uses first (`CuratorVault.serveRedemption`,
`:1053-1103`).

### 3.4 Failure handling (decided in code)

| Venue behaviour at a call | master `32056e97` | carry `236cdf97` | Evidence |
| --- | --- | --- | --- |
| `retrievableCdt` = 0 (honestly illiquid, frozen, cooling) | Skipped, no ban, no event | Same | master `LiquidationEngine.sol:1438-1453`; carry `:1235-1245` |
| Partial delivery (0 < delta < ask) | Applied, no ban, next venue | Same | `test/Stream4/VenueRecall_Partial.t.sol:25`; carry `LiquidationEngine.sol:1282-1313` |
| View or call reverts, or delivers 0 after reporting liquidity | Pointer removed, coverage stamp released, `CuratorVault` **banned for 1 day for every position** | Pointer **and** coverage kept; vault banned for **12h** for every position. A failed Transmuter conversion also lands here (B16). A `carry` line uses master's 1-day ban; this 12h ban is the `carry_ban_12h` sensitivity (§3.3) | master `Cdp.markVenueLiquidationFailed` (`Cdp.sol:3510-3538,249`), `test/Stream4/VenueRecall_GlobalBan.t.sol`; carry `Cdp.sol:285,3323-3344`, `LiquidationEngine.sol:1273-1291` |
| Ban written in a call that then reverts | Rolls back with it (`TimerActive`, `PositionNotLiquidatable`, `InstantModeNotLiquidatable`, `AssetFrozen`, `LiquidationRaisedLtv`) | Same, without `LiquidationRaisedLtv` (absent on the branch). A `carry` line keeps master's check (§3.3, B18) | master `Cdp.sol:2370`; carry `LiquidationEngine.sol:1422,1441` |
| Aave reserve at 100% utilization | DV `_venueLiquid` = 0. `emergencyDivest` becomes callable 24h after a `pokeVenueProbe` first sees the failure; it withdraws only what is liquid then (0 at full utilization) and adds no recall | Same | `DeploymentVaultBase.sol:758-808`; `test/DeploymentVault/AaveV3.t.sol:295,313` |
| Realized venue loss (an exit returns less than the retired principal basis) | Vault depositors bear it pro rata through the share price; no loss bridge on `CuratorVault`. The recall shortfall is sold from collateral; any residual goes to the per-asset bad-debt waterfall | (1) Unfunded curator fee lots are cancelled up to the loss. (2) The **ordinary bond is slashed pro rata**, `bond × loss / tracked-AUM basis`, and paid into the vault's idle balance. (3) Depositor NAV takes the rest: at the 0.05% minimum bond, about 99.95% of the loss (B17). Recapitalization lands after a liquidated borrower's shares are burned (B20) | master `CuratorVault.sol:346-351`, `specs/AUTONOMOUS_COLLATERAL.md` §11.8.5, §11.8.7, `specs/BAD_DEBT_WATERFALL.md:69-127`; carry `CuratorRedemptionFacet.sol:277-307,354-367`, `CuratorIncentiveFacet.sol:571-644`, `CuratorRegistry.sol:618-640`, `CuratorBondEscrow.sol:536-575`, `test/CuratorVaultIncentivesIntegration.t.sol:690-729` |
| A frozen ERC-4626 venue that keeps quoting par | Stays at par; coverage stays at principal (`coverageOf = depositPrincipal`) because exclusion-on-failure (T6/T10) is not built. No bond action | Coverage read from `CuratorAllocator.principalOf`; no exclusion; no bond action until a loss is realized | master `CuratorVault.sol:1441-1467,1501`, `DeploymentVaultBase.sol:308-314`; carry `Cdp.sol:3184-3191`, `test/CuratorVaultIncentivesIntegration.t.sol:1228` |
| Lender-yield shortfall at the vault | Not covered | Lender bridge required (≥ 14 days of carry on redemption exposure) but **not debitable in production**: `debitBridgeForLenderYield` has no production caller | carry `CuratorBondEscrow.sol:188-231,376-416`; `specs/SPEC_MAP.md:624-625` |

### 3.5 Fees and the sale

| Leg | Rule | Evidence |
| --- | --- | --- |
| Keeper ramp | `min((L_call − ref)/L_call, 20%)`. On a **curing recall**: L_call = raw pre-recall D/C, ref = M in both classes (the lane sets instant mode). On a **sale**: L_call = post-recall L′ (credit-price scaled), ref = M in instant mode, T in delayed mode (so 0 after expiry in-band) | `LiquidationEngine.sol:1554,1630-1645,1821-1833`; `Cdp.sol:5171` |
| Gas stipend | $20 at 5 gwei, linear in basefee | `LiquidationEngine.sol:447-454,953-955` |
| Protocol `liqFee` | 1% at deploy, cap 5% | `DeployFullSystem.s.sol:198`; `LiquidationEngine.sol:420` |
| Fee base on a curing recall | `min(R_liq at the pre-recall LTV after the §4.3 minimum rule, E)`; **paid from collateral even when X = 0**. With the deploy 2,000 CDT minimum, a position with D < 4,000 CDT is billed on min(D, E) | `LiquidationEngine.sol:1645-1656,2713-2729`; `VenueRecall_InstantLane.t.sol:300-306` |
| Fee base on a sale | `min(repay target, C)`, which includes the recalled part | `LiquidationEngine.sol:1791-1805` |
| Transmuter usage fee | Master: 1–5% on the recalled USDC, borne through the share burn. Carry: 0 (fee-free `retireForVault` / `convertRecallForVault`), in line with the owner's statement of 2026-10-04 (§0 item 4). The probe still haircuts 5% on both (B15) | §3.3 |
| Sale | LiqQueue bids first, then the sell wall, which swaps through the CDP's router (`Cdp.sellWallRouter`). **Pre-launch:** LiqQueue bids = 0, so all of X goes to the sell wall; its discount = the realized slippage of selling X of the collateral at the call block on the §6.2 model for that collateral (`fill_rule = back`, `proxy = bound_worst`) | `LiquidationEngine.sol:2013-2200`; `Cdp.sol:582` |

---

## 4. Metrics

Every metric answers one question: **when a position breaches, how much of the needed repayment does its
venue return before Membrane sells collateral?**

### 4.1 Keeper calls

The recall step runs on a block clock from the breach block onward. It prices each block from the Chainlink round
in force at that block (the §7.2 round-log rule), not from a minute cell. Minute cells serve only series with no
round log (the Binance and Curve columns), forward-filled within the minute.

- **Breach:** the first block with raw L = D/C > M on Membrane's oracle (§8.2 for the oracle per collateral).
- **Keeper latency:** `k_first` from breach to the first call, `k_exp` from expiry to the liquidating call.
  Grid: `k_first ∈ {1 block, 60 s, 600 s}`, `k_exp ∈ {1 block, 3600 s}`.
- A call happens at the first block ≥ `t_breach + k_first` where L > M still holds. If L ≤ M at that block
  there is no call, and the next block with L > M is a new breach (a recovered wick, as in E1).
- **No-delay class and opt-in instant mode:** one call; it recalls and, if not cured, sells.
- **Delayed class:** the first call cures if its recall reaches R_cure, and no timer is armed. Otherwise it
  sells at once if L′ > T, or arms the timer (`t_arm`). Then a cure call at the first later block where the
  deliverable CDT reaches the remaining R_cure (keepers are paid on a cure, so assume they watch); a break call
  at the first block where the post-recall L′ > T; otherwise the expiry call at `t_arm + W + k_exp`. With
  `k_exp` ≤ 3,600 s the expiry call always falls inside the [t_arm + 8h, t_arm + 16h) band of §3.2.
- **Mid-window calls (delayed class, every `policy_scenario`):** while the timer is active
  (t_arm < t < t_arm + W) and neither a cure nor a break applies, a call at the first block at or after
  t_arm + n·`k_poke` for each n ≥ 1 with n·`k_poke` < W (`k_poke` = 3,600 s, so n = 1…7), and at every block
  in that interval where the pre-recall L > T, whenever the deliverable CDT is > 0. No mid-window call is made
  at or after t_arm + W; the expiry call above applies there. No poke is sent at a block where L ≤ M: there a
  call recalls nothing, and with a timer armed it only clears the timer and returns (`Cdp.sol:2330-2343`).
  - Sender: under `commit_partial_recall_paid`, a keeper; under every other `policy_scenario`, the borrower or
    a protocol bot, because no keeper is paid (OQ-2).
  - Under every `policy_scenario` other than `commit_partial_recall_*`, such a call reverts `TimerActive` and
    changes nothing. Per episode, add to `recall_rolled_back_usd` the largest recall among these reverted
    calls, not their sum: each call re-probes the same liquidity. The same maximum covers every reverted call
    in the episode, `TimerActive` and `LiquidationRaisedLtv` alike.
  - Under `commit_partial_recall_*` its recall commits, with no sale and the timer unchanged (§8.2).
- **Repeat breaches:** an episode ends at a cure or a sale; an arming call does not end it. After it ends,
  recompute L with the fees removed from C, and reduce the owner's claim as the code does: shares burned for
  Σ_v (buf_v + conv_v), the pre-fee value, and `depositPrincipal` debited pro rata to the shares burned
  (`CuratorVault.repayUserDebt` STEP 3, `CuratorVault.sol:1610-1687`). If L > M at a later block before
  `end_ts`, start a new episode with the same rules. Sum E, X and the fees over episodes and record `n_calls`,
  the number of calls sent, reverted calls included.
  In `replays`, `rc` and the dollar columns cover all episodes; `cured` is true only if every episode cured;
  `cure_margin_usd`, `t_breach_ts`, `t_arm_ts`, `t_sale_ts` and `breach_to_sale_s` describe the first episode.
- **Breach-to-sale time:** `breach_to_sale_s = t_sale − t_breach` (null when cured). It is not W.

### 4.2 Recall E_t

Per `CuratorVault` v in `deployedTo[]` order, at a call at block t (after each v, set D_rem ← D_rem − e_v):

```
G_v    = usdcIdle_v + Σ_{q ∈ queue_v, gas-bounded} min(share_q , avail_q)        # USDC the vault can gather
Ĝ_v    = usdcIdle_v + Σ_{q ∈ queue_v, gas-bounded} maxWithdraw_q(v)              # what the probe sees
probe_v = min( depositPrincipal_v(owner) ,
               cdtBuffer_v + min( 0.95 · min(Ĝ_v , LProom) , TMcdt − escrow ) )   # retrievableCdt; 0.95 = 1 − MAX_USAGE_FEE
ask_v  = min( probe_v , D_rem )                                                   # engine ask
tgt_v  = min( ask_v , shareValue_v(owner) )                                       # repayUserDebt cap
buf_v  = min( tgt_v , cdtBuffer_v )
conv_v = min( tgt_v − buf_v , G_v )                                               # USDC converted; 0 if transmute reverts
e_v    = buf_v + (1 − f(u)) · conv_v
E_t    = Σ_v e_v

avail_q = for a DV: dvUsdcIdle_q + venueLiquid_q     (its CDT buffer half is not delivered to a USDC vault, B7)
          for a direct ERC-4626 entry: its maxWithdraw from the external exit model (§6.2)
venueLiquid_q, Λ  from the external exit model and fill rule (§6.2, §6.3)
```

`maxWithdraw_q(v)` for a DV counts its CDT buffer (`DeploymentVaultBase.sol:452-457`), so Ĝ_v can exceed
G_v. If a vault probes liquidity and then delivers 0, the engine bans it (§3.4). E_t is net of the fee: it
is the debt the engine writes off. The fee is a separate cost, `transmuter_fee_usd = Σ_v f(u)·conv_v`. A
draw lowers what the next claimant in the same block can get by `conv_v` of USDC and `buf_v` of buffer, not
by e_v.

**Carry leg (`return_leg = carry`).** The same walk, with three changes:

1. f(u) = 0, so e_v = buf_v + conv_v, and the LP floor does not bind execution: `conv_v` ≤ `TMcdt − escrow`
   only.
2. In probe_v, the vault's liquid CDT (the second argument, `cdtBuffer_v + min(…)`) is first reduced by the
   vault's senior fee liabilities (`owedProtocol` + unfunded curator fees), floored at 0.
   `depositPrincipal_v(owner)` is not reduced. `shareValue_v(owner)` is read from `totalAssets`, which is
   already net of the same liabilities (carry `CuratorVault.sol:662-668,1642-1650,1735-1738` @ `236cdf97`;
   §3.3).
3. A conversion that reverts does not give conv_v = 0. It reverts the vault's whole `repayUserDebt`, so
   e_v = 0 (buffer included), and the vault is banned (§3.4: 1 day on a `carry` line, 12h under
   `carry_ban_12h`; B16). Set `conversion_revert_ban`.

Under `baseline` the probe keeps the 0.95 haircut and the public LP-floor room (B15).

**Stranded DV CDT (B7).** At each DV entry the vault pulls `pull_q = min(its remaining need, maxWithdraw_q(v))`.
The DV pays USDC first, `min(pull_q, dvUsdcIdle_q + venueLiquid_q)`, and the rest from its CDT buffer:
`s_q = min(pull_q − USDC paid, dvCdtBuffer_q)`. The vault does not credit s_q. Before the next claimant, lower
Ĝ_v by s_q and the vault's `totalAssets` by s_q (every depositor's share value falls pro rata). Report Σ s_q as
`cdt_stranded_usd`; it is a depositor loss inside SALR's claim(P).

### 4.3 Cure, sale target and the exposed slice

D and E_t below are the selling call's own starting debt and recall.

| Quantity | Formula | Evidence |
| --- | --- | --- |
| Cure need | `R_cure = max(0, D − M·C)` | `LiquidationEngine.sol:1623` |
| Sale target | `R_liq(D, C) = (D − B·C)/(1 − B)` for L < 1; `D` for L ≥ 1. Then the minimum `dMin = max(liqDebtMinimum, 50 × gas stipend)`, with `liqDebtMinimum` = 2,000 CDT at deploy (library default 100): if R_liq < dMin, repay dMin when D − dMin ≥ dMin, otherwise repay all of D | `_getRepayQuantities`, `:2663-2737`; `DeployFullSystem.s.sol:486` |
| Exposed slice (`exposed_usd`) | 0 if `E_t ≥ R_cure`. Otherwise the code form: `D·(L′ − B)/(L′·(1 − B)) − E_t` with D the pre-recall debt (the engine keeps it in the target), after the minimum rule. This is what the engine sells; every public number uses it | `LiquidationEngine.sol:1320,1760,2048-2051` |
| Consistent form (`exposed_consistent_usd`) | `R_liq(D − E_t, C)`. The code form is smaller by about `E_t·(1 − (L′ − B)/(L′(1 − B)))`, so the position lands slightly above B | — |
| Recall coverage | `RC = E/(E + X)` over the replay (all episodes, §4.1), E = Σ committed E_t, X = Σ `exposed_usd`. RC = 1 when every episode cures; null when no call happens | — |
| Cure margin | `E_t − R_cure` at each call. Negative means a sale at a selling call, and "arm" at a delayed arming call | — |

**X is a step function of E.** At the cure point X jumps from about `C·(M − B)/(1 − B)` to 0. That is 42.9%
of C at M = 96%, B = 93%, and 20% of C at M = 88%, B = 85%. Why: the cure line is M, but a sale aims at B. Selling
collateral to repay debt lowers D − τC by only (1 − τ) per dollar sold at target LTV τ, so buying a fixed 3pp of
LTV by sale costs 1/(1 − B) times what buying it by recall costs: about 14× at B = 93%. In the worked example below
the same 3pp bought by recall costs (L − B)·C ≈ $32,000, against a $457,143 sale. The engine sizes the sale
without fees (`LiquidationEngine.sol:2690-2709`), so fees and the sale discount leave the position above B: at
M = 96%, a sale at L = 96.2% lands at 94.4% (discount 0.5%) to 95.6% (discount 2%), and a 0.4–1.7% price drop
re-triggers it; at M = 88% it lands at 85.4–85.8%. The engine comment "lands marginally above B" does not hold at
96% (B13). Each recalled dollar below the cure point displaces about `1 + B/(L′(1 − B))` dollars of code-form sale
(≈ $14.8 at L′ = 96.1%, B = 93%; the consistent form gives `1/(1 − B)` ≈ $14.3).

A committed partial recall (OQ-2) does not remove the step. It matters only in the delayed class, where a
mid-window recall is rolled back today. There it lets several partial recalls add up to the cure. Short of a
cure, it shrinks the later sale (by `1/(1 − B)` per dollar) only for CDT the vault could not deliver again at
the selling call: liquidity taken by other claimants, withdrawn, or lost to a ban in between. When the same
liquidity is still there, the selling call recalls it anyway (§3.2), and the code form then makes the sale
larger by `E_mid·(1 − (L′ − B)/(L′(1 − B)))`. On the worked example's numbers (arithmetic only: that example is
no-delay, and no delayed class reaches M = 96%, §3.1), $1,000 committed mid-window and $0 at the sale gives
X = $442,857, against $442,318 when the $1,000 is recalled at the sale. In the no-delay
class there is no window, and a recall in the selling call is already kept. The step comes from the restore
target (OQ-15).

**Worked example** (no-delay, M = 96%, B = 93%, CDT = $1, fees ignored): C = $1,000,000, D = $962,000 at the
call.

| E_t | Cured? | X (code form; consistent form) | Draft formula `R(1 − RC)` with R = D − B·C = $32,000 |
| --- | --- | --- | --- |
| ≥ $2,000 | yes | $0 (the engine still pulls up to $962,000 if the vault can deliver it) | $30,000 at E = $2,000, reaching $0 only at E ≥ $32,000 |
| $1,000 | no | ≈ $442,318; $442,857 | $31,000 |
| $0 | no | $457,143; $457,143 | $32,000 |

X is collateral **sold**, not collateral **lost**. The borrower's loss on X is the keeper ramp, the stipend,
`liqFee` and the sale discount; all are separate `replays` columns. On the $1,000 row the sale must also pass
the monotone check (§3.2): the bound is `(1 + E_t/X)/L_pre − 1` ≈ 4.2% of total haircut per repaid dollar
(3.95% at E_t = 0). The keeper ramp (0.1%) and `liqFee` (1%) use part of it, leaving about 3% for the
sell-wall discount; a larger discount reverts the call.

### 4.4 Draw on a vault (aggregate need)

- **S_v:** the sum, over Membrane positions that breach in the event and point at `CuratorVault` v, of
  `min(P_i, D_i)`, served **first-come in keeper-call order**.
- **Size lines** (pre-launch stand-in for S_v): **1x** = the subject position alone, at its own P from §11
  step 3; each cluster member is the subject in turn. **10x** and **100x** = the subject plus 9 or 99 clones of
  the cluster-median position (P_med = the cluster's median per-position draw `min(P, D)` at the event start
  block), each clone with its own owner (its own claim = P_med), the same LTV and the same breach block, all
  depositing into the one synthetic vault of §6.1. **cap** = the subject plus enough P_med clones that the
  vault's total draw reaches the §4.5 cap: N_cap = 1 + ⌈(cap − P)/P_med⌉; pre-launch the cap is
  `aum_cap_usd` = `BASE_CAP` (100,000 CDT bond-free AUM per vault, `CuratorRegistry.sol:130`) on `master`. On
  `carry` a paired `CuratorVault` has no bond-free tier: from the first dollar, AUM credit needs the ordinary bond
  ≥ 0.05% of tracked AUM and the lender bridge ≥ 14 days of carry on redemption exposure
  (`CuratorRegistry.creditAum` → `CuratorBondEscrow.enforceCoverage`, `CuratorRegistry.sol:789-800` @
  `236cdf97`; OQ-5). Use the same 100,000 cap on `carry`, and record the bond (≥ 50) and the bridge it implies
  in `replays.bond_required_usd` and `replays.bridge_required_usd`. Bond = ceil(5e14 × tracked AUM / 1e18)
  (`CuratorBondEscrow.sol:41,370-373` @ `236cdf97`). Bridge = redemption exposure × `effectiveRate` × 14/365
  (`:46-47,376-416`). Pre-launch the redemption exposure cannot be observed: take the tracked AUM, an upper
  bound, so `bridge_required_usd` is `bound_worst`. Take `effectiveRate` = 1%, the genesis seed that an
  unbootstrapped paired vault falls back to (`CuratorRegistry.sol:189,462,972-976` @ `236cdf97`). At the
  100,000 cap: bond 50, bridge 38.36.
  Keeper calls in the breach block are ordered subject-first, subject-at-median and subject-last
  (`serve_rank = first | median | last`; `only` for 1x); each order is its own cell. Print each line in dollars, as a share of the vault's
  deliverable CDT at `t_breach`, and as a multiple of `BASE_CAP`.

### 4.5 Safe LTV and SALR

- **Safe LTV per (collateral, external venue)** pre-launch, and per (collateral, `CuratorVault`) after launch
  (the draft's "safe LTV per venue"): the highest borrower LTV with X = 0 across the event set, with
  Membrane's draw on the vault at **its cap** (the draft's "at the venue's Membrane cap"; default
  `min(venue_cap_usd, aum_cap_usd)` for that external venue; MQ-9 if the owner means another cap),
  `size_line = cap`, `fill_rule = back`, `k_first = 600 s`. Pre-launch each event has its own synthetic
  vault, so take the minimum over the events' synthetic vaults on that external venue. Report the 10x line and
  the other fill bounds and latencies beside it, as rows of a derived view over `replays` (each is its own
  cell). It is a forecaster number and a Disco-backing and rule-vault input; the protocol has no per-venue LTV
  parameter.
- **Stress-adjusted loop return (SALR):** realized net bps on the same equity through the event
  `[start_ts, end_ts]` (§5), on Aave, Morpho and Membrane, not annualized:
  `SALR = (equity_end − equity_start + net cash flows) / equity_start × 1e4`, with equity = C − D for the
  incumbent and C + claim(P) − D for Membrane, marked at `nav_px_usd`.

| Component | Incumbent loop | Membrane carry |
| --- | --- | --- |
| Collateral yield | per-block collateral rate × leveraged collateral | collateral rate × C |
| Venue yield | — | `CuratorVault` share-price change on P, net of the protocol and curator legs (`CuratorVault.sol:885-939`) |
| Borrow cost | per-minute borrow-rate path from `venue_state` (rate spikes count) | rate scenario (§4.6) |
| Liquidation loss | §8.2 incumbent rules at the event-block LLTV/LT | keeper ramp + stipend + `liqFee` + sale discount on X; fees on a curing recall |
| Unwind cost | DEX/AMM slippage to exit the loop at `end_ts` | Transmuter fee on recalled USDC; forgone carry after a recall unwinds P (recall pulls up to the whole debt) |

### 4.6 Membrane borrow-rate scenarios

Run each rate scenario on every Membrane line whose `return_leg` it allows, and label it:

- MR-CODE with `master` (`stress_scenario = n/a`, `bond_scenario = none`, `ov_scenario = n/a`: no
  `declareRate` at deploy, so the protocol leg is 0);
- MR-CARRY with `carry` and `dex_nonusdc` (`stress_scenario` below; `bond_scenario` per OQ-5;
  `ov_scenario = ov0 | ova`);
- MR-DESIGN-a-seed and MR-DESIGN-a-track with every `return_leg` (`stress_scenario = n/a`;
  `bond_scenario = none` on `master`, per OQ-5 on `carry` and `dex_nonusdc`; `ov_scenario = ov0 | ova`).

Never quote a 0% as "Membrane's borrow cost".

- **MR-CODE (master `32056e97`, `return_leg = master`).** Covered deployed debt accrues 0
  (`Cdp._accruePosition` STEP 1b, `Cdp.sol:5975-5996`). Uncovered debt accrues the rate **struck when it was
  borrowed**: each borrow books a segment at the position's smoothed adaptive rate at that moment, and nothing
  re-rates an existing segment (`Cdp._increaseDebt`, `Cdp.sol:1986-2003`; accrual `:6032-6045`). The adaptive
  rate smooths toward `CuratorRegistry.avoidanceRate()` (wired at deploy, `DeployFullSystem.s.sol:1462`), which
  holds its 1% genesis seed until rate discovery runs (`CuratorRegistry.sol:163-167,437`), clamped to [0, 200%]
  at deploy (`DeployFullSystem.s.sol:196,444`; `Cdp._refreshAdaptiveRate`, `:6151-6187`). An event's rate path
  reaches only debt borrowed during the event. The vault's protocol leg is 0 (no `declareRate` call at deploy).
- **MR-CARRY (Carry branch @ `236cdf97`, `return_leg = carry` or `dex_nonusdc`; work in progress: handoff snapshot `e6ebedc5`,
  17 test failures recorded on that branch's board).**
  - Covered debt accrues 0%, measured from `CuratorAllocator.principalOf` (`Cdp.sol:3184-3191,5079-5091`).
  - Uncovered debt (D − P) accrues its borrow-time segment rate **plus the R16 stress surcharge**
    `(D − P) × Δ∫s dt / YEAR`, charged at every accrual, on existing debt, from the first second of stress
    (`Cdp.sol:5027-5040,5092-5111`; wired at deploy, `DeployFullSystem.s.sol:1297-1302`).
  - s = 0 unless Transmuter utilization is ≥ 90% **and** a lender-redemption shortfall happened within 3 days.
    After a lead of up to 2 days, s grows by K_P·(u − 0.90) per day to S_MAX, holds until release (no shortfall
    for 3 days and u < 85%), then falls by 20% of its release level per day (`LiquidityStressController.sol:69-78,119-147,176-236`).
    All parameters are `OWNER_TBD` placeholders (K_P = 1, S_MAX = 100% APR).
  - The vault's protocol leg is `min(declaredApr·AUM·Δt/YEAR, realized gain)`; any unpaid part becomes senior
    `owedProtocol` arrears (`CuratorVault.sol:959-1050`; `specs/SPEC_MAP.md:630`). Set declaredApr by
    `ov_scenario` as under MR-DESIGN (`ov0` = 0; `ova` = 1%, the `a-seed` value). The lender bridge is 14 days
    of carry on redemption exposure at `CuratorRegistry.effectiveRate`: the φ-rank rate, else the vault's
    published ordinary rate, else the last avoidance rate for an unbootstrapped paired vault
    (`CuratorRegistry.sol:972-976`, `CuratorBondEscrow.sol:386-391` @ `236cdf97`).
  - Pre-launch data cannot observe u or redemption shortfalls, so run `stress_scenario = off | gate_u95 |
    gate_u100`: the gate opens at the event's first block with u held at 95% or 100%.
- **MR-DESIGN (board CS-3 v2, 2026-09-06; built on neither code base; labeled counterfactual).** Deployed debt
  (P) pays `max(0, a − o_v)`; undeployed debt (D − P) pays the smoothed `a`. `a` is the depth-weighted average of
  the cheapest 9% of tracked AUM; the genesis 1% is a seed, not a floor (`AGENT_BOARD.md` START HERE;
  `docs/CS3-PHI-APR-IMPLEMENTATION.md:74-80`). The later Carry memo calls its primary design zero-interest
  borrower carry, with a borrower APR as a fallback only (`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:429-437,884-907`
  @ `236cdf97`).
  - `o_v` = the vault's payment rate (APR on its AUM) = `min(declaredApr, the external venue's gross supply APR)`,
    with `declaredApr ∈ {0, a(t)}` (`ov_scenario = ov0 | ova`). Under MR-DESIGN the protocol leg = o_v.
  - Synthetic vaults are rule vaults: `curatorFeeWad = 0`.
  - `a` path: `a-seed` = 1% held; `a-track` = clamp(1% + 0.17·(y(t) − y₀), 0, 100%), where y is the external
    venue's supply APR from `venue_state` and y₀ its value at `start_block`. The 0.17 slope is the provisional,
    pre-T5 simulator figure (`AGENT_BOARD.md:723-731`).

### 4.7 Reporting rules

- Show the exposed slice **in dollars** on every Membrane line, even at zero, with the fees beside it.
- Report the cure flag and the cure margin beside RC.
- Report instant-exit and cooling venues separately; never blend them into one headline. Use the protocol's
  bands: instant / coolingWithEta / structurallyIlliquid (`VaultLens.liquidityBands`,
  `contracts/lens/VaultLens.sol:172`).
- Give a median and range across the cell's replays (cluster members × keeper-latency grid), not a point.
  The fill bound is part of the cell: report front, pro-rata and back side by side. Headlines and safe LTV use
  `back`.
- Every Membrane line names its code base (`return_leg`), window class, M used, rate scenario,
  `stress_scenario`, `bond_scenario`, `ov_scenario`, Transmuter scenario, `policy_scenario` and P/D.

---

## 5. Event set

Four events cover the ways a USD loop breaks: a wick, a frozen venue, a utilization lock and an oracle dip.
E1's committed data is in membrane-app `public/data/oct10-2025/` (`evm-migration` @ `28c674d`, §8.1); per-event
Aave state and the Chainlink round log are in the owner's raw pull, now committed at
`research/recall-dataset/inputs/oct10/` (OQ-14). E4 is the cheapest pull.

Tiers: **V** = read directly in the completion session from code, contract source or the Aave address book, or
read on chain into a block-pinned table of release 0.2.0 (`research/recall-dataset/data/chain/<event>/<table>`,
named in the tag; sampled values re-read on a second endpoint, 0 mismatches); **V, 3P** = read from a third-party
dataset of chain reads (Wamia, kaskad) that was not re-queried; **L** = one or more search-indexed reports from
named outlets agree and nothing read contradicts them; **U** = unverified, or sources conflict. No news page and
no RPC was reachable from the completion session. The release 0.2.0 pullers reached public archive endpoints
through the container's proxy on 2026-10-04 (`research/recall-dataset/README.md`, "Pulling the chain inputs").

| ID | Event | What broke | What it tests on Membrane | Data |
| --- | --- | --- | --- | --- |
| E4 (EV-4) | Morpho PT-reUSD-10DEC2026 oracle dip, Aug 25, 2026, Ethereum | A wallet bought YT-reUSD in 11 trades, 04:28:47–04:37:35 UTC [V: 11 Pendle swaps in blocks 25,829,823–25,829,867, `research/recall-dataset/data/chain/e4/pendle_swaps`], about 320,000 SY [L]. Implied APY went from 10.58% at t0 to 20.37% at the last manipulation and peaked at 22.43% (block 25,829,931) [V: `research/recall-dataset/data/chain/e4/pendle_state`]. PT **spot** fell 2.45% by the last manipulation and 2.93% at its low (block 25,829,928) [V: same table] (reports: 2.8–3% [L]). Two Morpho markets (USDC, USDT; LLTV 91.5%, LIF 1.026167 [V: `research/recall-dataset/data/chain/e4/morpho_markets`]) price PT with a market-creator oracle: min(900 s Pendle TWAP, 6%/yr discount to maturity) [V: this model reproduces the observed `price()` of `research/recall-dataset/data/chain/e4/oracle` at all 1,916 EV-4 ticks to 1.5e-13 relative, `research/recall-dataset/data/RESULTS.md`, E4 "Inputs checked"]. The TWAP leg was binding; the **oracle** had moved −0.54% at the first liquidation (0.965725 against 0.970991 at t0) and −2.79% at its low (block 25,829,942) [V: same table and `research/recall-dataset/data/chain/e4/liquidations`]. The 19 borrowers liquidated (20 borrower-market pairs) sat at HF 1.0053–1.0238 and LTV 0.8937–0.9101 at t0 [V: `research/recall-dataset/data/chain/e4/positions_t0`]. 33 liquidations repaid $36.14M (USDC $35,188,279.71 in 16; USDT $955,966.41 in 17), 04:37:47–04:51:23 UTC, paid $945.8K of liquidation incentive and left no bad debt [V: `research/recall-dataset/data/chain/e4/liquidations`]. Pendle pool $8.92M at t0: 3,122,355 PT and 5,886,793 USDC-equivalent SY [V: `research/recall-dataset/data/chain/e4/pendle_state`] (reports: ~$8.97M [L]). Borrows at t0: $76.83M, the stored `totalBorrowAssets` of USDC $71,104,756.81 and USDT $5,721,039.84 [V: `research/recall-dataset/data/chain/e4/positions_t0_checks`]; the reported $52.2M is not the total borrowed (MQ-7, answered). reUSD held its peg: the Curve reUSD/USDC market price stayed ≥ 0.998937 of NAV through t0 + 24 h [V: `research/recall-dataset/data/chain/e4/curve_state`]. At block 25,830,298 (06:03:59 UTC) bbqUSDC, safe-bbqUSDC and bbqUSDT withdrew $5.85M in one transaction, and bbqUSDC left the USDC market entirely. The USDT market then had at most $78,930 available (exactly 0 at 136 of 179 grid blocks, borrow APR peak 29.1%) until about block 25,830,692 [V: `research/recall-dataset/data/chain/e4/flows`, `research/recall-dataset/data/chain/e4/market_state`] | Whether the delay (W) absorbs a short oracle dip on the PT collateral being added, in each PT listing class (no-delay: W = 0, so the test reduces to the oracle choice; delayed 4%; autonomous 95%; OQ-7). Recall at breach from the `CuratorVault` | Pulled 2026-10-04 (`research/recall-dataset/data/chain/e4`, 20 tables): flows, liquidations and Pendle swaps over blocks 25,822,622–25,837,022 (t0 − 24 h = 25,822,643; t0 + 24 h = 25,836,997); market, oracle and Pendle state at every block t0 − 300 … t0 + 600 and every 5th block to t0 + 7,200 (offsets in blocks), then hourly to the EV-4s end 25,880,043; the bbqUSDC queue walk at every block t0 − 300 … t0 + 600 only; `UpdateImpliedRate` since market creation (block 25,280,475); 30 daily calm points |
| E3 (EV-3) | KelpDAO rsETH exploit, from Apr 18, 2026 17:35 UTC, Ethereum | A forged LayerZero message released 116,500 rsETH through the rsETH OFT adapter at block 24,908,285, 17:35:35 UTC [V: `research/recall-dataset/data/chain/e3/anchors`, tx `0x1ae232da…4222`] (~$292M [L]). DeFi TVL −$13.21B in 48h, Aave −$8.45B [L, DefiLlama via CoinDesk]. Aave v3 Core USDC first reached ≥ 99.9% utilization on Apr 19 05:32Z and last on Apr 23 03:20Z, a 3.9-day span. Inside it utilization was ≥ 99.9% for 82.4 h (3.4 days) in 78 stretches, the longest 11.3 h unbroken, with a low of 97.2% [V: `research/recall-dataset/data/chain/e3/usdc_utilization`]. On Apr 22 variable borrow ran 11.8–14.0%, supply 10.4–12.6%, and available liquidity (`virtualUnderlyingBalance`) $2.68 to $34.2M [V: same table] (reports: ~13.8%, ~12.4%, < $3M [L]). `optimalUsageRatio` was 92% at every state-changing block, with no `RateDataUpdate` for USDC or USDT. The risk stewards cut the USDC and USDT supply and borrow caps at blocks 24,952,469 and 25,038,926 and made both borrowable in e-mode 46 at block 24,919,731 [V: same table and `research/recall-dataset/data/chain/e3/config_events`]. Off the peg by May 4; end date unknown [U] | Multi-day **buffer-only** recall from a pool venue under a `CuratorVault`; incumbent loops paying up to 14.0% to stay open; the Membrane spread under each rate scenario | Pulled 2026-10-04 (`research/recall-dataset/data/chain/e3`, 17 tables): blocks 24,901,085 (start − 7,200 blocks, Apr 17 17:31:47Z, about 24 h before the exploit) to 25,068,222, which hold the fallback end 25,061,022 and its 24 h run (below); Core USDC at every state-changing block; steakUSDC hourly; the USDe/USDC Curve price and the vault rates every 25 blocks; 30 daily calm points. The earlier bound "≤ ~25,026,270" was wrong: the end rule does not resolve by May 4 |
| E2 (EV-2) | Stream xUSD collapse, Nov 2–12, 2025, Ethereum, Arbitrum, Plasma, Avalanche, Sonic | xUSD slipped below $1 on Nov 2 [L]. Nov 3: Stream disclosed a $93M fund-manager loss and halted deposits and withdrawals [L]. xUSD −77% to ~$0.26 within 24h [L]. ~$285M of loans against xUSD, xBTC and xETH across Euler, Silo, Morpho, Gearbox on ≥ 7 networks [L]. Elixir deUSD (~$68M lent to Stream) −98% on Nov 6 [L]. MEV Capital's Ethereum Morpho USDC vault realized ~3.6% bad debt from sdeUSD/USDC on Nov 12 [L] | Recall from a frozen venue (skip vs 24h ban, §3.4); a debt venue with indirect exposure (Ethereum: MEV Capital USDC vault via sdeUSD); venue-failure loss (OQ-11) and sticky coverage (OQ-4) | To pull; multi-chain; venue ids not yet resolved (MQ-7) |
| E1 (EV-1) | Oct 10–11, 2025 cascade, Ethereum on-chain; Binance off-chain | On CEXs, 70% of 14h liquidations ($6.93B of $9.89B) landed in 40 min, 20:50–21:30 UTC [L, Amberdata]. On Aave v3 Core, 799 liquidations repaid $117.35M at AaveOracle N−1 prices [V: `research/recall-dataset/data/chain/e1/aave_liquidations`; kaskad's 799 rows are identical, `research/recall-dataset/data/chain/e1/kaskad_compare`]; 99.1% of that debt fell in 40 min, 20:53–21:33 UTC [V, 3P]. ETH −13.81% to $3,456.70 at 21:20:59 UTC [V, 3P]. USDe hit ~$0.65 **on Binance only**, after 21:36 UTC [L] (the draft's $0.6567 has no pinned source [U]); on-chain USDe held ~$0.996–0.999 [L]. Aave priced USDe from Capped USDT/USD (flat at $1.0003) and sUSDe from Capped sUSDe/USDT/USD (~1.2020), so USDe-family collateral saw 3 liquidations, $39.9K [V: `research/recall-dataset/data/chain/e1/findings`, key `aave.liquidations`: $39,863.23]. Every Aave PT-USDe, PT-sUSDe and PT-eUSDe reserve was priced by a linear discount × Capped USDT/USD, so no Aave USDe-family price followed a USDe market price [V: same table, key `aave.usde_family_pricing`]. sUSDe's cooldown was a fixed 7 days (604,800 s since block 18,615,913) [V: `research/recall-dataset/data/chain/e3/susde_cooldown`]; the draft says it pushed fast exits to DEX pools [U] (the repo cites 0.5–1.5% sUSDe DEX discounts, `docs/redteam/05-subsidy-and-rate-gaming.md:151-155`) | The delay (W) against a wick **for USD loops**. Aave USD loops saw only $39.9K of liquidations. One Morpho USD-loop market breached: sUSDe/USDT at 91.5%, 2 liquidations, 199,951 USDT repaid, no bad debt (MQ-7, answered). So E1 keeps a small Morpho looper line and does not move to rung 4 on that ground; release 0.2.0 does not replay it (`research/recall-dataset/src/replay/e1morpho.ts`, commit `73f3bd1e` after the release, builds those rows from the owner's `morpho_liquidations.csv`). Release 0.2.1 builds them: 3 positions and 25 replays, on the market oracle's `price()` at every block of EV-1; the looper's counterpart at the E1 line point (M = LLTV 0.915, no_delay, same LTV) sells $5,285 of collateral one block after its breach and pays $82 of keeper and protocol fees (`research/recall-dataset/data/RESULTS.md`, E1). Recall from cooling venues is counterfactual only: no sUSDe DV over real sUSDe can be created today (B3); run it as `policy_scenario = susde_dv_fixed` with recall = the DV's USDC idle. A volatile, delayed-class line (ETH) is a cross-asset segment (rung 5, 8-Hour Carry): label it so and keep it out of looper articles | Committed (membrane-app, §8.1): a 1-minute grid for 2025-10-10T00:00Z–10-11T23:59Z (Chainlink ETH/USD, BTC/USD, stETH/ETH; Binance ETH, BTC, USDe; the Curve USDe 1-unit quote); Aave and Morpho params at block 23,543,615 (Aave: WETH, WBTC, wstETH, USDC, USDT only); repay distributions (Aave 3,111 events on 4 chains, Morpho 886); the Aave census (2,350 accounts, 2 with USDe-family collateral, $19.9K). Known defect: the round log matches 0 of 107 Aave per-block prices; the cause is now known (§7.2, `research/recall-dataset/data/chain/e1/census_feeds`). The owner's raw pull is committed at `research/recall-dataset/inputs/oct10/` (the 3,111 Aave and 886 Morpho rows and the 343-round log; OQ-14). Pulled 2026-10-04 (`research/recall-dataset/data/chain/e1`, 20 tables): Aave params, e-modes and liquidations, Morpho markets, oracles and liquidations, Chainlink rounds, USDe trades and Curve depth over blocks 23,549,570–23,552,570, plus the census window 23,543,616–23,557,920 |

Event classes for the `events` table: E1 `wick`, E2 `venue_freeze`, E3 `util_lock`, E4 `oracle_dip`.
Cross-asset BTC events for the 8-Hour Carry join in P2. "8-Hour Carry" is not defined in the repo; this spec's
interim reading is carry on **delayed-class** collateral, the only class with an 8h window (OQ-10).

**Event windows** (`events.start_* / end_*`; SALR runs over these):

| Event | Start | End |
| --- | --- | --- |
| EV-1 | 23,549,570 (Oct 10 20:00:11Z; resolved from chain) | 23,552,570 (Oct 11 06:03:35Z; resolved from chain) |
| EV-2 | Nov 2 00:00Z per chain | Nov 12 23:59Z per chain |
| EV-3 | 24,908,285 (Apr 18 17:35:35Z), the exploit transaction (resolved from chain) | the first block after which Core USDC utilization stays below that block's `optimalUsageRatio` (read per block) for 24 consecutive hours. Not resolved: release 0.2.0 ends at 25,061,022 (May 10 00:11:35Z), a labeled fallback (below, MQ-7) |
| EV-4 | 25,829,822 (t0, 04:28:35Z) | 25,836,997 (t0 + 24h: the last block with ts ≤ t0 + 86,400 s; resolved from chain), which covers the delayed classes' liquidation band |
| EV-4s | 25,829,822 | 25,880,043 (t0 + 7 days: the last block with ts ≤ t0 + 604,800 s; resolved from chain; synthetic repricing path, §11 step 4) |

Sources: `research/recall-dataset/data/chain/e1/blocks`, `research/recall-dataset/data/chain/e3/anchors`,
`research/recall-dataset/data/chain/e4/blocks`. EV-1 keeps kaskad's block range; the blocks in force at 20:00:00Z
and 06:00:00Z are 23,549,569 and 23,552,552.

**The EV-3 end rule, read on chain.** Read strictly, the rule does not resolve. The reading: utilization =
debt / (`virtualUnderlyingBalance` + debt); "below" is strict; the scan starts at the lock onset (24,911,164, the
first block at or above optimal), because the start block itself sits below optimal
(`research/recall-dataset/src/sources/pull/e3/constants.ts:46-58`). `optimalUsageRatio` was 9200 at all 29,859
state-changing blocks of the pull, so the ARFC did not move it during the event. Utilization went above optimal at
some time on 121 of the 122 UTC days from Apr 18 to Aug 17
(`research/recall-dataset/data/chain/e3/usdc_utilization_daily`). From May 8 on, the sub-hour excursions that keep
the rule from resolving come from one EOA. It made 102 USDC withdrawals of $50M or more on 101 days, 100 of them in
the 23:00 UTC hour (about $129M each), and from May 8 on it supplied the USDC back in the 00:00 UTC hour
(`research/recall-dataset/src/sources/pull/e3/constants.ts:62-71`, from the Pool logs of blocks 24,908,285 to
25,772,285; about 40–60 min above optimal each time). It does not explain Apr 19 – May 7. Utilization was above
optimal for 6.4–24 h of every UTC day then (the lock and its aftermath), and inside the pulled flows (Apr 17 – May 11)
its withdrawals of $50M or more fall only on Apr 17, Apr 18 and May 8–10
(`research/recall-dataset/data/chain/e3/usdc_utilization_daily`, `research/recall-dataset/data/chain/e3/flows`).
Nor is every later day sub-hour: of the 102 UTC days from May 8 to Aug 17, 65 have less than 1 h above optimal,
4 have 1–2 h and 33 have 2 h or more (May 12–27, Jul 1–2 and Aug 5–6 among them). Release 0.2.0 therefore ends
EV-3 at a labeled fallback: excursions above optimal shorter than 1 h are ignored (the hourly `util_lock`
granularity of §7.2). That gives 25,061,022; 2 h gives the same block, and 15 or 30 min do not resolve
(`research/recall-dataset/data/chain/e3/anchors`, row `end`, tier `rule_fallback`). After that block, utilization
is above optimal for half or more of May 12–14, May 20–27, Jul 1–2 and Aug 5–6. Inside the window, 5 UTC days
reached ≥ 99.9% (Apr 19–23); the scan to Aug 17 finds 31 such days. The rule needs a call (MQ-7).

**Block and address kit.** Block numbers marked ~ are slot-time estimates (±2,000 blocks for E2/E3). Resolve
them with `cast find-block <unix_ts>` before pulling. Release 0.2.0 resolved the unmarked E1, E3 and E4 anchors
below from chain (`blocks` and `anchors` tables); E2's remain estimates.

| Event | Anchors | Addresses |
| --- | --- | --- |
| E4 | t0 25,829,822 (04:28:35 UTC); first manipulation 25,829,823; last 25,829,867; first liquidation 25,829,868 (04:37:47); last in the 3P fixture 25,829,928; last liquidation 25,829,936 (04:51:23, exact); t0 − 24h 25,822,643; t0 + 24h 25,836,997; t0 + 7d 25,880,043; vault exit 25,830,298 (06:03:59). Source: `research/recall-dataset/data/chain/e4/blocks`, `research/recall-dataset/data/chain/e4/liquidations`, `research/recall-dataset/data/chain/e4/flows` | Morpho Blue `0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb`; market USDC `0x1e9d614631a7df0ec07fb05b2c8cb2491575fd1a63a33bf187a6afb295a4fc64`; market USDT `0x6acd18854e43f93f5a90446004c35c72a68af1ad99f08cb247782ce6457914ca`; IRM `0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC`; oracle `0x217d6DdCDB95112C51657F6270e8C079CFDB51f0`; Pendle market `0x13285bcbc27f92b47b4edb99d744c07b48c977c0`; PT `0xeCfaFdC7741323a945A163ed068B5a3C43483957`; YT `0xa8bd3b21291ace53927b35563fc80615919e63d7`; SY `0x9487bd5a3b16ecb5f3184453e3ee75b800141648`; Pendle router `0x888888888889758f76e7103c6cbf23abbf58f946` (the `readState(router)` argument); reUSD `0x5086bf358635b81d8c47c66d1c8b9e567db70c72`; Curve reUSD/USDC `0xf74c91b36c26543a0aa820bef407a577e5498bf0`; oracle `BASE_FEED_1` `0x77ee147391eac11c92817e771860ff4aad265d89`. **Resolved** (was "to resolve"; `research/recall-dataset/data/chain/e4/metamorpho_vaults_t0`, `research/recall-dataset/data/chain/e4/market_suppliers_t0`): five MetaMorpho vaults hold the USDC market id in their `withdrawQueue` at t0. The largest is bbqUSDC (V1.0) `0xbeefff209270748ddd194831b3fa287a5386f5bc` ($3.71M in the market, withdraw-queue index 5 of 23, 0-based, so the 6th market in the queue; totalAssets $14.85M), then safe-bbqUSDC (V1.1) `0xbeef390d2e65d6e43a67875106d4a48f700f2832` ($1.00M); the other three hold under $1. USDT market: bbqUSDT (V1.1) `0xa0804346780b4c2e3be118ac957d1db82f9d7484` ($4.65M) and safe-bbqUSDT (V1.1) `0xbeef0c18715acddc14a3123a608f491319f1c28c` ($1.00M). Vault V2 adapters supply $63.70M of the USDC market's $77.97M (82%, 10 V2 vaults; the largest parent `0x55c1b6e461a6334b567baf0feb5d728715446f05` with $25.29M) and nothing in the USDT market |
| E3 | exploit 24,908,285 (17:35:35 UTC; tx `0x1ae232da212c45f35c1525f851e4c41d529bf18af862d9ce9fd40bf709db4222`; 1,465 blocks before the old estimate ~24,909,750); lock onset 24,911,164 (Apr 19 03:12:47Z, the first block at or above optimal); full lock 24,911,858 (Apr 19 05:32:11Z, the first block at ≥ 99.9%); E3 exit curves start at these two blocks; fallback end 25,061,022 (May 10 00:11:35Z). Source: `research/recall-dataset/data/chain/e3/anchors`, `research/recall-dataset/data/chain/e3/usdc_utilization`. Estimates: Apr 22 00:00Z ~24,933,155; Apr 24 23:59Z ~24,954,640; May 4 23:59Z ~25,026,270 | Aave v3 Core Pool `0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2`; aEthUSDC `0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c`; variableDebtEthUSDC `0x72E95b8931767C79bA4EeE721354d6E99a61D004`; USDC `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48`; IR strategy `0x9ec6F08190DeA04A54f8Afc53Db96134e5E3FdFB` (address-book value on 2026-10-04; at each block read `getReserveData(USDC).interestRateStrategyAddress` and `getInterestRateDataBps(USDC)`; it was the strategy at every state-changing block of the pull, with `optimalUsageRatio` 9200, `research/recall-dataset/data/chain/e3/usdc_utilization`). **Resolved** (was "to resolve"; `research/recall-dataset/data/chain/e3/metamorpho_ranking_start`): the largest MetaMorpho USDC vault at the start block is steakUSDC (V1.0) `0xbeef01735c132ada46aa9aa4c54623caa92a64cb`, totalAssets $195.16M; next bbqUSDCreservoir $133.57M and gtUSDC $102.30M. Its queue walk held $50.6M at the start and $7.74M at its low, block 24,912,785 (`research/recall-dataset/data/chain/e3/metamorpho_hourly`) |
| E2 | Nov 2 00:00Z ~23,708,340; Nov 3 ~23,715,505; Nov 6 ~23,736,990; Nov 12 23:59Z ~23,787,130; non-Ethereum chains need their own lookups | not yet resolved (MQ-7) |
| E1 | 23,549,570 = Oct 10 20:00:11Z (in force at 20:00:00Z: 23,549,569); last block before ETH fell 23,549,825 (20:51:11Z); first Aave liquidation 23,549,836 (20:53:23Z); ETH low 23,549,973 (21:20:59Z); 23,552,570 = Oct 11 06:03:35Z (in force at 06:00:00Z: 23,552,552). Source: `research/recall-dataset/data/chain/e1/blocks` | Chainlink ETH/USD, two aggregators (`research/recall-dataset/data/chain/e1/census_feeds`): Aave's WETH source `0x5424384b256154046e9667ddfaaa5e550145215e` reads aggregator `0x7c7FdFCa295a787ded12Bb5c1A49A8D2cC20E3F8`; the public ETH/USD proxy `0x5f4ec3df9cbd43714fe2740f5e3616155c5b8419` reads aggregator `0x7d4e742018fb52e48b08be73d041c18b21de6fb5`, the one the census's round log holds; Aave USDe source `0xC26D4a1c46d884cfF6dE9800B6aE7A8Cf48B4Ff8`; Aave sUSDe source `0x42bc86f2f08419280a99d8fbEa4672e7c30a86ec`; USDe `0x4c9EDD5852cd905f086C759E8383e09bff1E68B3`; sUSDe `0x9D39A5DE30e57443BfF2A8307A4256c8797A3497`; Curve USDe/USDC `0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72` (it existed on Oct 10; the deepest USDe pool then was FRAX/USDe `0x5dc1bf6f1e983c0b21efb003c105133736fa0743`, `research/recall-dataset/data/chain/e1/curve_pools`); Morpho sUSDe/USDT market `0xdc5333039bcf15f1237133f74d5806675d83d9cf19cfd4cfdd9be674842651bf` |

sUSDe's cooldown changed in mid-March 2026; reports call the new value a dynamic 1–7 days [L]. On chain
`cooldownDuration` went from 604,800 s to 86,400 s at block 24,669,809 (2026-03-16) and was still 86,400 s at the
E3 start, with no change event in between (`research/recall-dataset/data/chain/e3/susde_cooldown`). That variable
holds one value, 1 day, not a range.
E3 and E4 must read `cooldownDuration()` at the event block. One day exceeds 8h, so the cooldown path returns 0
inside any W and inside EV-1 and EV-4. EV-3 (21.3 days) and EV-4s (7 days) last longer than one day.

---

## 6. Exit models

Each model turns block-level state into dollars returnable by a keeper call at a slippage limit. They feed two
different things, which the draft blended:

- **Membrane recall** (E_t, §4.2): the `CuratorVault` model in §6.1, with the external models supplying
  `venueLiquid_q` for each DV or direct queue entry.
- **Incumbent exits and Membrane's collateral sale** (X's sale discount; incumbent unwinds): the external
  models in §6.2, including the Pendle and DEX rows. The DEX model also prices the counterfactual
  `return_leg = dex_nonusdc` (§3.3). membrane-app's `scripts/lib/depthCurve.mjs` already builds slippage-bounded
  depth for sUSDe, scrvUSD and sUSDS (§8.1).

P0 needs §6.1, the pool, vault queue-walk, Vault V2, Pendle and cooldown rows of §6.2, and a DEX-depth model
for the launch collateral (sUSDS, scrvUSD) so the sell wall can be priced (§3.5).

### 6.1 Membrane recall model (`CuratorVault` → DV → Transmuter)

Inputs per block: `CuratorVault` CDT buffer and idle USDC, queue order and caps, share supply, the owner's
`depositPrincipal`; per DV: USDC idle, CDT buffer (counted by the probe only), the vault's share of the
external position, and the external model's `venueLiquid`; Transmuter: `cumulativePairedDeposited`,
`cumulativePairedSwappedIn`, CDT balance, `seniorRefillEscrow`, `usage_fee`. Output: E_t per §4.2.

**Synthetic `CuratorVault` (pre-launch).** No `CuratorVault` exists on chain before launch, so every cell gets
one USDC vault `cv-syn-<cluster>-<venue>`:

- Its depositors are only the cell's N size-line positions (N = 1, 10, 100 or N_cap, §4.4): the subject with
  `depositPrincipal = P` and N − 1 clones with `depositPrincipal = P_med`. Let Σ = P + (N − 1)·P_med. No
  lenders, no redemptions.
- `bufferTargetWad = 0` (vault id `cv-syn-<cluster>-<venue>-b0`), so CDT buffer = idle USDC = 0 at the start
  block. Sensitivity case: 5% (vault id `cv-syn-<cluster>-<venue>-b5`).
- One queue entry: a DV of the variant that matches the external venue, `venueCap = Σ`. The DV uses
  `bufferBps = 500`, half pre-converted to CDT (`DeploymentVaultBase.sol:254-255`): USDC idle = CDT buffer =
  2.5%·Σ, external position = 95%·Σ, and no other `CuratorVault` uses the DV.
- Write these as `venue_state` rows with `layer = curator_vault | dv`.

**Transmuter scenarios** (written as `transmuter_state` rows, §7.1).
- `TM-unbound`: caps never bind. Fee 1% under `return_leg = master`, 0 under `carry` and `dex_nonusdc`.
- `TM-launch-k`, k ∈ {1, 10}, until OQ-8 gives the owner's figures. Under `master`: LP floor room = CDT
  inventory − escrow = k·Σ at the start block, u₀ = 0, and each conversion updates u. Under `carry`: only
  inventory (k·Σ) binds execution; no fee and no LP floor.
- At 1x a `TM-launch-k` line cannot differ from `TM-unbound`: it converts once, at u₀ = 0 (fee = `usage_fee`),
  and k·Σ ≥ Σ covers any recall ≤ 0.95·Σ. Release 0.2.0 confirms it: 0 of 1,039 E4 call-replays differ
  (`research/recall-dataset/data/RESULTS.md`, "Return leg, Transmuter scenario, fill bound"). The scenarios can
  differ only where several conversions share one budget (the 10x, 100x and cap lines, where u and the fee
  rise) or where u₀ > 0 (OQ-8's figures).

**Probe defects.** Model each DV and the vault probe as the code does today (B1, B2, B7; on carry also the 5%
haircut and public LP-floor room of B15) under `policy_scenario = baseline`, and with corrected probes under
`policy_scenario = probe_fixed`.

**P0 check of this model.** No on-chain vault exists to fork against, so P0 checks the model by reproducing
exactly: (i) the §4.3 worked example (E = $1,000 → code-form X = $442,318); (ii)
`test/Stream4/VenueRecall_InstantLane.t.sol:286-306`, run under that fixture's parameters, not the deploy
ones: M = 90%, B = 87%, `liqFee` 5%, `liqDebtMinimum` = the 100 CDT library default, basefee 0 so the stipend
is 0 (`Stream4LEFixture.t.sol:133`; `VenueRecall_InstantLane.t.sol:26-30,65-72`). Expected: the whole debt of
950 is recalled; remaining collateral = C − callerFee − protoFee on the 615.4 target (under the deploy 2,000
CDT minimum the base would be the whole 950); (iii) `test/Stream4/VenueRecall_Partial.t.sol:25-39` (ask 500,
venue cap 200 → 200 applied, no ban). Contract parity is gate 2 (§8.2, P2).

### 6.2 External exit models

Tiers as in §5.

| Venue type | Examples | Exit path | Capacity by the keeper call (model output) | State per event block | Validation (what a real exit got) |
| --- | --- | --- | --- | --- | --- |
| Pool lending | Aave v3 Core USDC, USDT | `Pool.withdraw` | `min(position, virtualUnderlyingBalance)`; 0 if paused. Inflows: repays, liquidation repays, and supplies (only if not frozen and under the supply cap). **Borrowers compete with withdrawers** | `getVirtualUnderlyingBalance`, `USDC.balanceOf(aToken)` (for the B1 code probe), `getReserveData` (rates, indexes, flags, caps), `getInterestRateData`, `getReserveDeficit`; logs Supply / Withdraw / Borrow / Repay / LiquidationCall / FlashLoan | Fork at the block: largest non-reverting `withdraw` = model ± 1 unit; each `Withdraw.amount` ≤ pre-tx available |
| Vault, queue walk | MetaMorpho V1.0/V1.1, Euler Earn | `withdraw`; queue walk; all or nothing per call | Σ over the withdraw queue of `min(vault supply_i, market available_i)`, capped by the position. Reallocation is neutral for the vault | `withdrawQueue`, `config(id)`, `market(id)`, `supplyShares`; logs MorphoBlue Supply / Withdraw / Borrow / Repay / Liquidate, vault Withdraw, reallocations | Fork: `maxWithdraw` = largest successful `withdraw`; each vault `Withdraw` decomposes into the inner market `Withdraw`s |
| Vault, adapters | Morpho Vault V2 | `withdraw` (idle + liquidity adapter); `forceDeallocate` for other adapters at ≤ 2% penalty | Below the penalty: idle + liquidity adapter. At ≥ penalty p: plus adapter liquidity × (1 − p). **Membrane-reachable = 0** (V2 hard-codes `maxWithdraw` = 0; B2) | `liquidityAdapter`, adapters, `forceDeallocatePenalty` | Fork: largest successful `withdraw`; `forceDeallocate` + `withdraw` net |
| Pendle PT (collateral sale, incumbent unwind) | PT-sUSDe, PT-reUSD | `swapExactPtForSy` → SY redeem → underlying exit | Closed form below; AMM only, **a lower bound** (limit orders are not reconstructable before 2026-03-11 [L: a source comment "11/3/2026" read as day/month]); chained to the SY output token's model. The AMM refuses pushes past a 0.96 PT proportion | `readState(router)` (router-specific fee), `_storage()`, PY index, `SY.exchangeRate`; logs Swap, UpdateImpliedRate, OrderFilledV2 | Replay every `Swap` in the event window: predicted `netSyOut` = observed |
| Cooldown asset | sUSDe | `cooldownShares` → wait → `unstake`; or a DEX sale (collateral and incumbent paths only) | Cooldown leg: 0 if `cooldown_s` exceeds the time to the call. DEX leg: Σ over pools of marginal depth at s, chained USDe → USDC | `cooldownDuration()` (from `CooldownDurationUpdated`); per pool `get_dy` / Quoter at the block, fee, A, balances | Replay each `TokenExchange` / `Swap`: `get_dy` at the pre-tx state = `tokens_bought` |
| DEX depth (launch collateral) | sUSDS, scrvUSD | DEX sale through the deepest USD pools; if the token has an instant ERC-4626 redeem path, a second bound uses it | Σ over pools of marginal depth at s | per pool `get_dy` / Quoter at the block | Replay each swap in the event window |
| Queued vault (P1) | Maple syrupUSDC, ERC-7540 (Centrifuge), reUSD queue mode | request → (permissioned) settle → claim | FIFO (Maple): processed shares beyond the queue ahead of Membrane. Epoch pro-rata (7540): fill fraction × request if the epoch settles in time. No settlement ⇒ 0. Tails reach 30 days (Maple docs [L]) or quarterly windows (reUSD docs [U], not fetched) | Maple queue ids and requests; 7540 `pendingRedeemRequest`, `claimableRedeemRequest` (polled; no Claimable event); logs RequestCreated / RequestProcessed, RedeemRequest, Withdraw | Predicted vs realized latency per request in the 30 days before the event |
| Return leg to CDT | Transmuter | master: `transmute(false, …)` 1:1 (public path); carry: `retireForVault` + `convertRecallForVault` 1:1, fee-free (§3.3) | master: `min((1 − f)·min(venue output, LP floor room), CDT inventory − escrow)` (the LP floor bounds the USDC offered, the inventory bounds the CDT received, §3.3); carry: `min(venue output, CDT inventory − escrow)`, where a reverted conversion reverts the vault's recall and bans it (§4.2, B16). Both sit after the `CuratorVault`'s probe (5% haircut and public LP-floor room under `baseline`, B15). Fee: master 100–500 bps by utilization, carry 0; a separate column, never slippage | Transmuter counters (§6.1) | Unit-tested in repo (`test/Stream4/*`, `test/DeploymentVault/*`) |

**Vault V2 in E4.** Vault V2 adapters supplied 82% of the E4 USDC market at t0 ($63.70M of $77.97M,
`research/recall-dataset/data/chain/e4/market_suppliers_t0`). They are not a recall venue: a DV over a Vault V2
reads 0 (B2). Their withdrawals reach a Membrane replay only through the market's observed liquidity, which the
queue walk of the DV's MetaMorpho vault reads (§11 step 3).

**Pendle depth closed form** (Market V7 `MarketMathCore`). Symbols local to this formula: N_pt = PT reserve,
N_a = SY reserve in asset terms, ρ(x) = exchange rate after selling x PT, φ_pt = fee factor. With
τ = expiry − t: `rateScalar = scalarRoot·365d/τ`; `p₀ = N_pt/(N_pt + N_a)`;
`rateAnchor = e^{lastLnImpliedRate·τ/365d} − logit(p₀)/rateScalar`;
`ρ(x) = logit((N_pt + x)/(N_pt + N_a))/rateScalar + rateAnchor`; `φ_pt = e^{lnFeeRateRoot·τ/365d}`.

- Mid reference: `ρ* = ρ(0)/((1 − s)·φ_pt)`, `x* = clip(σ(rateScalar·(ρ* − rateAnchor)), ≤ 0.96)·(N_pt + N_a) − N_pt`,
  `x* = 0` if `s ≤ 1 − 1/φ_pt`. x* is in PT; dollars = `x*·(1 − s)/ρ(0) × asset_usd`.
- NAV reference (§6.4): `ρ*_nav = 1/((1 − s)·φ_pt·π_nav)`, π_nav = the oracle's PT→asset rate; `x* = 0` if
  `ρ(0) > ρ*_nav`; dollars = `x*·(1 − s)·π_nav × asset_usd`. Store both, tagged by `slippage_ref`.
- Multi-block sales report two bounds: no-recovery (sales stack) and full-recovery (each block uses the
  observed state).

**Chaining.** An exit that passes through several legs (PT → SY → sUSDe → USDC; sUSDe → USDe → USDC; reUSD
instant → sUSDe → … [U: reUSD's instant-redemption asset is from an unfetched doc]) returns the minimum over
legs, with slippage compounded multiplicatively.

### 6.3 Fill rule

- **Inside Membrane:** first-come in keeper-call order (§3.3). This is code, not a modeling choice.
- **At the external venue** (Aave, Morpho, DEX): there is no queue. A withdrawal succeeds against the liquidity
  left at its position in the block, or it reverts. Three bounds, each its own cell (`fill_rule`):
  - **front:** `m(b) = min(r_q(b), Λ_start(b))`;
  - **pro-rata:** `m(b) = min(r_q(b), V(b)·r_q(b)/(r_q(b) + Q(b)))`;
  - **back:** `m(b) = min(r_q(b), Λ_end(b))`.

  Here `r_q(b)` = the DV's request to its external venue in block b (the `CuratorVault`'s remaining pull at
  queue entry q, less the DV's USDC idle, capped at `share_q`); `Λ_start(b)`, `Λ_end(b)` = observed available
  liquidity at the start or end of block b minus Membrane's earlier pulls; `V(b)` = `Λ_start(b)` + inflows in
  b; `Q(b)` = observed Withdraw + Borrow amounts in b plus displaced demand (the part of each observed
  Withdraw or Borrow that the bound left unfilled, carried to b+1). The result is `venueLiquid_q(b)` for §4.2.
- **Queued venues:** the contractual rule (Maple FIFO; ERC-7540 pro-rata within a requestId).
- Evaluate `m(b)` only at the blocks where the harness's engine recalls (§8.2).

### 6.4 Slippage levels

Report **10, 50 and 200 bps** against the venue's NAV mark (par for USDC / USDT / USDe; `convertToAssets` for
sUSDe; the replay's oracle mark for PT). 10 bps is a normal stable swap. 50 bps is a stressed but orderly exit,
below the Transmuter's 100 bps base fee. 200 bps sits under Morpho's liquidation incentive at LLTV 91.5%
(`1/(0.3·0.915 + 0.7) − 1` = 261.7 bps) and equals Vault V2's maximum force-deallocate penalty. Par-exit venues
(Aave, MetaMorpho, Euler, queued) are labeled `par` and show one value. Store DEX depth curves against the
pre-trade mid and record both `mid_px_usd` and `nav_px_usd`: in E1, depth vs mid and depth vs par tell opposite
stories. The sell-wall discount (§3.5) uses the realized slippage at size X, not this grid.

### 6.5 Classification fit

The draft calls the exit model "prong 2 of the venue classification (the withdrawal path back to CDT)". No
venue classification exists in this repo (no "prong" anywhere). Until the owner cites its source (OQ-9), this
spec uses: prong 1 = underlying asset (`venues.underlying`), prong 2 = this section's models, prong 3 = left
to the classification layer. Prong-2 output maps to the protocol's three bands (`VaultLens.liquidityBands`):
instant, coolingWithEta, structurallyIlliquid.

---

## 7. Schema

### 7.1 Tables

Thirteen tables. Seven are replay inputs (`venues` … `positions`), `replays` holds the outputs, `hypotheses`
is the §12 search log, and the last four collect first-party data. Units: USD as float64; rates as APR float
(not WAD); LTVs as float 0–1; time as UTC int seconds; blocks as int64. Every `venue_state`, `exit_curves`
and `replays` row built from a proxy or an unvalidated model carries `proxy` and `proxy_err_usd`. Proxy order:
none < hourly < bound_best < bound_worst; a replay's `proxy` is the highest among its inputs. When an input has
paired `bound_best` / `bound_worst` rows (§7.2), the replay runs once on each side and records it in `bound`.
A replay whose inputs sit on both sides (one input `bound_best`, another `bound_worst`; for example the AMM-only
PT sale with the SY leg at NAV) keeps `proxy = bound_worst` by the same rule, but it bounds the outcome on
neither side: never quote it as a best or a worst case. The build counts such runs under the label
`proxy_sides_mixed` (release 0.2.0: 4,529 engine runs, `research/recall-dataset/data/RESULTS.md`, "What is
proxied"). Provenance tags without an error bound are labels, not proxy levels: `fork_replay` (a value read on
a fork replay) and `slot_estimated` (a block number estimated from slot time).

```text
venues          venue_id PK, chain_id, layer (external | dv | curator_vault), protocol, dv_variant (aave-v3 | erc4626 |
                yearn-v2 | susde | null), parent_venue_id, queue_index, adapter_type, asset, exit_asset,
                exit_chain (venue_id[]), exit_path, maturity_ts, underlying (prong 1), band (instant | cooling |
                illiquid), membrane_reachable (bool), fill_rule_contractual (none | fifo | prorata_epoch),
                venue_cap_usd, aum_cap_usd, dv_buffer_bps
events          event_id PK (EV-1 | EV-2 | EV-3 | EV-4 | EV-4s), name, chain_ids, start_ts, end_ts, start_block,
                end_block, class (wick | venue_freeze | util_lock | oracle_dip), path (real | synthetic_repricing), notes
venue_state     venue_id, block, ts, tx_index_range, supply, borrow, available_liq (the model's withdrawable amount;
                Aave: virtualUnderlyingBalance), underlying_balance (Aave: USDC.balanceOf(aToken), the B1 code probe),
                deficit, utilization, supply_rate, borrow_rate, optimal_usage_ratio, paused, frozen,
                active, borrowing_enabled (Aave reserve flags), accrued_to_treasury (Aave, USD), supply_cap,
                borrow_cap, queue_depth, cooldown_s, ln_implied_rate, mid_px_usd, nav_px_usd,
                depth_curve (slippage_bps -> usd), cdt_buffer, usdc_idle, proxy (none | hourly | bound_best |
                bound_worst), proxy_err_usd                                   PK (venue_id, block, proxy)
transmuter_state block, ts, cumulative_paired_deposited, cumulative_paired_swapped_in, transmuter_cdt,
                senior_refill_escrow, usage_fee, util_fee, scenario (TM-unbound | TM-launch-1 | TM-launch-10 |
                onchain)                                                      PK (block, scenario)
oracle_paths    event_id, oracle_id (incumbent | membrane_core | membrane_esa_max15 | membrane_esa_max25 |
                membrane_esa_max50 | fixed_curve | capped_discount_max | capped_discount_p99), block, ts, price_usd, market_px_usd,
                unpriceable (bool), proxy                                     PK (event_id, oracle_id, block)
exit_curves     venue_id, event_id, start_block, window_s (start_block to the evaluated call), slippage_bps,
                slippage_ref (nav | mid), aggregate_need_usd, fill_rule (front | prorata | back | contractual),
                amm_recovery (none | full | null), membrane_position_usd, returnable_usd, transmuter_fee_bps,
                proxy, proxy_err_usd
positions       position_key PK, event_id, protocol, chain_id, venue_id (the market or reserve borrowed from),
                wallet_hash, collateral, debt_asset, ltv,
                lltv_or_lt, size_usd (debt), deployed_usd (P, Membrane only), cluster_id, open_ts, close_ts
replays         replay_id PK, cell_key, mechanism (spec | census_compat), return_leg (master | carry | dex_nonusdc | n/a), event_id, cluster_id, protocol (aave | morpho |
                membrane), collateral, venue_id, curator_vault_id, ltv, ltv_map (same_ltv | same_buffer | own_safe_ltv, P2), infeasible,
                venue_proxy, size_line (1x | 10x | 100x | cap), serve_rank (only | first | median | last), size_usd, p_over_d,
                window_class (no_delay | delayed_w04 | delayed_w95 | delayed_optin_instant | n/a), m_used (temp_ltv |
                cap | n/a), m_value, oracle_id, rate_scenario (MR-CODE | MR-CARRY | MR-DESIGN-a-seed | MR-DESIGN-a-track | n/a), stress_scenario (off |
                gate_u95 | gate_u100 | n/a), bond_scenario (none | carry_code | carry_design | n/a),
                ov_scenario (ov0 | ova | n/a), tm_scenario, policy_scenario (baseline | probe_fixed |
                commit_partial_recall_unpaid | commit_partial_recall_paid | restore_to_M_nodelay |
                restore_gap_scaled | borrow_limit_at_B | delayed_usd_segment | recall_to_cure | recall_to_B |
                bonded_spread_floor | carry_ban_12h | susde_dv_fixed), borrower_policy (none | self_repay_0.5pp | self_repay_1pp), fill_rule (front |
                prorata | back), k_first_s, k_exp_s, t_breach_ts, t_arm_ts, t_sale_ts, breach_to_sale_s, n_calls,
                cured, cure_margin_usd, r_cure_usd, r_liq_usd, recalled_usd, recall_rolled_back_usd,
                raised_ltv_revert, conversion_revert_ban, landing_ltv, exposed_usd (code form), exposed_consistent_usd, rc, keeper_fee_usd, stipend_usd,
                protocol_fee_usd, transmuter_fee_usd, cdt_stranded_usd, liq_discount_usd, bad_debt_usd, venue_banned,
                bond_required_usd, bridge_required_usd (carry and dex_nonusdc lines; null otherwise), salr_bps,
                calm_gap_bps_yr, holding_days_median, proxy, proxy_err_usd, bound (best | worst | none)
hypotheses      hyp_id PK, ts, rung (0..7; 0 = baseline replay or mechanism correction), change, cell_key, result,
                verdict (pass | near_miss | miss | incomplete | n/a; n/a only on gate 1 spec rows), tier (raw |
                committed | n/a; gate 1 rows only),
                notes (the one-sentence story, verbatim)

recall_log      recall_id PK, chain_id, tx_hash, block, ts, log_index, position_id, owner_hash, curator_vault_id,
                call_kind (arm | cure | break | expiry | immediate), seconds_since_breach, amount_requested,
                amount_received, skip_reason (VenueRecallSkipped.reason | zero_retrievable | not_reached | null),
                venue_banned_until, keeper_fee_usd, gas_truncated (bool | null)            -- post-launch
recall_legs     recall_id, leg_index, curator_vault_id, dv_id, external_venue_id, usdc_withdrawn, cdt_stranded,
                transmuter_offered, transmuter_received, transmuter_fee                    -- post-launch
intents         wallet_hash, source (forecast | replay), venue_id, curator_vault_id, collateral, ltv, size_usd, ts
funnel_events   wallet_hash, stage (connect | forecast | replay | alert | cohort | position), ts
```

`cell_key` is the hash of (mechanism, return_leg, stress_scenario, bond_scenario, event_id, cluster_id, protocol, collateral, venue_id, curator_vault_id,
ltv band, ltv_map, size_line, serve_rank, window_class, m_used, oracle_id, rate_scenario, ov_scenario,
tm_scenario, policy_scenario, borrower_policy, fill_rule, bound). A cell's replays vary only over cluster
members and the keeper-latency grid.

Column notes (the columns release 0.2.0 writes, `research/recall-dataset/src/schema.ts`):

- `venue_id` = `<protocol>:<chain_id>:<address or market id>` for an external venue (for example
  `morpho-blue:1:0x1e9d…fc64`, `metamorpho:1:0xbeef…f5bc`), and `cv-syn-<cluster>-<venue>-<variant>` (release
  0.2.0 writes variant `b0`, the `CuratorVault` with no buffer) or `dv-<venue>` for the synthetic layers
  (`research/recall-dataset/data/venues.csv`). `positions.venue_id` is part of the §11 step 3
  cluster key.
- `n/a` on `replays`: incumbent rows carry `return_leg`, `window_class`, `m_used`, `rate_scenario` and
  `tm_scenario` = n/a; `census_compat` rows carry `return_leg`, `m_used`, `rate_scenario` and `tm_scenario` =
  n/a (`research/recall-dataset/data/replays.csv.gz`). E1 `spec` rows
  carry `m_used = n/a`, because each account's M is its own census line (LT = hf·D/C), so one E1 cell mixes
  members with different M.
- `oracle_paths` on a multi-collateral event (EV-3) holds the shared underlying leg of `membrane_core` (the USDe
  3,600 s Curve TWAP). A basket's path is its vault rate × that leg, or $1 for a USDT or DAI underlying; rebuild
  it from `research/recall-dataset/data/chain/e3/underlying_prices`. The key has no collateral column.

`hypotheses.verdict`: `pass` = all four clean-story tests hold; `near_miss` = exactly one fails, and if that
one is Material, by less than 50 bps of equity; `miss` = otherwise; `incomplete` = a test cannot be decided
from the data held (no MR-DESIGN sibling, no SALR or calm history, or the §11 Material case with h unknown and
signs that differ).

Gate 1 (§8.2) writes two `hypotheses` rows per census row, both with `rung = 0`,
`cell_key = census:<chain>:<user>` and the same `tier`:

- `change = census_compat`: `result` = the compared fields (`outcome`, `closedAtIndex`, `breaches`, `sales`,
  `excluded`, `membraneClosedUsd`, `membraneOneRepayUsd`) as JSON; `verdict = pass | miss` by the §8.2 gate 1
  rule (at `tier = committed`, the rounding envelope), with the literal ±0.005 verdict recorded in `result`;
- `change = spec`: `result` = the same fields from the `mechanism = spec` run and their difference from the
  `census_compat` row (the mechanism correction) as JSON; `verdict = n/a`, because that difference is a
  result, not a gate failure (§8.2);
- `tier = raw` (an unrounded re-run on the raw pull) or `committed` (the published files, rounded to cents).
  Every other row has `tier = n/a`.

Public outputs use aggregates only. Per-wallet rows stay internal: wallets are stored as salted hashes, with
the raw address only in the internal store. Store, retention and access control are product-side decisions
outside this repo (OQ-10). Release 0.2.0 facts: the built tables carry only salted hashes, made with the repo's
dev salt, which is not private (`research/recall-dataset/data/MANIFEST.json`, `wallet_hash_salt`). Some
committed inputs carry raw addresses: `research/recall-dataset/data/chain/e3/positions_start` (`user`),
`research/recall-dataset/data/chain/e3/flows`, `research/recall-dataset/data/chain/e3/crosscheck` (`key`, 6
borrower addresses), and the owner's files in `research/recall-dataset/inputs/oct10/`. The E4 and E1 chain tables
hash wallets but keep tx hashes, which identify them. The calibration reports in
`research/recall-dataset/data/calibration/` key accounts as `<chain>:<salted hash>` with the same salt
(`walletKeys` in `gate1-report.json` and `gate1-raw-report.json`; release 0.2.1). Whether the raw inputs may stay
in the repo is OQ-10.

### 7.2 Loader contract

The harness has no DataFrame contract. Its loader is TypeScript over committed columnar JSON (membrane-app
`evm-migration` @ `28c674d`, `lib/position-sim/scenario.ts:10-27`, `types.ts` `PricePath`):

```ts
export interface Oct10Series { startTs: number; stepSeconds: number; count: number;
  columns: Record<string, (number | null)[]>; carried: Record<string, number[]> }
export interface Oct10Manifest { name: string; windowStartUtc: string; windowEndUtc: string;
  resolution: string; sources: { series: string; source: string; file: string }[]; caveats: string[] }
export interface PricePath { startTs: number; stepSeconds: number; count: number;
  series: Record<string, (number | null)[]>; provenance: Provenance }
```

Index: minute i ↔ ts = `startTs + 60·i` (UTC s); `startTs = 1760054400`, `count = 2880`. An oracle cell is the
last Chainlink round with `updated_at_ts ≤ startTs + 60·i` (minute-start in force; `main`'s file uses minute-end
cells, a lookahead — do not use it). A null is a gap, never filled in storage; `priceAt` forward-fills on read.
USDe is priced from Binance spot (`usdeSpot`), not from an oracle. A block-clock step reads `chainlink_rounds.csv`
(`feed, updated_at_ts, block_number, log_index, answer_float`) with the harness rule: the price at an event in
block N is the last round with block < N, or block = N and `log_index` < the event's (`scripts/build-evidence.ts:188-316`).
That round log matches 0 of 107 Aave per-block prices (median |residual| 0.81%); carry it as `proxy_err_usd`.
The cause is now known (B22). The round log reads the public aggregators: its `aggregator` column names ETH/USD
`0x7d4e…6fb5` (behind proxy `0x5f4e…8419`) and BTC/USD `0x4a34…84f1`
(`research/recall-dataset/inputs/oct10/chainlink_rounds.csv`), and these reproduce the census's minute columns on
2,880/2,880 minutes. Aave priced WETH from its own source aggregator `0x7c7f…20e3f8` (behind `0x5424…215e`).
Aave's price at N − 1 equals that aggregator's newest round on 147 of 302 liquidation legs and the public
aggregator's on 0 of 302 (`research/recall-dataset/data/chain/e1/census_feeds`).
`census_compat` keeps the census's round log, because that is what reproduces the census. A leg that must equal
Aave's own price reads `AaveOracle.getAssetPrice` at N − 1
(`research/recall-dataset/data/chain/e1/aave_liquidations`).

membrane-app's Curve column (`usdeOnchain`) is a minute-**end** value: it equals the `get_dy` of the address kit's
Curve USDe/USDC pool at the end of its minute on 222/222 grid ticks
(`research/recall-dataset/data/chain/e1/usde_price_path`, B21). Forward-filling it inside its minute is a lookahead
of up to 60 s, like `main`'s oracle cells.

The new loaders below emit §7.1 rows and read prices only through this contract.

| Loader | Returns | Index | Notes |
| --- | --- | --- | --- |
| `load_venue_state(venue_id, start, end)` | `venue_state` rows | `(venue_id, block, proxy)`, unique, sorted | Event-driven: `eth_call` at every block that holds a venue event, plus start and end, forward-filled. Hourly only for `util_lock` / `venue_freeze` after start + 1h, with `proxy=hourly` and `proxy_err_usd` = the largest intra-hour change rebuilt from logs |
| `load_transmuter_state(start, end, scenario)` | `transmuter_state` rows | `(block, scenario)` | Pre-launch: scenario rows only |
| `load_oracle_path(event_id, oracle_id)` | `oracle_paths` rows | `block` | E4 needs the oracles of §11 step 4 on EV-4 and EV-4s |
| `build_exit_curve(venue_id, event_id, window_s, slippage_bps, aggregate_need_usd, fill_rule, requests)` | cumulative returnable curve `returnable_usd(b)` at the requested blocks; `returnable_usd` = the value at the last request | `(venue_id, event_id, start_block, window_s, slippage_bps, slippage_ref, aggregate_need_usd, fill_rule, amm_recovery, proxy)` | `requests: list[(block, usd)]` are the DV requests `r_q(b)` the harness produces; carries `membrane_reachable`, `exit_asset`, `proxy` |
| `build_recall(replay_id, position, block)` | E_t and its parts (§4.2) | `(replay_id, block)` | Membrane model, §6.1 |

Null policy: a missing field is null, never zero. A model that cannot run at a block writes two rows that
differ only in `proxy` (`bound_best`, `bound_worst`), never a single guess. Release 0.2.0 applies it to venue
liquidity past the end of a pull: the bbqUSDC queue walk is pulled at every block t0 − 300 … t0 + 600 only, so a
run that reads it later is written on both sides. `bound = best` holds the last pulled walk; `bound = worst`
gives the venue Λ = 0 (`research/recall-dataset/data/RESULTS.md`, "What is proxied"). Λ = 0 is the extreme worst
side; a tighter one needs the walk pulled further.

### 7.3 Post-launch sources

| Table / surface | On-chain source |
| --- | --- |
| `recall_log` | `LiquidationEngine.VenueRecalled` (`:668`), `VenueRecallSkipped` (`:672`; reasons `banned`, `no_gas_view`, `view_revert`, `no_gas_call`, `call_revert`, `zero_delta`), `Cdp.VenueRecallSucceeded` (`:952`), `Cdp.VenueLiquidationFailed` (`:949`), `CuratorVault.RecallServed` (`:435`; `requested`, `sent`). `call_kind` from `LiquidationTimerStarted` (`:657`, arm) and `LiquidationOutcomeFinalized.outcome` (`:654`; a cure is outcome Immediate with debt repaid = Σ `VenueRecalled`). `keeper_fee_usd` from `CallerFeePaid` (`:680`) × oracle price. `skip_reason = zero_retrievable` only when the walk reached the venue (it comes, in `getDeployedTo` order at block − 1, before a venue that has an event; or no `no_gas_*` skip was emitted and Σ `VenueRecalled` < the accrued debt), because that skip emits nothing. A venue after a `no_gas_*` skip, or after the debt was covered, is `not_reached`. A failed `globalVenueBannedUntil` read also skips silently (`LiquidationEngine.sol:1423-1426`). `seconds_since_breach` from `Oracle` price history. `gas_truncated` from a trace (null without one) |
| `recall_legs` | The DV's ERC-4626 `Withdraw` (owner = the `CuratorVault`) in the same tx; `usdc_withdrawn` = `Withdraw.assets` minus any CDT `Transfer` from the DV to the `CuratorVault` in that tx (the B7 fallback, which `Withdraw.assets` counts but the vault does not credit; log it as stranded). `Transmuter.Transmuted` (`Transmuter.sol:759`; offered, received, fee) |
| Live forecasts and alerts | `Cdp.positionDebt(positionId, owner)` → `venueRecallAmount` (`Cdp.sol:5110-5119`) is one capped sum: it reads un-accrued debt, includes globally banned venues, and counts an owner's claim once per position. For alerts, call `retrievableCdt(owner)` on each `getDeployedTo` venue with `globalVenueBannedUntil ≤ now`, split each owner's claim across their positions, and cap at the position's accrued debt. `VaultLens.liquidityBands(vault)` (`VaultLens.sol:172`) |

---

## 8. Harness integration

### 8.1 Provenance

The oct10 harness is in **membrane-app** and is written in **TypeScript**, not in `membrane-solidity`. Use branch
`evm-migration` at `28c674d` (2026-09-27). The default branch `main` (`0a1efd6`, 2026-09-07) is 110 commits
behind and holds a superseded census that made one repay per account; do not calibrate against it. The harness
has no version numbers: the draft's "v5" is the UI stamp "backtest v5" (`components/Defend/SimCannotSee.tsx:61`),
whose code is in no repo, and "v0" has no match anywhere. No "flat venue capacity (%/hr)", "controller policy"
or DataFrame exists. No TheGraph user-base script exists either: it was deferred pending an owner ruling
(`docs/badass-audit.md:339`). `docs/research-sims/`, cited by `docs/RESEARCH-LIQ-EXIT-MODEL-SIM.md:3`, is absent
from this repo.

| Item | Location (membrane-app) | Commit | Status |
| --- | --- | --- | --- |
| Harness core: delay timer and walk | `lib/position-sim/curePath.ts` (`DelayTimer` :147, `cureWalk` :278) | `evm-migration` `28c674d` (added `5764f0d3`) | classifies each minute (arm / hold / save / sell) |
| Membrane constants, repay-to-cap, $2,000 floor | `lib/position-sim/membrane.ts` | `28c674d` | constants drifted from `32056e97` (B9) |
| E1 census (the gate 1 target) | `scripts/build-evidence.ts` → `public/data/oct10-2025/evidence.json` | `28c674d` | 2,350 account rows (1,751 included); Aave only; credits no recall |
| Price loader | `lib/position-sim/scenario.ts` (`loadOct10`, `buildPricePath`, `priceAt`) | `28c674d` | contract in §7.2 |
| Dataset builder | `scripts/build-oct10-dataset.ts` → `prices-1m.json`, `protocols.json`, `manifest.json` | `28c674d` | manifest `generatedAt` 2026-09-15T03:17:19Z; window 2025-10-10T00:00Z–10-11T23:59Z; params at block 23,543,615 |
| Recall model (simulator only) | `lib/position-sim/compare.ts`, `membrane.ts:211-250`, `venues.ts` | `28c674d` | two fixed fractions (§8.2) |
| Venue history and DEX depth | `scripts/backfill-venue-history.mjs`, `scripts/lib/venue-reads.mjs`, `scripts/lib/depthCurve.mjs` | `28c674d` | depth at 0.1–10% cost for sUSDe, scrvUSD, sUSDS: a base for the §6.2 DEX model. The Aave reader uses the B1 probe (B10) |
| Raw E1 pull | `/Users/EBmic/Downloads/oct10_data` per membrane-app's scripts; the owner says the full delivery is in `~/Downloads/oct10_delivery` (2026-10-04) (`aave_liquidations_enriched.csv`, `chainlink_rounds.csv`, `fetch_chainlink.py`, `fetch_curve_depth.py`, `enrich_aave_positions.py`, `SOURCES.md`, `FINDINGS.md`, …) | committed in this repo at `research/recall-dataset/inputs/oct10/` (commit `870f052f`, 2026-10-04) | supplied (OQ-14 (i)): `aave_liquidations_enriched.csv` (3,111 rows), `chainlink_rounds.csv` (343 rounds), `morpho_liquidations.csv` (886 rows), sha256 in `PROVENANCE.md` there. The scripts, `SOURCES.md` and `FINDINGS.md` were not uploaded. The census re-run on the first two reproduces `evidence.json` byte for byte (`research/recall-dataset/data/calibration/gate1-raw-summary.md`). The mainnet rows match the E1 chain pull row for row: Aave 902/902, Morpho 247/247 inside EV-1 (21 more fall outside it), rounds 343/343. Matched is not equal in every field: 808/902 Aave rows and 340/343 rounds are, and the rest differ only by named, row-checked rules (0 unexplained). The Aave `pre_debt_raw` (37 rows) and `pre_collateral_raw` (36) net out the same user's earlier liquidations in the same block, the owner's `intra_block_seq` counts per debt asset (8 rows differ), `health_factor` (50) and `answer_float` (3) differ by float formatting only, and the `wstETH/ETH` feed is Chainlink's STETH/ETH aggregator (`research/recall-dataset/data/calibration/oct10-crosscheck.json`) |
| TheGraph user-base script | does not exist | — | use (b) below |

Two cautions on the census output. The landing figure "$67M kept" (`lib/position-sim/oct10Totals.ts`) sums the
whole cohort, excluded rows included; on the 1,751 included rows Membrane closes **more** than Aave ($54.16M vs
$47.45M). And the ETH/USD round log in the pull matches 0 of 107 Aave per-block prices (median residual 0.81%,
`evidence.json meta.anchor`; the cause is in §7.2). Do not quote either number publicly without this context.

**If an item is missing when P0 starts:**
- (a) Harness: the engine and the committed files are enough for gate 1 at the committed-file tolerance (§8.2).
  The unrounded tier needs `aave_liquidations_enriched.csv` and `chainlink_rounds.csv` from the owner. Without
  them, write gate 1 rows with `tier = committed` in `hypotheses` (§7.1). Both are committed now
  (`research/recall-dataset/inputs/oct10/`). Release 0.2.0 reports `tier = committed` only; gate 1 at
  `tier = raw` ran after the release and passes (§8.2), and release 0.2.1 writes both tiers into `hypotheses`. The E1 chain pull also rebuilds the 593 mainnet census
  rows without the owner's files: events, first blocks and `aaveClosedUsd` (±$0.005) match on 593/593
  (`research/recall-dataset/data/chain/e1/census_compare`). The 1,757 L2 rows come only from the owner's CSV
  (no L2 archive endpoint was pulled).
- (b) Positions: build `positions` from chain; no membrane-app script can. E4: every `MorphoBlue.position(id, user)`
  with `borrowShares > 0` at block 25,829,822 for both market ids, with users from `SupplyCollateral` / `Borrow`
  logs since market creation (membrane-app's Morpho adapter lists 129 markets and does not include E4's). E3:
  every Aave v3 Core user with USD-yielding collateral (sUSDe, USDe, PT-sUSDe, PT-USDe, sUSDS) and USDC or USDT
  variable debt at the E3 start block, from `Supply` / `Borrow` logs plus `getUserAccountData` at that block.
  Done in release 0.2.0: E4 `positions_t0`, 193 borrower-market positions (189 wallets; 148 in the USDC market, 45
  in USDT), with Σ borrow shares = `totalBorrowShares` in both markets
  (`research/recall-dataset/data/chain/e4/positions_t0_checks`); E3 `positions_start`, 354 accounts. sUSDS
  is not a Core reserve at the E3 start (USDS is). The Core USD-yielding reserves then are USDe, sUSDe, sDAI,
  syrupUSDT, eUSDe and 14 PT reserves (`research/recall-dataset/data/chain/e3/reserves_start`); the release also
  scores syrupUSDT, sDAI and eUSDe (MQ-11).
- (c) E1: the committed files hold the 1-minute grid, Aave params for WETH, WBTC, wstETH, USDC and USDT only, the
  Morpho market list, repay-distribution summaries and the Aave census. They hold no Aave USDe / sUSDe params, no
  Morpho per-event rows, no USDe trades and no Curve depth curves. Re-pull blocks 23,549,570–23,552,570 for those.
  Done 2026-10-04 (`research/recall-dataset/data/chain/e1`: `aave_params`, `morpho_liquidations`, `curve_trades`,
  `usde_depth`).

The repo's own harness plan (`specs/SIMULATION_HARNESS_PROMPT.md`) is a different, unbuilt Foundry design and is
stale (it says the delay defaults to 1h, `:74`). Do not cite it as harness authority. Public cross-checks used in
this completion: kaskad PR #11 (Oct 10 Aave replay) and the Wamia repo (E4 chain reads), §15.

### 8.2 Recall step

The recall step slots into the Membrane mechanism between breach and liquidation; the price loaders and
incumbent mechanisms stay as they are.

```mermaid
flowchart TD
    A["1 · Keeper call at block t<br/>first call after L > M, or a later<br/>cure, break or expiry call"] --> B["2 · Recall E_t<br/>CuratorVault buffer → idle → withdraw queue<br/>→ Transmuter (fee 1–5% master, 0 Carry); first-come; up to the whole debt"]
    B --> C{"Cured?<br/>(D − E_t) / C ≤ M"}
    C -- yes --> C1["Commit E_t · clear any timer<br/>keeper and protocol fee from collateral · X = 0"]
    C -- no --> D{"Sell now?<br/>instant mode (no-delay class or opt-in),<br/>or post-recall L′ > T,<br/>or timer expired, armed 8–16h ago"}
    D -- yes --> E["3 · Sell the exposed slice<br/>X = D·(L′ − B)/(L′·(1 − B)) − E_t (code form, §4.3) · commit E_t<br/>or revert LiquidationRaisedLtv if LTV would rise"]
    D -- "no: no timer, or timer 16h+ old (cleared)" --> F["Arm the 8h timer · commit E_t · nothing sold"]
    D -- "no: timer active" --> G["Revert TimerActive<br/>E_t rolled back · nothing changes<br/>(owner direction, not built: should not roll back, OQ-2)"]
    F -. next call .-> A
    G -. next call .-> A
```

At a call the vault returns what it can deliver at that block. If that cures the position, nothing is sold. If
not, an instant-mode position sells X at once, computed from that call's starting debt and E_t (§4.3). A
delayed position keeps only the recall made at arming until a later call cures, the post-recall LTV breaks T,
or W expires; that call then sells X from its own starting debt and E_t. Under `commit_partial_recall_*` it
also keeps the recalls of the §4.1 mid-window calls. Any selling call that would raise the LTV reverts with its
recall.

- **Replaces:** the harness's only recall model, two fixed fractions of deployed capital: `recallRate` (the share
  returned at a call) and `fastRate` (the share that must cover the full repay-to-cap inside the window for a
  cure) (membrane-app `lib/position-sim/membrane.ts:211-250`, values in `venues.ts:42-73`). No %/hr venue capacity
  exists. The census and the multi-year corpus credit no recall (`scripts/build-evidence.ts:1950-1953`;
  `scripts/scan-aave-liquidations.mjs:28`). The simulator differs from the contract in four ways: it caps recall
  at the repay-to-cap amount (the contract pulls up to the whole debt); it cures only when recall reaches B (the
  contract cures at L′ ≤ M); it discards a non-curing recall at arming (the contract commits it); and it has no
  keeper latency.
- **Committed partial recall (owner direction 2026-10-04, not built):** under
  `policy_scenario = commit_partial_recall_unpaid` or `commit_partial_recall_paid`, the §4.1 mid-window calls
  keep their recall: no sale, timer unchanged. Cdp already skips the monotone check on the timer-only lane
  (`Cdp.sol:2421-2427,2494`), and a recall only lowers LTV. `_unpaid` assumes the borrower or a protocol bot
  sends the calls, because no keeper is paid to. `_paid` charges E_t·(ramp + `liqFee`) to collateral, with
  ramp = min((L − M)/L, 20%) at the raw pre-recall L, as on a curing recall (§3.5), and no gas stipend, so the
  call still only lowers LTV; book them in `keeper_fee_usd` and `protocol_fee_usd`. Report each against `baseline` in `cured`, `exposed_usd`, `recall_rolled_back_usd` and the fee
  columns. OQ-2 decides keeper pay.
- **Loader additions:** §7.2.
- **Membrane oracle for non-PT collateral (P0 proxy):** price = `convertToAssets(1e18)` of the collateral
  token × the 3,600 s time-weighted mean USD price of its underlying on its deepest Curve or Uniswap pool at
  each block (`oracle_id = membrane_core`, `proxy = bound_best`). Model the price as always safe and label it
  so. The deployed `Oracle` uses a ≥ 3,600 s TWAP (`contracts/Oracle.sol:181`). Release 0.2.0 (EV-3): the USDe
  leg is the Curve USDe/USDC pool `0x0295…4d72`, the two-coin USDe pool quoted in USDC or USDT that pays the most
  for a $1M USDe sale at the start block (`research/recall-dataset/src/sources/pull/e3/prices.ts:11-27`), sampled
  every 25 blocks into the 3,600 s TWAP. Uniswap pools and FRAX- or crvUSD-quoted pools were not compared, and
  USDT or DAI underlyings are held at $1 (labeled).
- **Borrower policy:** withdraw from the `CuratorVault` and repay when LTV crosses B + δ, δ ∈ {0.5pp, 1pp}
  (`borrower_policy = self_repay_*`), against `none`. This is borrower behaviour, not protocol.
- **Recall sizing (the draft's controller policy, protocol side):** no on-chain controller schedules recall;
  code pulls up to the whole debt at the first call. That is the extreme front-load, and it closes the carry
  (§14). Run the draft's comparison as labeled counterfactuals: `policy_scenario = recall_to_cure` (recall
  sized to R_cure; the rest of P stays deployed) and `recall_to_B` (sized to D − B·C), each against
  `baseline`. `recall_to_B` is the owner's direction of 2026-10-05 (OQ-18): run it on every event and class,
  and report it beside `baseline` in every headline. Never publish either as today's Membrane behaviour; say
  "owner direction, not built". `recall_to_cure` stays a counterfactual.
- **Incumbent legs:** add a per-minute borrow-rate path (from `venue_state`) so SALR counts rate spikes. Pull
  each benchmark market's LLTV or e-mode LT at the event block. Liquidations:
  - real positions on the real path: the observed `Liquidate` / `LiquidationCall` logs for that position
    (seized collateral × oracle price − repaid debt);
  - synthetic paths and clones: Morpho Blue incentive `min(1.15, 1/(0.3·LLTV + 0.7))`, full close at the
    first block where HF < 1; Aave v3 the collateral reserve's `liquidationBonus`, close factor 50%, or 100%
    when HF < 0.95 or either side is below $2,000 (read the constants from `LiquidationLogic` at the
    event-block implementation).
- **Validation gate 1 (calibration against the oct10 census):** the target is
  `public/data/oct10-2025/evidence.json` at membrane-app `evm-migration` @ `28c674d`. It covers Aave only (Morpho
  has no census cells). A cell is one cohort row keyed by (chain, user) (`scripts/build-evidence.ts:468`): 2,350
  rows, 1,751 included. Run `mechanism = census_compat`: 60 s grid; t0 = the account's first `LiquidationCall`,
  priced by the §7.2 round-log rule; M = the line inverted from Aave's health factor at block N−1 (LT = hf·D/C),
  kept only if 0.3 ≤ LT ≤ 0.95; band 4% multiplicative; W = 28,800 s = 480 steps; B = M − 3pp; repay
  D·(L−B)/(L·(1−B)) with the $2,000 floor and the remainder guard; no fee; a call at every grid minute; a timer
  clears at once on a return to ≤ M; up to 20 sales; a timer still armed at grid end sells; E = 0 for every venue.
  Pass when (1) `outcome`, `closedAtIndex`, `breaches`, `sales` and `excluded` match on every row; (2)
  `membraneClosedUsd` and `membraneOneRepayUsd` match within 1e-9 relative against an unrounded re-run on the raw
  pull (`tier = raw`), or, with committed files only (`tier = committed`), within ±0.005 USD of the published
  value for some input inside the row's committed-input rounding box (the rounding envelope). The committed
  files round the inputs as well as the outputs: `healthFactor` at 6 dp moves B by about 4e-7, about 2e-6 ×
  collateral in repay, so a literal ±0.005 match is out of reach on most rows above about $2.5k of collateral.
  Report the literal ±0.005 verdict beside the envelope verdict. A row whose outcome flips only on rounding is
  logged, not failed; (3) `meta` totals and every `meta.sensitivity` scalar match by the same rule. Then run
  `mechanism = spec` with E = 0 on the same rows. The per-row difference is the mechanism correction, logged in
  `hypotheses` with rung 0. Expect at least: the no-delay class for any line above 90%; keeper latency; `liqFee` 1%
  (the harness uses 0) plus the keeper ramp and stipend; the monotone check; and timer clearing that needs a call
  (B9, last item). That difference is a result, not a gate failure.
  **Release 0.2.0, `tier = committed`** (`research/recall-dataset/data/calibration/gate1-summary.md`): the
  rounding envelope passes 2,350/2,350 rows (1,751/1,751 census-included) with 0 totals unexplained, so gate 1
  passes; the literal ±0.005 rule passes 1,659/2,350 rows, with 63 totals outside it; no row shows a logic
  difference. Release 0.2.0 predates the envelope rule: its `hypotheses` rows carry the literal verdict (pass
  1,659, miss 691; `research/recall-dataset/data/MANIFEST.json` @ `abe53666`, `verdict_counts`). Release 0.2.1
  writes the envelope verdict at `tier = committed` (pass 2,350) and records the literal verdict in each row's
  `result` (`research/recall-dataset/data/MANIFEST.json`, `verdict_counts` key `gate1:committed:census_compat`).
  **`tier = raw`**, run after release 0.2.0 on the owner's files (commit `73f3bd1e`,
  `research/recall-dataset/data/calibration/gate1-raw-summary.md`): the vendored census build reproduces
  `evidence.json` byte for byte. `census_compat` matches the unrounded re-run on 2,350/2,350 rows (largest relative
  difference 0) and the published cents on 2,350/2,350 under the literal ±0.005 rule; 259/259 `meta` totals and
  sensitivity scalars match. All 691 committed-tier literal misses pass at `tier = raw`, so they were input
  rounding. Gate 1 passes. These rows are not in release 0.2.0's `hypotheses` table; release 0.2.1 writes them
  (4,700 rows at `tier = raw`, `census_compat` pass 2,350 and `spec` n/a 2,350; `verdict_counts` keys
  `gate1:raw:*`). The mechanism correction: the spec mechanism closes $28.64M where the census closes $54.16M
  (`research/recall-dataset/data/RESULTS.md` @ `abe53666`, E1, on the committed inputs; at `tier = raw`, over the
  1,751 included rows: $28,643,162.85 against $54,161,184.99,
  `research/recall-dataset/data/calibration/gate1-raw-summary.md`).
- **Validation gate 2 (contract parity, P2):** the recall step must match the contracts on the anvil
  sandbox (`tools/sensory/sandbox/`) for five paths: a recall-only cure, a non-curing sale, a `TimerActive`
  rollback, a `LiquidationRaisedLtv` rollback and a 24h ban. The sandbox has no venue or recall action yet
  (`tools/sensory/sandbox/actions.ts`); adding them is part of P2. The harness it extends is TypeScript; a recall
  step written in another language must also pass gate 1 against `curePath.ts`.
- **New outputs per cell:** the `replays` columns from `t_breach_ts` to `holding_days_median` (§7.1).

---

## 9. Funnel and moat

Every looper surface is free and wallet-connected, and each ends in an action that moves the wallet one stage
closer to a position.

1. **Exit forecast on their wallet.** The recall-covered vs exposed split for their current venue: cure flag,
   E and X in dollars, with 1x/10x/100x size lines and a median plus range. It states the window class (a USD
   loop on Membrane today is no-delay).
2. **Replay of their own loop.** Their Aave or Morpho loop through E1–E4, beside a Membrane line that shows the
   exposed slice and the fees in dollars.
3. **Exit alerts via @MembraneAlertBot.** "Your venue's exit capacity fell below your position." Trigger (the
   draft's rule, read on the probe so the fixed 5% probe haircut does not fire it in calm): the position's
   probe value `probe_v` (§4.2; the per-venue `retrievableCdt` read of §7.3 after launch) falls below
   P − 0.05·max(0, P − cdtBuffer_v), the value the probe reports when the vault can return all of P. Second
   tier, worded "a breach now would not cure": deliverable < R_cure evaluated at L = M + 2pp. Thresholds are
   MQ-8. The handle, platform and owner are not in the repo (OQ-10).
4. **One article per event.** Each replay ships as an article-as-event: E4 for PT loopers, E3 for anyone whose
   USDC sat in a pinned pool.
5. **Founding cohort, if adopted.** A founding-member group (not the R18 "cohort" on the board). Entry by
   running a forecast or replay, capped per wallet. Its terms, including whether rung-6 offers attach to it,
   are OQ-10.

`funnel_events` tracks the stages: connect → forecast or replay → alert → cohort → position at launch.

What compounds after launch:

- **Recall log:** realized recalls on a borrower's clock (§7.3). Measured curves replace modeled ones, venue
  by venue (through `recall_legs`).
- **Intent:** which venues and LTVs wallets simulate, aggregated. It shows demand for a venue before anyone
  lists it.
- **Autonomous vault track record:** the parameters this data chose, and what happened. It is the proof that
  brings curators in once TVL clears the threshold.

---

## 10. Build order

P0 ships the first looper article; each later phase opens behind a gate. Release 0.2.0 of
`research/recall-dataset` holds the E4, E3 and E1 chain pulls and the owner's raw E1 files; EV-2 is not pulled.

```mermaid
flowchart LR
    P0["P0 · First looper article<br/>census + recall step · E4 and E3"] --> G1{"G1"}
    G1 --> P1["P1 · Wallet surfaces<br/>all four events · forecast, replay, alerts · intent log"]
    P1 --> G2{"G2"}
    G2 --> P2["P2 · Curation inputs<br/>rule-vault parameters · safe LTV and Disco backing<br/>contract parity · BTC events"]
    P2 --> G3{"G3"}
    G3 --> P3["P3 · Post-launch<br/>recall_log replaces modeled curves"]
```

| Phase | Scope | Gate to leave it |
| --- | --- | --- |
| **P0** | Gate 1; §6.1 model with its P0 check and its three Transmuter scenarios; pool, vault queue-walk, Vault V2, Pendle, sUSDe and launch-collateral DEX models; real positions and clusters; E4 under the §11 oracles on EV-4 and EV-4s; E3 under every rate scenario; score; first article | **G1:** gate 1 passes as defined in §8.2 (at `tier = raw` or `tier = committed`); every §6.2 model used by the passing cell passes §11 step 2, and the §6.1 model passes its P0 check; MQ-2 is ruled; one cell passes the clean-story test; the article passes the claim constraints (§14); the hypothesis log holds every tested cell |
| **P1** | E1 and E2 replays; queued-vault model; wallet exit forecast, replay-your-loop and alerts; `intents` and `funnel_events` live | **G2:** all four events have a Membrane line, or the line is marked blocked by a named open question; every number shown on a wallet traces to `replays` / `exit_curves` keys and reproduces; the alert trigger is back-tested on E1–E4 (fires before the breach block for every breached cluster) with its calm-30-day false-alarm rate reported; per-wallet rows are internal only |
| **P2** | Safe LTV per (collateral, `CuratorVault`) and per collateral for Disco backing; constructor parameters for new USDC-denominated rule vaults (the shipped flagship rule vault is CDT-denominated, so it cannot host recall, `DeployFullSystem.s.sol:900-904`); coverage allowlist inputs; the owner's Transmuter launch figures (OQ-8) replace `TM-launch-k`; gate 2; BTC events for the 8-Hour Carry | **G3:** gate 2 passes (§8.2); mainnet launch with at least one coverage-eligible `CuratorVault` allowlisted (pre-renounce ops step HP-A18, `DeployFullSystem.s.sol:900-906`); `recall_log` and `recall_legs` ingest the §7.3 events; Appendix B launch blockers fixed or waived by the owner |
| **P3** | Measured recall curves replace modeled ones; intent aggregates; autonomous vault track record; curator pack | After P3, curators come in once TVL clears the threshold (OQ-6) |

Data pulls land as files through the loader contract. The release 0.2.0 pullers read public archive endpoints
through the container's proxy and record each table's provenance (`research/recall-dataset/README.md`, "Pulling
the chain inputs"); a keyed archive endpoint or an indexer works the same way. The repo's
fork test pins the venue addresses and interface shapes only (`test/DeploymentVault/L0Conformance.t.sol:145-174`:
view reads at the fork head, no withdrawal). Exit-model validation needs new block-pinned fork tests that run
the largest withdrawal.

---

## 11. Execution flow (P0)

Run P0 as a search for the wedge: every branch ends in a story to ship or a new test, never a stop.

```mermaid
flowchart LR
    S1["Steps 1–3 · Build<br/>calibrate on the census · exit models · real positions"] --> S2["Steps 4–5 · Replay<br/>E4 under the oracle set · E3 under every rate scenario"]
    S2 --> S3["Step 6 · Score<br/>every cell vs the clean-story test"]
    S3 --> D{"A cell passes?"}
    D -- yes --> Ship["Ship the article · point the forecaster at that cluster"]
    D -- no --> L["Fallback ladder (§12)<br/>change one thing, cheapest rung first · log it"]
    L -- "rungs 1–2: re-score" --> S3
    L -- "rungs 6–7: new replay" --> S2
    L -- "rungs 3–5: new data, event or cluster" --> S1
```

Each step has a done-when and a question to ask before moving on.

1. **Calibrate.** Run gate 1 (§8.2) on the oct10 census. Done when `census_compat` reproduces `evidence.json` at
   the tier in use and the mechanism correction is logged. Ask: if they don't match, what changed besides recall?
2. **Build the exit models** (pool, vault queue walk, Vault V2, Pendle, sUSDe, launch-collateral DEX; §6.1 by
   its P0 check). Done when each §6.2 model passes three blocks in every event whose address kit holds a venue
   of its type: `b₀ = events.start_block`; `b_min` = the block in [start, end] with the lowest `available_liq`
   (pool and vault models) or the highest slippage for a sale of the 1x line (AMM and DEX models);
   `b_end = events.end_block`. A model with no venue in any P0 event (Vault V2) is validated on the largest
   Vault V2 USDC vault by TVL at EV-4 start − 30d, − 15d and − 1d. Pool and vault: on a fork, the largest
   non-reverting withdrawal equals the model within 1 token unit. AMM and DEX: every swap in [b₀, b_end] replays
   exactly. Ask: does my "available" equal what a withdrawal actually got (Aave `Withdraw.amount`, MetaMorpho
   `Withdraw.assets`, Pendle `Swap.netSyOut`, Curve `TokenExchange.tokens_bought`)?
3. **Pick real positions.** No TheGraph user-base script exists (membrane-app `docs/badass-audit.md:339`,
   deferred pending an owner ruling). Use the §8.1 (b) chain build for looper positions open at each event's start
   block.
   - A looper position has collateral in the USD-yielding set (sUSDe, USDe, sUSDS, scrvUSD, syrupUSDC, PT-*)
     and debt in {USDC, USDT, USDS, DAI}, with debt ≥ $1,000 at the start block. `size_usd` = debt. PT-* is
     every PT reserve (E3: 14, PT-srUSDe and PT-eUSDE included). Release 0.2.0 also scores syrupUSDT, sDAI and
     eUSDe, which fit the §1 definition but not this list, under the label `usd_yielding_outside_spec_list`: 14
     E3 loops, $39.30M of debt (`research/recall-dataset/data/RESULTS.md`, E3; MQ-11).
   - Cluster key = (event, protocol, collateral, debt asset, venue, LTV band, size band). LTV band = buffer to the
     liquidation line, d = LLTV_or_LT − LTV, edges [0, 1pp), [1, 2pp), [2, 5pp), [5pp, ∞). Size band = debt in
     [1k, 10k), [10k, 100k), [100k, 1M), [1M, 10M), ≥ 10M. Merge clusters with fewer than 3 positions into
     (protocol, collateral, other).
   - `holding_days` = close_ts − open_ts for same-cluster positions closed in the 365 days before the start
     block (open_ts = the first Borrow of the current position); the median uses closed positions only.
     Release 0.2.0: the E4 markets are 71 days old, so h pools each market's closed episodes (USDC 2.62 d, n 65;
     USDT 6.46 d, n 25; a cluster with members in both markets pools both, 4.59 d; label
     `venue_level_closed_episodes`;
     `research/recall-dataset/data/chain/e4/position_episodes`). The E3 pull holds no closed-position history
     before the start block, so E3 h is null.
   - **Membrane counterpart** per cluster: collateral = the incumbent's collateral token, under every class it
     could hold (§3.1). C = the incumbent's equity (C_i − D_i) at the start block. Under `ltv_map = same_ltv`,
     L = L_i. A row with L_i > M is written `infeasible = true` with no replay. A row with B < L_i ≤ M is
     feasible on master, where B limits no borrowing (§2, OQ-16). Write it `infeasible = true` only under
     `policy_scenario = borrow_limit_at_B`, and report it as L₀ > B (`ltv > m_value − 0.03`) under every other
     scenario. Under `ltv_map = same_buffer`, L = M − (LLTV_i − L_i), capped at M (at B under
     `borrow_limit_at_B`). D = L·C, P = D. Venue: an Aave reserve → an
     `aave-v3` DV over it; a Morpho Blue market → an `erc4626` DV over the MetaMorpho vault with the largest
     supply in that market id at the start block (if none exists, use E3's aEthUSDC and set
     `venue_proxy = true`). The vault is fixed at the start block. Release 0.2.0, E4: bbqUSDC for the USDC
     market (§5 kit). It withdrew its whole E4 supply at block 25,830,298, but a DV over bbqUSDC reads the
     vault's whole queue walk, which held ≥ $9.89M at every block t0 − 300 … t0 + 600
     (`research/recall-dataset/data/chain/e4/metamorpho_largest_state`). The USDT market's largest vault,
     bbqUSDT, holds USDT, which no DV can take (B3), so the release puts USDT-market members on bbqUSDC with
     `venue_proxy = true` (label `venue_substituted:usdt_market_looper_on_bbqUSDC`). The rule's own fallback is
     E3's aEthUSDC; the release keeps the E4 market's USDC vault instead. E3's MetaMorpho venue is steakUSDC (§5
     kit).
   - Because C is the incumbent's equity, the counterpart carries about 1/(1 − L) times less collateral
     exposure than the loop. On EV-4 most of ΔSALR is that leverage on the PT mark and the liquidation incentive,
     not recall (`research/recall-dataset/data/RESULTS.md`, "SALR and the calm gap").

   Ask: would a looper recognize this position as theirs?
4. **Replay E4 under the oracle set**, each on EV-4 (the real 14-minute spike) and EV-4s (a synthetic
   repricing: implied APY ramps linearly from its t0 value, 10.58%, to 20.37% over 6 hours, then holds until t0 + 7
   days (the EV-4s end, §5); reUSD price and `SY.exchangeRate` stay at t0; PT price = (1 + r)^(−τ_years) with τ decaying in real
   time).
   - (0) **Membrane's `ExpirySeriesAdapter`** (the Membrane line): banded market rate, TWAP ≥ 3,600 s; outside
     the band `[1 − max·τ, 1 − baseline·τ]` the asset is **unpriceable**, which halts borrows and liquidations
     (ESA-R1/R2, `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md`; `contracts/oracle/ExpirySeriesAdapter.sol:17-50`).
     Treat the halt as extending the time to sale. Until OQ-7: `twapDuration = 3600`, baseline 3%/yr,
     max ∈ {15, 25, 50}%/yr (`membrane_esa_max15|25|50`), underlying leg = reUSD `SY.exchangeRate` × the
     3,600 s TWAP of Curve reUSD/USDC `price_oracle(0)`.
   - (1) **The market's actual oracle** (the baseline that liquidated): a market-creator oracle returning
     min(900 s Pendle TWAP of ln implied rate, 6%/yr linear discount to the Dec 10, 2026 maturity). It is not a
     Morpho protocol rule. The TWAP leg was binding.
   - (2) **The underlying TWAP on a fixed maturity curve:** underlying 3,600 s TWAP × (1 − 0.06·τ_years), the
     market's own 6%/yr leg.
   - (3) **The underlying TWAP × a discount that follows Pendle's implied yield but moves at most a capped
     amount per hour:** r_t = r_{t−1h} + clip(r900_t − r_{t−1h}, ±cap), with r900 the 900 s TWAP implied APY;
     price = underlying TWAP × (1 + r_t)^(−τ_years). Set the cap from the largest absolute hourly change in
     implied APY in calm history (the draft's rule; `oracle_id = capped_discount_max`). Default calm window:
     the 30 days before 2026-08-24, excluding hours with a single swap above 1% of pool TVL. Run the
     99th-percentile cap as a sensitivity (`capped_discount_p99`). Release 0.2.0: 720 hourly points from the
     `UpdateImpliedRate` logs give a cap of 0.494% (max) and 0.211% (p99) APY per hour; the swap-size filter is
     not applied, so both caps are `bound_worst` (`research/recall-dataset/data/chain/e4/pendle_implied_rate`).

   Pendle and Steakhouse reported that reUSD itself was unaffected; only the PT/YT market moved. Run the
   Membrane line in each PT window class (no-delay, delayed 4%, autonomous 95%; OQ-7). For each, report
   breached positions, the exposed slice, and the largest gap between oracle and market price. Ask: which
   oracle ignores the spike but follows the repricing?
5. **Replay E3.** For each cluster, compare the Aave loop's cost at the pinned rate (variable borrow, read per
   block; up to 14.0% on Apr 22, §5) with a Membrane carry whose P sits in a `CuratorVault` over the same Aave
   reserve. P earns the supply rate (up to 12.6%) and recalls only the `CuratorVault`'s CDT buffer and idle
   USDC, the DV's USDC idle, and whatever reserve liquidity the fill bound leaves after other withdrawers and
   borrowers; model it with §6.1, do not set it to 0. Run every rate scenario each line's code base allows
   (§4.6). Ask: did any USD collateral breach during the lock? If not, the story is the spread, not recall.
   Release 0.2.0 answers (`research/recall-dataset/data/RESULTS.md`, E3): no incumbent loop's HF, modeled under
   Aave pricing with one account-level LT, fell below 1 (lowest 1.0065), and no `LiquidationCall` hit one; the
   loops paid the observed index (USDC +0.417% over the 21.3 days). On the P0 oracle, of 45,318 feasible Membrane
   replays, 10 engine runs call, all from 2 members that start 0.003–0.056 pp below M, and all 10 cure with X = $0.
6. **Score every cell** against the clean-story test. Pass: ship the article and point the forecaster at that
   cluster. Miss: go to the fallback ladder.

**Clean-story test.** A cell passes when all four hold:

- **Real:** the position class existed on-chain at the event.
- **Material:** if one such event lands inside a median holding period, Membrane still comes out ahead after the
  calm-period yield gap. Formally: ΔSALR + `calm_gap_bps_yr`·h/365 > 0 in the MR-DESIGN cells
  (`MR-DESIGN-a-seed` and `MR-DESIGN-a-track`) that share every other `cell_key` field with this cell, including
  `return_leg` and `bond_scenario`. Two fields may differ: `stress_scenario` (n/a under MR-DESIGN) and, when
  this cell's `ov_scenario` is n/a, `ov_scenario` (then every MR-DESIGN `ov_scenario` must pass).
  ΔSALR = SALR_membrane − SALR_incumbent over the event (bps of equity, §4.5), with SALR_incumbent from the incumbent cell of the same
  `event_id`, `cluster_id` and `fill_rule`. `calm_gap_bps_yr` = (Membrane carry net yield − incumbent loop net
  yield) in bps of equity per year, averaged over the 90 days ending at `events.start_ts`, same rate scenario
  (MQ-10: 90 days of history do not exist for E4; release 0.2.0 uses 30 daily points on E4 and E3).
  h = the cluster's median `holding_days`. When h is unknown (E3 in release 0.2.0), Material is decided only when
  ΔSALR and `calm_gap_bps_yr` share a sign, because the sign then holds for every h; otherwise the verdict is
  `incomplete`. `hypotheses.cell_key` records the `MR-DESIGN-a-seed` sibling (its `ov0` cell when this cell's
  `ov_scenario` is n/a), and `result.tested_cell_key` records the tested cell.
- **Honest:** the exposed slice, the fees and the calm-period gap sit next to the headline number, under
  MR-DESIGN.
- **One sentence:** at most 25 words with one number a looper would repeat, recorded verbatim in
  `hypotheses.notes` and signed off by the owner.

---

## 12. If there's no clean looper story

A miss is a location, not a verdict: it rules out one cell and points to the next. Change one thing at a time,
cheapest first, and rerun the clean-story test. Loopers stay the target through rung 4; every wedge must still
end in a borrower position.

| Rung | Change | Ask yourself | Output |
| --- | --- | --- | --- |
| 1 | **Segment:** re-cut the same replays by size, collateral, LTV band and venue | Which cluster lost the most per dollar, and what did those positions share? Would Membrane have changed that shared thing? | A passing cell, or near-misses ranked |
| 2 | **Metric:** days trapped, liquidation count, monitoring cost (gas, keeper and DeFi Saver fees), worst drawdown | What did loopers complain about after this event? Which complaint does Membrane remove by design? | The same replays, rescored |
| 3 | **Window:** the slow bleed, meaning negative-carry days over the last 12 months and who paid them | Which failure mode cost loopers the most in total, not the most dramatic one? | A spread-replay story |
| 4 | **Event:** add E2, utilization spikes, and E1's CEX vs on-chain marks | Which event do loopers still bring up unprompted? | A new replay |
| 5 | **Segment shift:** rekt loopers (wallets liquidated in E1–E4), PT loopers, BTC holders for the 8-Hour Carry | Who lost money in these events and is still active on-chain? | A new target cluster |
| 6 | **Offer:** one-click migration, unwind-fee rebate, alerts as the habit, a bonded spread floor for the cohort | What would make a looper move today if the mechanism edge were zero? What does staying cost them that they don't see? | An offer to test with the cohort |
| 7 | **Mechanism:** the design change that would have flipped the worst cell. First candidates: restore only to M at the 96% line (OQ-15, F1); limit borrowing at B (OQ-16); a delayed USD segment at cap ≤ 90%, w = 4% (OQ-1); recall sized to the cure (§8.2) | Which single change flips it? Is it already designed? What does it cost lenders and curators? | A design change, plus the replay that justifies it |

Rung 6's bonded spread floor and any rung-7 change are **new loss-bearing mechanisms**. The Carry design's
ordinary bond and lender bridge do not pay a borrower's spread (OQ-5), so a spread floor is a new pool. Each needs
an owner ruling and a `specs/CAPITAL_LOSS_SURFACE.md` row before any
handler (N2, `specs/README.md:233`). Test them as labeled counterfactual scenarios; never publish one as
Membrane's behaviour.

Rung 7 always returns an answer: the replay that justifies a design change becomes the story once the change
ships.

Rules so the agent never stalls:

- **Undecided policy:** run each option as a labeled scenario (`policy_scenario`, `rate_scenario`,
  `stress_scenario`, `bond_scenario`, `ov_scenario`, `window_class`, `return_leg`), such as with and without a
  bonded spread floor, no-delay vs a delayed USD segment, or MR-CODE vs MR-DESIGN. Never wait on an item in §13 except where a gate names it.
- **Missing data:** use the nearest proxy (hourly snapshots under the §7.2 rule; best and worst case for an
  unvalidated model) and label it.
- **Hypothesis log:** one `hypotheses` row per test (rung, change, cell, result, verdict), so no cell runs twice
  and near-misses stay visible.
- **Stop:** at the first cell that passes. Report it with the failed cells beside it.

When stuck, ask:

- Am I measuring what loopers care about, or what Membrane is good at?
- Which loopers lost the most, and what single thing would have saved them?
- Is the answer missing, or the data? If the data, what proxy is close enough to decide?
- What is the cheapest test that would change my mind?
- Would this claim survive a skeptic choosing the window?

---

## 13. Open questions

Grounding answered two draft questions in code, and the owner answered parts of six more on 2026-10-04. The
owner's upload of the raw E1 pull answered OQ-14 (i), and the release 0.2.0 chain pulls answered two of MQ-7's
four parts. Eighteen owner questions (OQ-1…OQ-18) and ten modeling questions (MQ-2…MQ-11) stay open in whole or
part. Each has a scenario to run meanwhile, so none blocks running P0. MQ-2 needs a call before G1: the draft
required its modeling choices decided before the first article ships. Owner-policy items should also be filed on
the board (`AGENT_BOARD.md`, via the `agent-board` skill), not in `specs/OPEN_QUESTIONS.md`.

### 13.1 Answered by code — model them, do not wait

- [x] **Frozen-venue recall.** An honestly illiquid venue is skipped with no ban; a venue that reports
  liquidity it cannot deliver gets its `CuratorVault` banned for 24h across all positions, unless the call
  reverts; Aave at 100% utilization reads 0, and `emergencyDivest` (24h after a probe crank) recovers nothing
  while the reserve stays fully utilized (§3.4). The policy question that remains is OQ-3.
- [x] **Delay optionality.** Already optional for delayed-class positions: owner opt-in to instant mode while
  healthy (§3.1). Impossible for no-delay positions. For USD loops this becomes OQ-1.

### 13.2 Owner policy (open)

| ID | Question | Meanwhile run |
| --- | --- | --- |
| **OQ-1** | **Answered in part.** Owner (2026-10-04), verbatim: "This happens bc a delay at high LTVs is impossible to offer safely due to low Keeper fees. (OQ-1) if I remember correctly the autonomous listing allows for delays so the story exists." The code confirms the autonomous 8h timer (`Collateral.sol:348,358`). Still open: the autonomous path. w = 0.95 makes T ≥ 100% once M > 51.3%, so an insolvent position only arms a timer (B12). On master its keeper ramp is also 0 below T. The owner's 2026-09-17 fee ruling ("The fee % should be current LTV / max LTV − 1 on both triggers", `GAS_DECISIONS.md:69`) pays the keeper from M on every path and removes that zero ramp whatever w is. It is built, with the ruled stipend removal (D16, `GAS_DECISIONS.md:162`), on `fix/caller-fee-euler-exact-from-max-ltv`, off master and not merged. Ruling E (no delay inside the 90-day window, DFK-14) is not built, and M ≤ 40% for those 90 days: today's code gives the 8h timer there, but by ruling the 8h story starts only at graduation. The owner's 2026-09-19 design (a Disco bootstrap vote sets an autonomous listing's cap) is not built either (`specs/CAPITAL_LOSS_SURFACE.md` SCI-A1). Ruling E also sets the w = 0.95 stamp to the standard 4% at graduation (DFK-14, `docs/DISCO-FAMILY-KEYING-DESIGN.md:202,366`). Neither is built. When are they built, relative to listing autonomous USD collateral? An owner-listed delayed USD segment (cap ≤ 90%, w = 4%, T ≤ 93.6%) is the other 8h route, pre-renounce only | No-delay for launch USD collateral; `window_class = delayed_w95` for USD collateral that can still be listed autonomously (sUSDe, syrupUSDC, if each has a Uniswap V3 route with 3,600 s of TWAP history, unverified; not sUSDS or scrvUSD, already wired), labeled code-only inside the 90-day window (Ruling E); `policy_scenario = delayed_usd_segment` as a counterfactual |
| **OQ-2** | **Owner direction (2026-10-04), verbatim: "This shouldn't roll back if we want users to pay less out of their collateral."** Not yet a ruling: not built, not scheduled, keeper pay undecided. Today, with a timer armed, any call whose recall does not cure and leaves L′ ≤ T reverts `TimerActive` (`LiquidationEngine.sol:1690`) and the recall rolls back (`Cdp.sol:2370`, no try/catch), on both code bases. A position past T that the recall pulls back under T cannot be liquidated until expiry. Open: (a) rule the direction? (b) whether the committed partial recall pays the keeper (unpaid: nobody is paid to send it; paid on E from M: a fee on every mid-window poke). Release 0.2.0: no E4 replay sent a §4.1 mid-window call, so both scenarios change no E4 cell (`research/recall-dataset/data/RESULTS.md`, E4 policy counterfactuals) | `baseline` (code) beside `policy_scenario = commit_partial_recall_unpaid` and `commit_partial_recall_paid` (the §4.1 mid-window calls commit their recall, no sale, timer unchanged); never publish either as Membrane behaviour or as planned |
| **OQ-3** | Is a 24h protocol-wide `CuratorVault` ban the right response when a venue freezes after its probe reported liquidity? One bad probe in a committing call zeroes recall for every position in that vault for a day | Model the ban; report positions hit inside the 24h |
| **OQ-4** | Sticky coverage after venue loss: `coverageOf` is a principal ledger and exclusion-on-failure (T6/T10, static 14 days) is not built, so under MR-CODE debt stays zero-rated against lost capital | Show it on E2's MR-CODE line |
| **OQ-5** | Bonds and negative spread. **Answered in part (Carry branch @ `236cdf97`; owner via the curator agent, 2026-10-04).** Each paired `CuratorVault` gets one `CuratorBondEscrow` (`CuratorVaultFactory.sol:219-224`) with two separate curator-funded pools. (i) The **ordinary bond**, ≥ ceil(0.05% × tracked AUM) (`CuratorBondEscrow.sol:41,359-373`): one φ trip charges the whole required bond to the RevenueDistributor (`CuratorPhiFacet.sol:176-196`), and a realized venue loss slashes it **pro rata** into the vault (§3.4). (ii) The **lender bridge**, ≥ 14 days of carry on redemption exposure (`:376-416`), for lender-yield shortfalls; its debit `debitBridgeForLenderYield` (`:188-231`) has **no production caller** (`specs/SPEC_MAP.md:624-625`). Both floors gate AUM credit and Transmuter draws; the deploy funds neither. **Neither pays a borrower's negative spread.** Master has neither on `CuratorVault`, only the CDT reputation bond and its ≤ 10% redemption slash (`CuratorRegistry.sol:530-603,835-875`). Open: (a) the memo says the ordinary bond absorbs realized loss **first**, the code slashes it **pro rata** (B17) — which is intended? (b) wire the bridge debit before launch? (c) is the forecaster's "live bond-coverage number" bond/AUM (≥ 0.05%) plus bridge days (≥ 14)? (d) who posts both pools under autonomous curation? | Master lines: no bond. Carry lines: `bond_scenario = carry_code` (pro-rata slash, bridge dormant) and `carry_design` (bond absorbs first up to its balance; bridge funds lender yield) |
| **OQ-6** | The curator TVL threshold: the number and its source (go-to-market, not a protocol gate) | Use none; report the autonomous vault track record against TVL |
| **OQ-7** | The PT listing class (no-delay, delayed 4%, autonomous 95%) and the `ExpirySeriesAdapter` band parameters for PT-reUSD / PT-sUSDe; the PT liquidity gate sizes the cap from Pendle depth (`docs/PT-LIQUIDITY-GATE-ADDENDUM.md`) | All three classes and the §11 step 4 interim band |
| **OQ-8** | Transmuter launch figures for the return leg: initial LP deposits (the LP floor budget), CDT inventory, `seniorRefillEscrow` | `TM-unbound`, `TM-launch-1`, `TM-launch-10` |
| **OQ-9** | The venue classification source: where prongs 1–3 are defined (not in this repo) | §6.5 interim mapping |
| **OQ-10** | Product-side: the exit forecaster's home (the App, outside this repo); @MembraneAlertBot platform and owner; wallet-data store and retention; the definition of "8-Hour Carry" (interim: carry on delayed-class collateral); the founding cohort's terms. Also: may committed research inputs keep raw wallet addresses (`research/recall-dataset/data/chain/e3/positions_start`, `…/e3/flows` and `…/e3/crosscheck`, `research/recall-dataset/inputs/oct10/`) and tx hashes beside hashed wallets (the E4 and E1 chain tables)? Does the repo count as the internal store of §7.1? | Hash wallets; keep per-wallet rows internal; interim readings as stated. Treat `research/recall-dataset/data/chain/` and `inputs/` as internal; re-pull and rebuild with a private salt (`RCD_SALT`) before any publication (today's hashes use the dev salt) |
| **OQ-11** | Venue-failure loss: who takes it. **Master:** `CuratorVault` depositors (the borrower-depositor included) bear it pro rata; the recall shortfall is sold from collateral; any residual goes to the bad-debt waterfall; the loss bridge was excluded from the port (`CuratorVault.sol:346-351`). **Carry @ `236cdf97`:** on a realized loss, unfunded curator fee lots are cancelled first, then the ordinary bond is slashed pro rata (`bond × loss / tracked-AUM basis`, `CuratorIncentiveFacet.sol:584-600`; test-pinned at `test/CuratorVaultIncentivesIntegration.t.sol:690-729`) and paid into the vault; depositors keep the rest, about 99.95% at the minimum bond. The memo's order is "curator ordinary bond absorbs first" (`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:871-878`). A lock or freeze realizes nothing. Open: (a) pro rata or first-loss up to the bond? (b) recapitalization lands after the liquidated borrower's shares are burned (B20) — should it reach that borrower? | E2 lines: master, `carry_code`, `carry_design`; report the bond/AUM ratio that would cover the E2 loss |
| **OQ-12** | The monotone check (`LiquidationRaisedLtv`) blocks any partial sale whose total haircut per repaid dollar exceeds 1/L − 1, and the recall rolls back with it. The keeper ramp grows with L. With E = 0, ramp + the 1% `liqFee` reach the bound by themselves at L = (1 + ref)/(2 + liqFee): 97.5% for a no-delay position at M = 96%, 93.5% at M = 88%, 94.2% at a delayed break call with T = 89.4%. Above that LTV no partial sale can commit even at zero sale discount; the position becomes liquidatable again only at L ≥ 100%, where the seize-all close skips the check. **Owner (2026-10-04), verbatim: "It would be great to retire some debt as a way for the protocol to reduce risk but not great for the user at the time of liquidation and removing that invariant removes a safety check."** Read as: keep the check. The check exists on master only, so a Carry merge must keep it (B18). The owner has not ruled on the recall that rolls back when the check fails. Open: (a) what to do with positions in the lock band without removing the check; (b) when the sale fails the check, commit the recall alone (no sale, as on the timer-only lane, `Cdp.sol:2421-2427,2494`) instead of rolling it back? | Model as code; report `raised_ltv_revert` cells and the call LTV of each revert |
| **OQ-13** | What "autonomous vaults and models" means operationally: an off-chain model that runs a `DiscoVault`, a `CuratorVault` allocator, or only rule-vault constructor choices | §1 interim reading |
| **OQ-14** | **Answered in part.** Owner (2026-10-04), verbatim: "the harness and stuff should be in membrane-app, search for them". The search (§8.1) found the oct10 census, a TypeScript harness, with the committed E1 data, on membrane-app `evm-migration` @ `28c674d`. It did not find the draft's harness: no "backtest v5" code on any of membrane-app's 24 branches or in a GitHub code search of the The-Membrane org, and no %/hr venue capacity, controller policy or DataFrame loader on any membrane-app branch. So this spec calibrates on the oct10 census instead. No TheGraph script exists. **(i) Answered 2026-10-04:** share the raw pull (owner, 2026-10-04: "All the oct-10th data should be in Downloads/oct10_delivery"; membrane-app's scripts read `~/Downloads/oct10_data`) (needed for gate 1 `tier = raw` and for per-event rows). The owner uploaded three CSVs, committed at `research/recall-dataset/inputs/oct10/` (`PROVENANCE.md`: 3,111 Aave rows, 343 Chainlink rounds, 886 Morpho rows); the scripts, `SOURCES.md` and `FINDINGS.md` were not uploaded. The census re-run on them reproduces `evidence.json` byte for byte, and gate 1 passes at `tier = raw` (§8.2). Still open: (ii) where the "backtest v5" code and its "27 files" live, and the "Morpho PT liquidation backtest" (521 liquidations) cited in membrane-app `docs/research/worst-carry-venues.md:139`; (iii) merge `evm-migration` to `main`, or name it the calibration branch; (iv) approve the TheGraph dependency, or confirm the chain build (release 0.2.0 built the E4 and E3 positions from chain) | §8.1 (a)–(c) |
| **OQ-15** | **The restore target at high M.** Owner (2026-10-04), verbatim: "I dont understand this but it sounds wrong, like something we need to fix. Likely related to #2?" Direction only. Beyond the 3pp ruling of 2026-08-12 (B14) and the owner target "96% max / 93% borrow LTV for stable carry" (`Constants.sol:31`; also recorded under the 2026-09-17 owner ruling at `DeployFullSystem.s.sol:266-268`), the owner has not ruled on the restore target. On #2: only partly related (§0 item 3). The 3pp gap (owner-ruled 2026-08-12 on ETH/BTC data at a 90% ceiling, B14) costs a sale of `C·(L − B)/(1 − B)`: 45.7% of C at M = 96% against 21.3% at 88% (breach at M + 0.2pp, E = 0), and fees leave a 96% position at 94.4–95.6%, not 93% (B13). Options: **F1** split by class — no-delay sells only to M (sized with fees), delayed keeps B; **F2** gap = min(3pp, (1 − M)/4); **F3** recall first, then sell the rest to M in every class; **F4** limit borrowing at B (OQ-16). The analysis advises against: F5, size with fees to land at B (59–80% of C at 96%); F6, cure at B. The analysis recommends F1 + F4. F1 keeps the 3pp restore where it was measured and cuts what the 96% class pays by 2–5×. But it leaves the position exactly at M, so the next price tick or accrual triggers another liquidation (another keeper call and fee, at least a 2,000 CDT chunk). The 96% class therefore gives up the churn reduction the gap was ruled for (3.4× fewer liquidations, measured on ETH/BTC data), and recall plus F4's borrow limit at B must carry the buffer instead. Merging `fix/caller-fee-euler-exact-from-max-ltv` as it stands (commit 11, `GAS_DECISIONS.md:85`) moves 96/93 toward F5 | `policy_scenario = restore_to_M_nodelay` (F1) and `restore_gap_scaled` (F2) beside `baseline`; never published as Membrane behaviour |
| **OQ-16** | B limits no borrowing on master: `increaseDebt` and `withdraw` check D/C ≤ M (`Cdp.sol:2008,1852`). A borrower can open at 96% and be liquidated, with no window, on the next accrual tick. Commit `fc92ed4f` (2026-09-19) records this as "FILED, NOT FIXED". Limit borrowing at B (Rust parity), or keep M? Release 0.2.0: 153,102 of 811,476 feasible E4 and E3 Membrane replays start with L₀ > B, feasible only because of this (`research/recall-dataset/data/RESULTS.md`, "In short") | `policy_scenario = borrow_limit_at_B`; flag rows with L₀ > B |
| **OQ-17** | The return leg for a non-USDC deployed asset. Owner (2026-10-04), verbatim: "There is only no DEX leg when the deployed asset is USDC and we can swap back only thru the Transmuter." The canonical spec says "No DEX swaps in this path, ever" (`specs/AUTONOMOUS_COLLATERAL.md:839`), and no design or branch holds a DEX leg. The DV factory accepts only USDC or CDT (B3), and on Carry a canonical `CuratorVault` must hold the Transmuter's paired asset (`CuratorVaultFactory.sol:329-352` @ `236cdf97`). Is the intent a DEX leg (then §11.8.3 and both gates change, with a `specs/CAPITAL_LOSS_SURFACE.md` row first), or USDC-only deployment? | `return_leg = dex_nonusdc` as a labeled counterfactual only |
| **OQ-18** | **Recall ask sizing.** Owner (2026-10-05), verbatim: "The engine needs to only ask for what needs to be liquidated, not full debt." and "I should ask for the liquidation amount which is current LTV down to borrowable LTV. Is the liquidation amount not calculated like that in master?" Answer: master does compute that amount, `_getRepayQuantities` (current LTV L down to B = `avgMaxBorrowLtv`: repay D(L−B)/(L(1−B)), with the gas-indexed 2,000 CDT floor; `LiquidationEngine.sol:2700-2737`). But Step 1.5 recall runs before Step 2 computes it: `repayTarget` is defaulted to the full debt (`:1314-1320`), recall sends `min(retrievable, repayTarget − totalRepaid)` per venue (`:1451-1454`), and Step 2 narrows the target only afterwards (`:1748-1761`). Recall-funded, the same "L down to B" is a smaller debt amount: a sale removes collateral as it repays, hence the 1/(1−B) factor; recall leaves C in place, so landing at B needs D − B·C = D(L−B)/L (about 1/14 of the sale amount at B = 93%). Any shortfall the venues cannot deliver is then sold by the existing Step 2 rule on the post-recall state. Open: (a) whether the ask adds the call's fees so the position lands at B after fees (master's sale target ignores fees and lands marginally above B, `:2700-2702`); (b) whether the dMin floor applies to the ask; (c) the recall-only cure lane (L′ ≤ M) and the delayed classes keep their current rules. Evidence on (a) from release 0.2.3 (`research/recall-dataset/data/RESULTS.md`, section "Recall ask"): with the ask at D − B·C before fees, 1,204 small positions (debt $205–$725) that the full-debt ask cures fail to cure, because the cure-lane fees (the $20 stipend plus keeper ramp and `liqFee`) exceed E·C/D, so the call raises LTV and reverts `LiquidationRaisedLtv`; an ask that covers the call's fees, or a stipend floor on the ask, closes that band. Not built; a contract task is queued that first checks other branches for this change | `recall_to_B` beside `baseline` on every event and class (§8.2); `recall_to_cure` as the lower bound |

### 13.3 Modeling

| ID | Question | Proposal |
| --- | --- | --- |
| MQ-1 | Fill rule when recalling into a run | **Resolved:** first-come inside Membrane (code); front / pro-rata / back bounds at the external venue, each its own cell; contractual on queued venues (§6.3) |
| MQ-2 | SALR basis: the same capital at the user's own LTV, or each protocol at its own safe LTV | Headline: same equity at the user's own LTV (`ltv_map = same_ltv`, the looper's question). Secondary in P0: same buffer to the liquidation line (`same_buffer`, §11 step 3). Each protocol at its own safe LTV needs the §4.5 safe LTV, a P2 output; add it in P2 as `own_safe_ltv`. **Needs a call before G1** |
| MQ-3 | Incumbent LLTVs and liquidation rules | Pull at the event block: Morpho `market(id).lltv` (immutable; E4 = 91.5%), Aave reserve LT and e-mode LT via `getReserveData` / e-mode config; liquidation rules per §8.2. Pulled for E1, E3 and E4 in release 0.2.0 (`research/recall-dataset/data/chain/e4/morpho_markets`, `…/e3/reserves_start` and `…/e3/emodes_start`, `…/e1/aave_params`, `…/e1/aave_emodes` and `…/e1/morpho_markets`); E2 open |
| MQ-4 | Keeper latency | Grid §4.1; replace with the `recall_log` distribution after launch |
| MQ-5 | M per class at the event | §3.1 table: no-delay {bootstrap `temp_ltv`, 96%}; delayed owner path {86%, 90%}; autonomous {≤ 40%, 90%}. Run every undetermined collateral under all three classes in every event |
| MQ-6 | Rate scenario, `o_v`, the `a` path and the stress gate | §4.6: MR-CODE, MR-CARRY with `stress_scenario`, and MR-DESIGN with `a-seed` / `a-track` and `ov0` / `ova` |
| MQ-7 | Data conflicts and gaps. **Answered in part** (release 0.2.0) | **E4 borrows, answered:** `totalBorrowAssets` at block 25,829,822 is $71,104,756.81 (USDC) + $5,721,039.84 (USDT) = $76,825,796.65 as stored ($76,825,903.06 accrued to t0's timestamp), so $76.83M; the reported $52.2M is not the total borrowed (`research/recall-dataset/data/chain/e4/positions_t0_checks`). **E1 USD-loop exposure, answered:** 32 USDe-family Morpho markets had ≥ 1,000 borrowed at block 23,549,570 ($62.07M). 10 used a market-price oracle ($32.40M) and 22 a fixed or fundamental rate ($29.68M). One breached: sUSDe/USDT at 91.5% (RedStone sUSDe market feed; oracle low −0.81%), 2 liquidations, 199,951.21 USDT repaid, no bad debt (`research/recall-dataset/data/chain/e1/morpho_markets`, `research/recall-dataset/data/chain/e1/morpho_oracles`). **E3 end, open:** the strict §5 rule does not resolve through 2026-08-17; release 0.2.0 uses the labeled fallback that ignores excursions above optimal shorter than 1 h, 25,061,022 (§5). Proposal: adopt that fallback, or name another rule. **E2, open:** resolve vault and market ids per chain |
| MQ-8 | Alert thresholds | Tier 1: probe_v < P − 0.05·max(0, P − cdtBuffer_v). Tier 2: deliverable < R_cure at L = M + 2pp. Tune on the G2 back-test |
| MQ-9 | Which cap "the venue's Membrane cap" means for safe LTV | Default `min(venue_cap_usd, aum_cap_usd)` (§4.5) |
| MQ-10 | The calm window when 90 days of history do not exist (§11 Material) | Use the longest history up to 90 days before `start_ts`, and label it. The E4 Morpho markets are 71 days old at t0 and the Pendle market 77 (created at blocks 25,325,379 and 25,280,475; `research/recall-dataset/data/chain/e4/morpho_markets`, `research/recall-dataset/data/chain/e4/pendle_market`). Release 0.2.0 uses 30 daily points on E4 and E3 (labels `calm_window_e4`, `e3_calm_window`) |
| MQ-11 | The USD-yielding set (§8.1 (b), §11 step 3): the listed tokens only, or every token that fits the §1 definition | Every token that fits, labeled, so a story can exclude it. syrupUSDT, sDAI and eUSDe are USD-yielding Core reserves at the E3 start that the lists do not name (`research/recall-dataset/data/chain/e3/reserves_start`). Release 0.2.0 scores them under `usd_yielding_outside_spec_list`: 14 E3 loops, $39.30M of debt |

---

## 14. Claim constraints

Every public line follows these:

- **Name the code base.** A master line says master `32056e97`. A carry line says "master `32056e97`
  liquidation with the Carry `236cdf97` return leg, bonds and rates; not one system on any branch yet" (§3.3,
  B18). The no-delay class, the paid recall-only lane and the monotone check exist on master only.
- **Never say the spread cannot go negative.** On master, covered debt accrues 0% and venue losses fall pro rata
  on vault depositors. On the Carry branch, covered debt accrues 0% and the vault's protocol payment never
  exceeds realized gain, but realized venue losses still reach depositor NAV after a small pro-rata bond slash,
  and undeployed debt can pay the stress surcharge. Do not cite `docs/CARRY-SPINE-DESIGN.md:125` ("impossible by
  construction").
- **No bond pays a borrower's negative spread, on either code base.** The ordinary bond pays φ (to the
  RevenueDistributor) and part of a realized venue loss (to the vault). The lender bridge, once wired, pays
  lenders. Do not say "bonds were dropped": the Carry design keeps both pools (OQ-5).
- **Never say the curator bond covers venue losses.** In code it returns about bond/AUM of a realized loss (pro
  rata; minimum bond 0.05% of AUM). Say "partly, pro rata" unless the owner rules first-loss and the code changes
  (OQ-11).
- **Never say lender yield is guaranteed.** The lender bridge is required but its vault debit is not wired.
- **The exposed slice is sold from collateral; say so, in dollars.** A recall that cures still pays the keeper and
  protocol fee from collateral; say that too.
- **Borrow cost is not 0%.** Quote the scenario (§4.6). If quoting the code, list what deploying costs: protocol
  and curator legs out of venue yield (capped at realized gain on Carry), the Transmuter fee on recall (1–5% on
  master, 0 on Carry), the DV buffer pre-conversion fee on both, liquidation fees, and on Carry the stress
  surcharge on undeployed debt.
- **Name the return-leg fee.** Master charges 1–5% on the recall conversion. Carry charges 0 there, in line with
  the owner's statement of 2026-10-04 (§0 item 4). On both, each DV still pays the public Transmuter fee when it pre-converts half its buffer
  to CDT (`rebalanceBuffer`, `DeploymentVaultBase.sol:711`), a cost to the vault's depositors. The recall probe
  still haircuts 5% on both (B15).
- **No DEX return leg.** No code base has one, and the canonical spec rules it out (§11.8.3). A deployed asset
  other than USDC has no recall path through a DV. Do not describe a DEX return leg as current or planned until
  OQ-17 is ruled.
- **Four events are scenarios, not probabilities.**
- **Never promise an 8h window at the 96% line.** On master, launch USD collateral is no-delay. An 8h window
  exists on owner-listed segments at cap ≤ 90% and, in today's code, on autonomous listings. Do not claim it for
  an autonomous listing inside its 90-day onboarding window: owner Ruling E (DFK-14) removes the delay there
  (not built). After graduation, give M (from ≤ 40%, rising ≤ 5pp per 14 days, 86% at the earliest about
  day 219 and 90% about day 230), and say that while w = 0.95 the keeper gets only the stipend below T on master (B12).
- **93% is not a borrow limit.** On master a borrower can borrow up to the 96% line and be liquidated, with no
  window, on the next accrual tick (OQ-16). Never present B = M − 3pp as the borrow limit until borrowing is
  gated at B.
- **Say what a partial recall does.** On today's code a mid-window partial recall is rolled back. Describe a
  committed partial recall only as an owner-proposed change that is not built (OQ-2).
- **Say that recall closes the loop.** Recall pulls up to the whole debt at breach, so a cured position is
  de-levered, not restored. The owner's direction (2026-10-05, OQ-18) is to ask only down to B; describe that
  only as a planned change that is not built, and quote it from `recall_to_B` rows.
- **Name the venue chain:** the `CuratorVault`, then the external venue under it.

---

## 15. Sources

**Membrane code and docs** (master `32056e97`): every `file:line` above. Key anchors:
`contracts/LiquidationEngine.sol` (Step 1.5 venue recall, recall-only lane, `_immediateThreshold`,
`_getRepayQuantities`), `contracts/Cdp.sol` (`liquidate` incl. STEP 6 monotone check, `registerDeploymentVenue`,
`markVenueLiquidationFailed`, `_increaseDebt`, `_accruePosition`), `contracts/Collateral.sol` (`_noDelay`,
`maybeOnboard`, `targetMaxLTV`), `contracts/vaults/CuratorVault.sol` (`retrievableCdt`, `_liquidCdtBounded`,
`repayUserDebt`), `contracts/vaults/DeploymentVault*.sol`, `contracts/Transmuter.sol` (`transmute`),
`script/DeployFullSystem.s.sol` (launch listings and parameters), `specs/AUTONOMOUS_COLLATERAL.md` §11,
`docs/CS3-CONTAINMENT-DESIGN.md`, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`, `AGENT_BOARD.md` START HERE.

**Carry branch** `feat/curator-incentives-integration` @ `236cdf97`: `contracts/vaults/CuratorBondEscrow.sol`,
`CuratorVault.sol` (recall via `retireForVault` / `convertRecallForVault`), `CuratorIncentiveFacet.sol`,
`CuratorPhiFacet.sol`, `contracts/Transmuter.sol`, `LiquidityStressController.sol`, `specs/SPEC_MAP.md:623-630`,
`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md`.

**membrane-app** (`The-Membrane/membrane-app`, branch `evm-migration` @ `28c674d`): `lib/position-sim/`
(`curePath.ts`, `membrane.ts`, `scenario.ts`, `compare.ts`, `venues.ts`), `scripts/build-evidence.ts`,
`scripts/build-oct10-dataset.ts`, `scripts/lib/depthCurve.mjs`, `scripts/lib/venue-reads.mjs`,
`public/data/oct10-2025/`, `components/Defend/SimCannotSee.tsx`, `docs/badass-audit.md`.

**External contract sources** (read at HEAD on 2026-10-04): aave-dao/aave-v3-origin `8305565ae3`;
aave/protocol-subgraphs `85dae6bde6`; bgd-labs/aave-address-book (`src/AaveV3Ethereum.sol`); morpho-org/morpho-blue
`8e26ca6a8d`, morpho-blue-irm `b9a580635f`, metamorpho `ded84e5966` (V1.0), metamorpho-v1.1 `3b17547ee4`,
public-allocator `4e28094407`, vault-v2 `30ca75f6ab`; euler-xyz/euler-earn `ea3dacc05f`, euler-vault-kit
`e88274cc62`; pendle-finance/pendle-core-v2-public `87685c89d0`; ethena-labs/bbp-public-assets `f3e56d5f06`
(bug-bounty copy, not checked against deployed bytecode); curvefi/stableswap-ng `911b5b45e4`;
maple-labs/withdrawal-manager-queue `2382e40633`; ethereum/ERCs `365b4c0287` (ERC-7540);
duneanalytics/spellbook `5f54fcf41b`.

**Chain pulls** (dataset release 0.2.0, pulled 2026-10-04): `research/recall-dataset/data/chain/e4`, `…/e3` and
`…/e1`. Each event's `provenance.json` records, per table, its sha256, rows, block range and endpoint hosts
(`rpc.mevblocker.io`, `mainnet.gateway.tenderly.co`, `eth.drpc.org`), and the canonical-chain check (on every E4
and E1 table; on the E3 `anchors` table only). Sampled values re-read on a second endpoint match on 31/31 (E4),
32/32 (E3) and 44/44 (E1) (the `crosscheck` tables). The owner's raw E1 pull is
`research/recall-dataset/inputs/oct10/` (`PROVENANCE.md`). Release 0.2.1 also records chain reads in source, not in
`data/chain/`: the E1 Morpho start positions (`E1M_START_READS`) and the sUSDe/USDT market oracle's `price()` at every
block 23,549,570–23,552,870 (`E1M_BLOCK_READS`, run-length with the sha256 of the per-block series; run boundaries
re-read on a second endpoint, 0 mismatches) in `research/recall-dataset/src/replay/e1morpho.ts`, read by
`research/recall-dataset/src/sources/pull/e1/morphoBlockPrices.ts`.

**Event sources.** "fetched" = read in full; "indexed" = known from search-indexed text only (the completion
session's egress proxy blocked news sites).

- **E4:** Crypto Daily, "PT-reUSD Slide Sparks $36.14M in Morpho Liquidations",
  https://cryptodaily.co.uk/2026/08/pt-reusd-morpho-liquidations-36m (indexed) · The Defiant, "Pendle oracle move
  liquidates $36 million", https://thedefiant.io/news/defi/pendle-oracle-move-liquidates-usd36-million (indexed) ·
  CryptoRank, "Pendle Clarifies reUSD Liquidations", https://cryptorank.io/news/feed/2af08-pendle-reusd-liquidations-pt-price-drop-oracle
  (indexed; source for "reUSD unaffected") · Coin Academy, https://coinacademy.fr/actu/defi-chute-3-pt-reusd-morpho-liquidations/
  (indexed; reports $36.4M) · Wamia replay repo (market ids, oracle, txs, liquidation reconciliation),
  https://github.com/HediKharouf0/Wamia @ `f54a161` (fetched).
- **E3:** CoinDesk, Kelp DAO exploit, https://www.coindesk.com/tech/2026/04/19/2026-s-biggest-crypto-exploit-kelp-dao-hit-for-usd292-million-with-wrapped-ether-stranded-across-20-chains
  (indexed) · CoinDesk, "The $13 billion DeFi wipeout in two days", https://www.coindesk.com/markets/2026/04/20/defi-tvl-drops-more-than-usd13-billion-in-two-days-following-kelp-dao-hack
  (indexed; source for $13.21B) · The Block, https://www.theblock.co/post/398577/circle-chief-economist-floats-higher-usdc-rates-on-aave-amid-kelpdao-fallout
  (indexed) · Aave governance ARFC, https://governance.aave.com/t/arfc-improve-liquidity-buffer-for-usdc-on-aave-v3-ethereum-core-raise-slope-2-lower-optimal-utilization/24684
  (indexed; on chain no USDC or USDT `RateDataUpdate` inside the EV-3 window, §5) · Kiln status, https://status.kiln.fi/incidents/01KPN7ACX5K88ETEJGYYF51SKB (indexed; off-peg by May 4) ·
  Dwellir, https://www.dwellir.com/blog/state-of-defi-april-2026 (indexed; says "$13 billion").
- **E2:** The Block, "Stream Finance halts withdrawals and deposits after $93 million loss disclosed",
  https://www.theblock.co/news/ecosystems/2025-11-04-stream-finance-halts-withdrawals-93-million-loss-377400 (indexed) ·
  Decrypt, "Stream Finance Stablecoin Plunges 77% After Protocol's Fund Manager Loses $93 Million",
  https://decrypt.co/347285/stream-finance-stablecoin-plunges-77-protocol-fund-manager-loses-93-million (indexed) ·
  The Block, "Analysts map $285M in potential exposure", https://theblock.co/post/377491/analysts-map-285m-in-potential-exposure-across-defi-after-stream-finances-93m-loss
  (indexed) · Arbitrum forum, https://forum.arbitrum.foundation/t/update-stream-finance-xusd-situation-and-impact-assessment/30206
  (indexed) · MEV Capital on X, https://x.com/MEVCapital/status/1988581694476071222 (indexed).
- **E1:** membrane-app `public/data/oct10-2025/` (`evm-migration` @ `28c674d`; manifest `generatedAt`
  2026-09-15T03:17:19Z; built from the owner's raw pull, committed at `research/recall-dataset/inputs/oct10/` on
  2026-10-04, OQ-14) · Amberdata, https://blog.amberdata.io/how-3.21b-vanished-in-60-seconds-october-2025-crypto-crash-explained-through-7-charts
  (indexed; source for the CEX 70%/40 min figure) · 21Shares, https://www.21shares.com/research/why-did-ethenas-stablecoin-remain-stable-onchain-but-depegged-on-binance
  (indexed) · kaskad Oct-10 Aave replay, https://github.com/mryavascann/kaskad/pull/11 @ `ae1a3e5` (fetched) ·
  Ethena dynamic cooldown, https://x.com/ethena/status/2032124964644798525 and
  https://governance.aave.com/t/llamarisk-insights-ethena-susde-dynamic-cooldown/24305 (indexed; on chain
  `cooldownDuration` is 86,400 s from block 24,669,809, §5).

---

## Appendix A — Completion log (draft → completed)

| # | Draft text | Change | Evidence |
| --- | --- | --- | --- |
| A1 | W "is 8h, or less if LTV passes the hard trigger (liq_LTV × 1.04)" | W by class; USD loops are no-delay (W = 0); T = M·(1+w) with w per asset | §3.1; `DeployFullSystem.s.sol:256-271,1127`; `Collateral.sol:348,424-432` |
| A2 | "Each minute, funds the venue returns repay debt" | Recall at discrete keeper calls; rollbacks under `TimerActive` and `LiquidationRaisedLtv` | §3.2; `LiquidationEngine.sol:1690`; `Cdp.sol:2474-2500` |
| A3 | R = repayment to borrowable LTV; `X = R(1 − RC)`; `RC = min(1, E/S)` | R_cure, R_liq with the 2,000 CDT minimum, step X (code form), RC over the episode | §4.3; `LiquidationEngine.sol:1623,2663-2737` |
| A4 | "Every Membrane position in a venue recalls at once … pro-rata" | First-come per position, up to min(claim, D); only losses pro-rata | §3.3, §4.4; `CuratorVault.sol:1398-1404` |
| A5 | Adapter rows as Membrane recall paths (PT AMM, sUSDe DEX) | Split: §6.1 Membrane recall; §6.2 external models feed DV liquidity, incumbents and the collateral sale | `specs/AUTONOMOUS_COLLATERAL.md` §11.8.3; `DeploymentVaultUSDe.sol:143-148` |
| A6 | Pool capacity "supply minus borrows" | `virtualUnderlyingBalance`; borrowers compete too | aave-v3-origin `ReserveLogic.sol:163-165` |
| A7 | Vault row "Morpho, Euler vaults" | Split queue walk vs Vault V2; V2 reads 0 through the DV | vault-v2 `VaultV2.sol:708-715` |
| A8 | "Transmuter band and cap" | No band: 1:1, fee 1–5% by utilization, LP floor budget, inventory, 5% probe haircut | §3.3; `Transmuter.sol:2019-2027,2085-2087,2385-2405`; `CuratorVault.sol:1525-1556` |
| A9 | sUSDe "7-day cooldown" as a constant | Dynamic 1–7 days since mid-March 2026; read per block | §5 |
| A10 | E1 "70% of liquidations landed in 40 minutes" | Labeled CEX; on-chain Aave Core 99.1% of debt in 40 min; Aave USD loops saw $39.9K of liquidations | §5 |
| A11 | E4 "A 2.8% move under a 15-min TWAP oracle"; "Morpho's lower-of rule" | The PT spot move was 2.45–2.7% (reports: 2.8–3%); the oracle moved −0.51% at the first liquidation; the lower-of oracle is the market creator's; Membrane's ESA added as oracle 0 | §5, §11 step 4 |
| A12 | E3 "Apr 18–24", "roughly 14%" | End by rule (lock end unknown, Apr 23–May 4); 14% is the borrow APR, supply ~12.4% | §5 |
| A13 | E2 "Nov 3–8"; no chain named | Nov 2–12, multi-chain, $285M across xUSD/xBTC/xETH | §5 |
| A14 | "early curation is autonomous vaults and models. This data sets their venue allowlist, caps and per-venue safe LTV" | Rule-vault constructor parameters + Disco-backing LTV input + coverage allowlist + forecaster safe LTV; no per-venue LTV parameter; "models" → OQ-13 | §1; `RotationStrategist.sol:8-31`; `Collateral.sol:523-563` |
| A15 | "Curators arrive only above a TVL threshold" | Kept as a go-to-market assumption, not a gate; OQ-6 | `CuratorRegistry.sol:130` |
| A16 | "Negative spread is a seniority claim: curator bonds pay first"; bond-funding question | Claim rule replaced; bonds and the looper hook to OQ-5 | §14; OQ-5; Carry `CuratorBondEscrow.sol:188-231,359-416` and `specs/SPEC_MAP.md:623-625` @ `236cdf97` (the board's START HERE bond line is likely stale, B19) |
| A17 | "Borrow cost is not 0%" with "Model Membrane's borrow rate as designed" | Labeled rate scenarios MR-CODE (fixed-rate segments, 200% clamp) and MR-DESIGN (o_v, a paths) | §4.6 |
| A18 | Open questions "Frozen-venue recall", "Delay optionality" | Answered by code; residual policy in OQ-3 and OQ-1. "Venue-failure loss" stays open as OQ-11 | §13 |
| A19 | "v0" for three things; "v5" | Harness named by repo and commit (the oct10 census, membrane-app `evm-migration` @ `28c674d`); it has no version numbers. P0–P3 phases | §2, §8.1 |
| A20 | "Controller policy … front-loading" | No on-chain controller; borrower self-repay rule added; protocol recall sizing kept as counterfactuals `recall_to_cure` / `recall_to_B` | §8.2 |
| A21 | Three embedded diagrams missing | Recall step (§8.2), build order (§10), P0 execution (§11) | — |
| A22 | Schema: eight tables, no types | Thirteen tables with keys and units; loader contract; post-launch event sources | §7 |
| A23 | `recall_log` with `blocks_to_fill`, `slippage_bps` | Recall is one transaction: `call_kind`, `seconds_since_breach`; return-leg cost moves to `recall_legs.transmuter_fee` | §7.1 |
| A24 | 1x/10x/100x without a base; three slippage levels unnamed | Base = cluster median draw, clones in one synthetic vault, `serve_rank`; 10/50/200 bps vs NAV | §4.4, §6.4 |
| A25 | "Prong 2 of the venue classification" | Not in repo; interim mapping; OQ-9 | §6.5 |
| A26 | Purpose "inside Membrane's liquidation window" | "before Membrane sells collateral" (W = 0 for USD loops) | §1, §3.1 |
| A27 | E1 "USDe hit $0.6567" | ~$0.65, Binance only; $0.6567 kept as [U] (no pinned source) | §5 |
| A28 | E1 "sUSDe's 7-day cooldown pushed fast exits to DEX pools" | Kept as [U] with the repo's 0.5–1.5% discount citation | §5 |
| A29 | "Reports say" (Coin Academy) reUSD unaffected | Attributed to Pendle/Steakhouse via CryptoRank | §15 |
| A30 | Decrypt link text "Stream Finance halts withdrawals after $93M loss" | That is The Block's headline; both linked with their real titles | §15 |
| A31 | Oracle 3 cap "from the largest hourly implied-yield move in calm history" | Kept; calm window defined (30 days, swap-size filter); p99 added as a sensitivity | §11 step 4 |
| A32 | Safe LTV "at the venue's Membrane cap" | Kept; the cap defined as min(venue cap, AUM cap) (MQ-9); sensitivities added | §4.5 |
| A33 | Alert "Your venue's exit capacity fell below your position" (no trigger) | Trigger = probe < P − 0.05·max(0, P − cdtBuffer) (the full-capacity probe value); second tier at R_cure; MQ-8 | §9 |
| A34 | E4 data "about a day of Pendle and oracle state" | Kept as t0 ± 24h; EV-4s added for the synthetic path | §5 |
| A35 | Undecided-policy example "with and without bond coverage" | Kept as a bonded-spread-floor scenario, alongside the window-class and rate scenarios | §12 |
| A36 | "four modeling choices need a call before v0 ships" | MQ-2 must be ruled before G1; the others have defaults or are resolved | §13 |
| A37 | "Venue-failure loss: who takes it" as open | Kept open (OQ-11): master and Carry behaviour stated; Carry slashes the bond pro rata, the memo says first-loss | §13.2 |
| A38 | "8-Hour Carry", "founding cohort" undefined | Interim readings stated; definitions to OQ-10 | §5, §9 |
| A39 | Owner, 2026-10-04, on OQ-1: "if I remember correctly the autonomous listing allows for delays so the story exists" | No delay at the 96% line is by design (keeper fees too low). The code confirms the autonomous 8h timer, with caveats; Ruling E (not built) removes it inside the onboarding window, so public lines claim it only after graduation | §0 item 1, §3.1, OQ-1, §14 |
| A40 | Owner: "This shouldn't roll back if we want users to pay less out of their collateral." | Recorded as conditional owner direction, not a ruling; not built; mid-window calls added to §4.1; `commit_partial_recall_unpaid` and `_paid` scenarios; keeper pay open | §4.1, §8.2, OQ-2 |
| A41 | Owner: "I dont understand this but it sounds wrong, like something we need to fix. Likely related to #2?" | Recorded as direction, not a ruling. Explained in plain words (the cure line is M, the sale aims at B, and each dollar sold at 93% removes only 7 cents of excess); "related to #2" answered: partly, since the 96% class has no window; fix options F1–F4; B not a borrow limit | §0 item 3, §4.3, OQ-15, OQ-16 |
| A42 | Owner: "There should be no Transmuter fee on the way back" | Implemented for the `CuratorVault` recall conversion on the Carry branch, not on master; DV buffer pre-conversion still pays the public fee on both; `return_leg` is master or carry, and a carry line runs master's liquidation path | §3.3, §4.6, §14 |
| A43 | Owner: "There is only no DEX leg when the deployed asset is USDC and we can swap back only thru the Transmuter." | No code base has a DEX leg; the owner's statement conflicts with §11.8.3 (OQ-17); a non-USDC deployed asset has no DV path today; `dex_nonusdc` counterfactual | §3.3, OQ-17, §14 |
| A44 | Owner (via the curator agent): "bonds were dropped" is false for the current Carry design | Ordinary bond and lender bridge described from the Carry branch; earlier text corrected | §0 item 6, §3.4, OQ-5, OQ-11, §14 |
| A45 | Owner: "removing that invariant removes a safety check" | Recorded on OQ-12 as keep the check; the rollback of the recall when the check fails is not ruled (OQ-12 b); lock band stays open | §0 item 2, OQ-12 |
| A46 | Owner: "the harness and stuff should be in membrane-app, search for them" | The search found the oct10 census on `evm-migration` @ `28c674d` (TypeScript); the draft's "backtest v5" code was not found; loader contract quoted; gate 1 rebuilt on the census | §7.2, §8.1, §8.2 |
| A47 | §5 tiers: "No news page and no RPC was reachable from the completion session" | Tier V also covers the release 0.2.0 chain tables; tags read on chain move to [V] with the table named | §5; `research/recall-dataset/data/chain/*/provenance.json` |
| A48 | §5 E4: the oracle at "−0.51%" at the first liquidation; "HF 1.006–1.03"; "Pendle pool ~$8.97M"; spot "~2.7% after"; "33 liquidations repaid $36.14M [L]" | −0.54%; HF 1.0053–1.0238 for the 19 borrowers liquidated; $8.92M; spot low −2.93% at block 25,829,928; 33 liquidations and $36.14M confirmed, no bad debt | `research/recall-dataset/data/chain/e4/oracle`, `research/recall-dataset/data/chain/e4/positions_t0`, `research/recall-dataset/data/chain/e4/pendle_state`, `research/recall-dataset/data/chain/e4/liquidations` |
| A49 | Event windows and kit: EV-3 start ~24,909,750; EV-4 end ~25,837,000; EV-4s "t0 + 7 days"; E1 "20:00Z" and "06:00Z"; E4 last liquidation "~25,829,936" | Resolved from chain: 24,908,285; 25,836,997; 25,880,043; 20:00:11Z and 06:03:35Z (kaskad's blocks kept); 25,829,936 exact | `research/recall-dataset/data/chain/e3/anchors`, `research/recall-dataset/data/chain/e4/blocks`, `research/recall-dataset/data/chain/e1/blocks` |
| A50 | EV-3 end: "the ARFC moved it during the event"; data bound "≤ ~25,026,270" | `optimalUsageRatio` 9200 throughout, no `RateDataUpdate`; the USDC and USDT caps were cut (blocks 24,952,469 and 25,038,926) and both made borrowable in e-mode 46 (block 24,919,731); the strict rule does not resolve through Aug 17; labeled 1 h fallback 25,061,022; MQ-7 | `research/recall-dataset/data/chain/e3/usdc_utilization`, `research/recall-dataset/data/chain/e3/config_events`, `research/recall-dataset/data/chain/e3/anchors` |
| A51 | §5 E3: "~99.9% utilization for ≥ 4 days", "~13.8%", "~12.4%", "< $3M available on Apr 22" [L] | ≥ 99.9% for 82.4 h (3.4 days) inside a 3.9-day span (Apr 19 05:32Z to Apr 23 03:20Z), longest unbroken 11.3 h; on Apr 22 borrow 11.8–14.0%, supply 10.4–12.6%, available $2.68 to $34.2M | `research/recall-dataset/data/chain/e3/usdc_utilization` |
| A52 | §5 kits "To resolve": the MetaMorpho vaults on the E4 USDC market at t0; the largest E3 USDC vault | E4: bbqUSDC (USDC market), bbqUSDT (USDT market); Vault V2 adapters supply 82% of the USDC market. E3: steakUSDC | `research/recall-dataset/data/chain/e4/metamorpho_vaults_t0`, `research/recall-dataset/data/chain/e4/market_suppliers_t0`, `research/recall-dataset/data/chain/e3/metamorpho_ranking_start` |
| A53 | sUSDe cooldown "dynamic 1–7 days" (A9) | `cooldownDuration` 86,400 s since block 24,669,809, unchanged to the E3 start; 604,800 s on Oct 10, 2025 | `research/recall-dataset/data/chain/e3/susde_cooldown` |
| A54 | MQ-7: E4 borrows "$52.2M vs ~$76.8M"; E1 Morpho exposure; "if none did, E1 … moves to rung 4" | $76.83M; 32 markets, 10 on a market-price oracle, one breached (sUSDe/USDT); E1 keeps a small Morpho looper line | `research/recall-dataset/data/chain/e4/positions_t0_checks`, `research/recall-dataset/data/chain/e1/morpho_markets` |
| A55 | §7.2 "the round log matches 0 of 107 Aave per-block prices" with no cause; E1 kit "Chainlink ETH/USD aggregator `0x7c7F…`" | Cause: the census reads the public aggregators, Aave its own source aggregators; both ETH/USD aggregators named; `usdeOnchain` is a minute-end value (B21, B22) | `research/recall-dataset/data/chain/e1/census_feeds`, `research/recall-dataset/data/chain/e1/usde_price_path` |
| A56 | §8.2 gate 1 at `tier = committed`: "within ±0.005 USD of the published values" | Rounding-envelope rule, because the committed inputs are rounded too; the literal verdict is reported beside it. Release 0.2.0: envelope 2,350/2,350, literal 1,659/2,350. At `tier = raw` (A60) all 691 literal misses pass, so they were input rounding | `research/recall-dataset/data/calibration/gate1-summary.md`; `research/recall-dataset/data/calibration/gate1-raw-summary.md` |
| A57 | §7.1 columns and enums | `positions.venue_id`; `venue_state.active`, `borrowing_enabled`, `accrued_to_treasury`; verdict `incomplete`; `n/a` in `return_leg` and `m_used`; the mixed-proxy-sides rule; provenance tags are labels | `research/recall-dataset/src/schema.ts`; `research/recall-dataset/data/MANIFEST.json` `shared_schema_gaps` |
| A58 | §4.1 and §4.4 gaps: `n_calls`, pokes at L ≤ M, the rollback maximum for `LiquidationRaisedLtv`, the bridge's pre-launch exposure | Defined: every call sent counts; no poke at L ≤ M; one maximum per episode over all reverted calls; tracked AUM at 1% (`bound_worst`) | `Cdp.sol:2330-2343`; carry `CuratorBondEscrow.sol:41,376-416` and `CuratorRegistry.sol:189,462,972-976` @ `236cdf97`; `research/recall-dataset/src/membrane/episode.ts:256-267` |
| A59 | OQ-14 (i) "share the raw pull"; §11 Material with h unknown; the 90-day calm window; the USD-yielding list | (i) answered: committed at `research/recall-dataset/inputs/oct10/`; `incomplete` when the signs differ; MQ-10; MQ-11 | `research/recall-dataset/inputs/oct10/PROVENANCE.md`; `research/recall-dataset/data/RESULTS.md` |
| A60 | §8.1 "Raw E1 pull … owner to supply"; §8.2 gate 1 at `tier = raw` not run; §15 E1 "built from a raw pull that is not committed" | Supplied and committed. The census re-run on it reproduces `evidence.json` byte for byte. Its mainnet rows match the E1 chain pull row for row (Aave 902/902, Morpho 247/247 in EV-1, rounds 343/343), and every field is equal or differs by a named, row-checked rule, 0 unexplained (Aave 808/902 rows equal in every field, 94 differ by the owner's pre-position netting, its `intra_block_seq` definition or float formatting; rounds 340/343). Gate 1 at `tier = raw` passes 2,350/2,350 (commit `73f3bd1e`, after release 0.2.0; in `hypotheses` from release 0.2.1) | `research/recall-dataset/data/calibration/gate1-raw-summary.md`; `research/recall-dataset/data/calibration/oct10-crosscheck.json` |
| A61 | §11 step 5 "did any USD collateral breach during the lock?"; OQ-2, OQ-16 and MQ-3 without data | Answered with release 0.2.0 rows: no E3 loop's HF, modeled under Aave pricing, fell below 1 (and no `LiquidationCall` hit one), and 10 Membrane runs call on the P0 oracle, all cured; no E4 mid-window call; 153,102 of 811,476 feasible replays start with L₀ > B; incumbent parameters pulled for E1, E3, E4 | `research/recall-dataset/data/RESULTS.md`; `research/recall-dataset/data/chain/*/` |
| A62 | §3.2 "asks for up to the full debt"; §8.2 recall sizing as counterfactuals only | Owner direction (2026-10-05): ask only down to B (OQ-18); `recall_to_B` becomes a first-class scenario beside `baseline` | `LiquidationEngine.sol:1314-1320,1451-1454,1748-1761,2700-2737` |

---

## Appendix B — Repo findings surfaced while grounding (not spec changes)

A combined fix task covers B1, B2 and B7; a separate task covers B8, B11 and B13 (liquidation at the 96% line).

| # | Finding | Evidence | Effect on this dataset |
| --- | --- | --- | --- |
| B1 | `DeploymentVaultAaveV3._venueLiquid` uses `USDC.balanceOf(aToken)`, not Aave's `virtualUnderlyingBalance`. Any donation lifts the probe above what `withdraw` can pay; the over-sized withdraw reverts inside try/catch and the DV recalls **0** while real liquidity exists. If the `CuratorVault` then delivers 0 after probing liquidity, it is banned 24h | `contracts/vaults/DeploymentVaultAaveV3.sol:43-56`; aave-v3-origin `ReserveLogic.sol:163-165` | Model both probes (`baseline` vs `probe_fixed`) |
| B2 | `DeploymentVault4626._venueLiquid` uses `venue.maxWithdraw`, which Morpho Vault V2 hard-codes to 0, so a DV over a Vault V2 (or a Vault V2 queued directly in a `CuratorVault`) recalls nothing | `DeploymentVault4626.sol:51-53`; vault-v2 `VaultV2.sol:708-715`; `CuratorVault.sol:1196-1239,1847-1854` | `membrane_reachable = false` for V2 venues |
| B3 | A `susde` DV over real sUSDe (asset USDe) cannot be created by the factory: the deposit token must be USDC or CDT. The only test uses a CDT-asset mock | `DeploymentVaultFactory.sol:322-324`; `DeploymentVaultUSDe.sol:50-52`; `test/DeploymentVault/USDe.t.sol:21,39` | sUSDe recall is counterfactual (`susde_dv_fixed`) |
| B4 | `CuratorAllocator` requires an 18-decimal paired asset; real 6-dec USDC blocks the deposit route (board O4, open) | `contracts/CuratorAllocator.sol:69-71` | G3 launch blocker |
| B5 | The post-recall T test can block liquidation past T until expiry | §3.2; OQ-2 | Owner question |
| B6 | Doc drift: `specs/SIMULATION_HARNESS_PROMPT.md:74` (delay 1h); `docs/research-sims/` absent though cited; `specs/CAPITAL_LOSS_SURFACE.md:272` says E4 had no bad debt "because the discount-curve leg held" (a min() leg cannot hold a price up, and it was not binding); board node 4.11 "containment flow has NOT been designed" is stale (`docs/CS3-CONTAINMENT-DESIGN.md` is implemented); `specs/verbose/01-credit-core.md:2347-2349` describes the recall-only fee base wrongly; `DEFAULT_LIQUIDATION_DELAY_S` (`LiquidationEngine.sol:401`) is unused; the gas figures at `CuratorVault.sol:1414-1426` measure the retired `coverageOf` walk | as cited | Do not cite these as authority |
| B7 | A DV pays a withdrawal shortfall from its CDT buffer **in CDT**, but `CuratorVault._withdrawFromVenue` credits only the USDC balance change. The CDT is stranded outside `totalAssets` (a depositor loss), while the probe still counts it, so a DV liquid only in CDT can cause a zero-delta 24h ban | `DeploymentVaultBase.sol:452-457,726-756`; `CuratorVault.sol:644-646,1872-1884` | Excluded from `avail_q`; counted in the probe; the stranded amount updates later claimants' state and is reported as `cdt_stranded_usd` (§4.2) |
| B8 | The monotone check plus the keeper ramp and `liqFee` appear to block every partial sale of a no-delay position above about 97.5% LTV (M = 96%), even at zero sale discount, until LTV reaches 100%. Derived from code; not yet test-pinned | `Cdp.sol:2474-2500`; `LiquidationEngine.sol:1821-1833`; §3.2 | OQ-12; report `raised_ltv_revert` |
| B9 | The harness's contract constants drifted from `32056e97`: a 4%/8h window on every asset (launch USD assets are no-delay); a Membrane fee of 0 (`LIQ_FEE = 1e16`); stale line citations; a cited `saveByDelay` that does not exist; B treated as the borrow cap; and a timer that clears the moment LTV returns ≤ M, while the contract clears it only inside a call (`LiquidationEngine.clearRecoveredTimer`, `:926`, or a `Cdp.liquidate` call on the recovered position) | membrane-app `lib/position-sim/membrane.ts:39-55,102-105` (`evm-migration` @ `28c674d`), `curePath.ts:14-73`, `components/Simulator/Simulator.tsx:195-206` | Sources of the gate 1 mechanism correction |
| B10 | membrane-app's venue recorder reads Aave instant liquidity as `underlying.balanceOf(aToken)`, the B1 probe | membrane-app `scripts/lib/venue-reads.mjs:246-297` | Do not load its snapshots as `available_liq` |
| B11 | `max_borrow_LTV` limits nothing: borrow and withdraw check D/C ≤ M, so a 96% position is one accrual tick from a no-window liquidation that sells about 43% of C. The deploy comment "(93% borrow LTV)" reads otherwise | `Cdp.sol:1852,2008`; `CdpInternal.sol:323-330`; commit `fc92ed4f` message; `DeployFullSystem.s.sol:266-268` | OQ-16 |
| B12 | Autonomous listings stamp w = 0.95, so T ≥ 100% for M > 51.3%. The delayed keeper ramp, measured from T, is 0 below T, and an insolvent position only arms the 8h timer. Ruling E and the 4%-at-graduation fix are not built | `Collateral.sol:348`; `LiquidationEngine.sol:1572-1576,1690,1821-1830`; `docs/DISCO-FAMILY-KEYING-DESIGN.md:202,364`; `GAS_DECISIONS.md:69,75,90` | Autonomous cells: keeper pay = stipend only on master; ramp from M once the 2026-09-17 fee ruling merges (OQ-1) |
| B13 | The engine sizes the restore without fees; "lands marginally above B" is false at 96% (it lands at 94.4–95.6%) | `LiquidationEngine.sol:2690-2709` | Report `landing_ltv`; OQ-15 |
| B14 | The 2026-08-12 study's artifacts are in neither repo; its data were ETH/BTC at a 90% ceiling, before the 96% class existed | `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md:482-485,499-505`; commit `6039d8c5` | Do not cite the study for the 96% class |
| B15 | Carry: the recall probe still haircuts 5% and caps conversion at the public LP-floor room (0 room ⇒ buffer only), while execution is fee-free and floor-exempt | Carry `CuratorIncentiveFacet.sol:485-497` vs `Transmuter.sol:1874-1879,2286-2322` | `baseline` vs `probe_fixed` |
| B16 | Carry: a failed recall conversion is not caught; it reverts the recall and bans the vault for 12h for every position (master catches it and serves the buffer) | Carry `CuratorVault.sol:1775-1781`; `LiquidationEngine.sol:1273-1279`; `Cdp.sol:285,3323-3344` | Report `conversion_revert_ban` |
| B17 | Carry: the ordinary bond's loss debit is pro rata, not first-loss as the memo says; at the 0.05% minimum it returns about 0.05% of a realized loss | Carry `CuratorIncentiveFacet.sol:584-600`; `test/CuratorVaultIncentivesIntegration.t.sol:690-729`; `docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:871-878` | OQ-5, OQ-11 |
| B18 | The Carry branch predates master's 2026-09-17/19 liquidation changes: no no-delay class (every asset capped at 90%; sUSDS and scrvUSD listed at 88% / 86% with a 4%/8h window), no paid recall-only lane, no monotone check; 12h ban with the pointer kept vs 1 day with it removed; 1.2M vs 500k call gas; stale §11.8.3 text | Carry `LiquidationEngine.sol:1422-1478`; `Cdp.sol:270,285,3323-3344`; `Constants.sol:23`; `DeployFullSystem.s.sol:250-262`; master `LiquidationEngine.sol:1603-1657`, `Cdp.sol:2474-2500` | A `carry` line runs master's §3.2 path and listings with Carry's return leg, bonds and rates (§3.3). A merge must keep master's lane and check |
| B19 | The repo board's "DROPPED: … bonds" (2026-09-06) is likely stale: the 2026-09-11 paired-bond rulings (`specs/SPEC_MAP.md:624` @ Carry) postdate it. The curator agent's reading, that the drop meant the old reputation-bond curve, is unverified: that curve is still in code on both bases, and the canonical board is outside both repos | `AGENT_BOARD.md:25` master; Carry `specs/SPEC_MAP.md:623-625`, `CuratorRegistry.sol:693-709` | Do not cite the board line on bonds |
| B20 | Carry: bond recapitalization lands after a liquidated borrower's shares are burned, so it never reaches that borrower | Carry `CuratorVault.sol:1708-1855,1186-1196`; `CuratorRedemptionFacet.sol:277-307` | OQ-11(b) |
| B21 | membrane-app's Curve column `usdeOnchain` (the oct10 1-minute grid) is a minute-end quote: it equals the `get_dy` of the address kit's Curve USDe/USDC pool at the end of its minute on 222/222 grid ticks. Read as the value in force during the minute, it looks ahead up to 60 s | `research/recall-dataset/data/chain/e1/usde_price_path`; `research/recall-dataset/data/chain/e1/findings` key `curve.summary` | Read it at the minute's end (§7.2) |
| B22 | membrane-app's census prices ETH and BTC from the public Chainlink aggregators (`0x7d4e…6fb5`, `0x4a34…84f1`; they reproduce its minute columns on 2,880/2,880 minutes), not from the source aggregators Aave priced with (`0x7c7f…20e3f8` for WETH, `0xdc71…0502` for cbBTC). This explains why the round log matches 0 of 107 Aave prices in `evidence.json meta.anchor` | `research/recall-dataset/data/chain/e1/census_feeds`; the `aggregator` column of `research/recall-dataset/inputs/oct10/chainlink_rounds.csv` | `census_compat` keeps the census's round log; a leg that must equal Aave's price reads `getAssetPrice` at N − 1 (§7.2) |
