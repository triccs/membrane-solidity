# CDT through the entry / circulation / exit lens: current values and proposed values

**Date:** 2026-10-10. **Status:** design memo only. No contract, script or test was changed.
Every proposal below is a functional change or a launch-config change, so each one needs
owner sign-off (owner rule: functional changes need owner OK).

**Refs read.** `origin/master` = `16e12329` (contracts identical to `32056e97`). Branch
`origin/feat/curator-incentives-integration` = `ef15d946` (written **INT** below). Board =
`triccs/membrane-board` `AGENT_BOARD.md` at `4585b490` (cited as `board L####`).
Cites without a ref prefix are `origin/master`.

**Limits of this memo.**

- The owner's local memory files are on the Mac and were not available to this cloud
  session. Their substance was recovered from the board where possible (section 7).
  `carry-gtm-plan` and `savings-vault-yield-stickiness` could not be recovered.
- Foundry could not be installed in this container (download blocked). So **no finding
  here is forge-reproduced**. Code findings are static reads, verified line by line.
  The tests that would prove or kill them are listed in section 6.

---

## 0. The answer in one page

The owner's framework says the exit has to come first. CDT inverts that order today.

| Leg | What CDT has today | Main friction |
|---|---|---|
| **Exit** | No public CDT→USDC path for a wallet. The Transmuter's CDT→USDC side is closed to the public (`Transmuter.sol:1979-1982`). Master's wallet redemption (`RedemptionEngine.redeem`) was ruled out on 2026-09-10 and is retired on INT (INT `RedemptionEngine.sol:191-194`). | A wallet holder exits only through a DEX, or through a tranche round-trip that INT treats as a defect to close. The peg has a ceiling (the entry fee) but no hard floor. |
| **Circulation** | CDT earns nothing in a wallet. It earns in Transmuter tranches (64% + 16% of revenue). It settles liquidation bids and Auction buys. Debt is denominated in CDT and interest is not minted. | Liquidation bids get no premium (bidders receive collateral at oracle parity, `LiquidationEngine.sol:2072-2074`). USDC usage fees are stranded, never credited to the tranches that supplied the inventory (`Transmuter.sol:3942-3971`, no reader of `pendingPairedRevenue`). |
| **Entry** | The only mint is CDP borrowing (`Debt.mintBorrow`). The Transmuter's USDC→CDT side resells CDT inventory. It does not mint. | The entry fee curve uses **lifetime** counters. So the ruled 30 bp base averages **1.87%** over the pool's capacity, and entry **closes for good** once lifetime swaps equal lifetime LP USDC deposits. The daily mint quota is 10% of outstanding debt, which throttles a young protocol. |

> **Revised 2026-10-10 after the owner's response — see section 9.** The owner gave the
> reason for the CDT→USDC blocker (keep CDT from tracking a USDC depeg). That channel is the
> USDC→CDT side, and a new finding, R32, opens it with no fee and no floor. The exit fee is now
> dynamic (the owner wants a fee). The liquidation premium design is revised. The daily mint
> quota floor is agreed (T21). The revised ranking is in 9.8.

**Ranked shortlist as first written (section 8 has the detail; 9.8 supersedes the order):**

1. **Open a public CDT→USDC "pocket exit" on the Transmuter**, with a flat fee of 5 bp (0 bp is also defensible).
   Capacity is the net USDC that public entry swaps brought in. It is never LP-deposited
   USDC and never a carry exposure. This mirrors Sky's LitePSM pocket.
2. **Replace the lifetime utilization counters with live ones**, and lower the curve
   ceiling from 5% to 1%. This removes the 1.87% average and the permanent closure.
   It also closes a flash-loan reset of the curve (new defect candidate **R31**).
3. **Give the daily mint quota an absolute floor**: `max(10% × outstanding, Q_MIN)`.
4. **Credit USDC usage fees to the tranches that supplied the swap inventory.**
5. **Make the liquidation-queue premium pay** (open item H6). This gives CDT a paid
   settlement use that is not a yield wrapper.

---

## 1. How CDT maps onto the three legs

Membrane is a lender. That decides who pays the "mint" cost.

```
            ENTRY                         CIRCULATION                       EXIT
  borrower posts collateral   ─┐
  Cdp.increaseDebt             ├─► CDT (the ONLY mint: Debt.mintBorrow, Debt.sol:338-365)
                               │      │
  carry: Cdp mints, Transmuter │      ├─► wallet (earns 0)                  ─► DEX only
  swaps CDT→USDC fee-free,     │      ├─► Transmuter tranche (earns 80% of  ─► exitVault (junior: 14d+2d)
  USDC goes to a CuratorVault  │      │   revenue + usage fees)             ─► RedemptionEngine
                               │      ├─► liquidation queue bid (no premium)    (INT: tranche shares only)
  public: USDC→CDT through     │      ├─► Auction buys, q-racing fees
  Transmuter, 30 bp + u² curve ┘      └─► repay debt (interest is not       ─► burn
  (resells inventory, no mint)            minted, so borrowers must buy CDT)
```

The medieval-mint problem maps like this:

| Mint role | Membrane today |
|---|---|
| Bullion brought to the mint | Collateral posted to a CDP (sUSDS, scrvUSD, syrupUSDC, WETH). |
| Brassage (the mint's charge) | The borrow LTV gap (3%, `Constants.sol:39`), interest on undeployed debt (the avoidance rate, genesis 1%), and the Transmuter entry fee for a buyer who does not borrow. |
| Note-lending banker who carries the cost | **The carry.** Deployed debt pays 0% interest (`Cdp.sol:5985-5996`). The CuratorVault's realized-yield split pays the protocol instead (board L11659, 2026-09-09 ruling). Yield on the reserve asset carries the minting cost, as it did for a bank of issue holding interest-bearing reserves. |
| Transport / distribution | Gas is paid by the borrower. The Transmuter LPs carry the inventory that lets a non-borrower buy CDT. The entry fee pays them, but see C1: the USDC fee is never credited to them. |

So Membrane has a credible "paymaster" for entry: the carry yield. The weak legs are the
exit (no public floor) and distribution (the entry fee curve ratchets shut).

---

## 2. EXIT

### 2.1 Current values

| Path | Who may use it | Fee | Capacity | Cite |
|---|---|---|---|---|
| Transmuter `transmute(cdtIn=true)` | Only the Transmuter itself and the Cdp. A wallet reverts `CdtToPairedRestricted`. | n/a for a wallet. The Cdp is fee-exempt. | Transmuter USDC balance. | `Transmuter.sol:1979-1982`, `:1993-1996`, `:2084-2087` |
| Cdp peg borrow (`increaseDebt(..., pegDebt=true)`) | A borrower, for newly minted CDT only. | 0 | Transmuter USDC balance. | `Cdp.sol:1891`, `:2044` |
| `drawForVault` | A listed CuratorVault. | 0 | Transmuter USDC balance. All or nothing. | `Transmuter.sol:2339`, `:2408` |
| `RedemptionEngine.redeem` (master) | Any wallet. **Owner ruled 2026-09-10 to remove this** (board L12437). | 0 to the redeemer. φ is withheld from the vault, not the redeemer. | CuratorVault USDC, lowest realized rate first. At most 32 vaults per walk. The rest becomes a FIFO claim. | `RedemptionEngine.sol:82-86`, `:160-180`, `:253-262`, `:302-317` |
| `Transmuter.redeemTrancheShares` → `routeRedemption` (INT) | Tranche-share holders only. Wallet CDT gives no right. | 0 to the lender. φ is a 5 bp bond tripwire on the curator. | CuratorVault USDC. Unserved CDT is refunded at once. | INT `RedemptionEngine.sol:149-194`, INT `Transmuter.sol:2369`, INT `CuratorBondEscrow.sol:41` |
| Tranche round-trip: `enterVault(CDT)` then `exitVault(PAIRED)` | Anyone, while the composition gate and the CapController cap are inactive (both are at launch). | 0 | Escrow-free USDC. | INT commit `ef15d946` (`test/PocCdtToPairedViaTranche.t.sol`); same code on master (`Transmuter.sol:1496-1509`, `:1696`) |
| Junior tranche exit | Junior LP. | 0 | Needs `requestSwitch`, then 14 days, then a 2-day window. | `Transmuter.sol:3368`, `DeployFullSystem.s.sol:587`, `Constants.sol:117` |
| Senior / global senior exit | Senior LP. Locked during the 90-day onboarding window. Global senior is never locked. | 0 | Escrow-free CDT + USDC. Reverts `ExitPayoutShortfall` if short. | `Transmuter.sol:3781-3787`, `Collateral.sol:83`, `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md:34` |

Other exit values:

- `MAX_USAGE_FEE = 5e16` (5%) (`Constants.sol:43`). The `TransmuterInvariants.sol:65` comment
  still says 10% and is stale.
- `usage_fee` changes only through `updateOperationalConfig`, which is `onlyOwner` and
  immediate (no timelock) (`Transmuter.sol:3442-3457`). After `renounceOwnership` it is
  frozen for life (`DeployFullSystem.s.sol:148-166`, checklist F/G).
- CapController caps only CDT-side LP deposits in `enterVault`. It never blocks a swap or a
  redemption (`Transmuter.sol:1496-1509`). It stays at 0 ("free passage") until 180 days,
  4,320 observations and a 10% baseline external ratio (`CapController.sol:17-18`, `:223-232`).
- The 2026-09-11 ruling adds a 1% deadband market quote after CapController activates
  (board L8391). It is design-only. It is not built on either ref.

### 2.2 Frictions

1. **No public exit for wallet CDT.** On INT the only wallet route is the tranche round-trip,
   and INT records that as an open launch-config finding to close. If it is closed and
   nothing replaces it, CDT's peg floor rests only on DEX depth and on borrowers buying CDT
   to repay.
2. **The round-trip is free, flash-loanable, and undercuts the Transmuter's own direction
   gate** while the composition gate (`compositionLeeway == 0`, `Transmuter.sol:1523-1525`)
   and the CapController cap are inactive. The deploy script never calls
   `setCompositionTarget` (`DeployFullSystem.s.sol:373`, comment only).
3. **Master's wallet redemption is unsafe with 6-decimal USDC.** `CuratorVault.serveRedemption`
   compares the 18-decimal CDT amount with USDC units directly (`CuratorVault.sol:1053-1086`).
   This is already known and blocks production on master (board L12559, L12582;
   `docs/PAIRED-ASSET-DECIMALS-DESIGN.md` row A-DEC). INT fixes it. Not re-filed here.
4. **Exit capacity competes with carry.** Carry draws (`drawForVault`, fee-free) take any USDC
   in the Transmuter. No USDC is reserved for an exit.
5. **Junior LPs wait 14 + 2 days.** That is a by-design notice period, not a defect. It means
   junior tranche shares are not a liquid exit instrument.

### 2.3 Peers

See section 4 for the full table with sources. The exit-relevant numbers:

| Peer | Exit path | Exit fee | Who | Source (as of 2026-10-10 unless stated) |
|---|---|---|---|---|
| Sky LitePSM | DAI→USDC, 1:1 | **0** (`tout = 0`; never changed since 2024-07 deploy). 7-day volume $2.75B out, $3.13B in. | Anyone, one tx | Read on-chain by this session: `tout()` and `tin()` both return 0 at `0xf6e7…3042` (a dummy selector reverts as a control). [Etherscan](https://etherscan.io/address/0xf6e72Db5454dd049d0788e411b06CfAF16853042) |
| Spark PSM3 (Base, Arbitrum) | USDS→USDC | 0 | Anyone | [spark-psm](https://github.com/marsfoundation/spark-psm) |
| Aave GHO GSM | GHO→USDC / GHO→USDT | **15 bp / 10 bp** (entry is 0) | Anyone, capped exposure | [Aave docs](https://aave.com/docs/developers/gho); on-chain read by the peer lane |
| Liquity v2 BOLD | redeem BOLD→collateral, lowest-rate troves first | 0.5% floor + decaying base rate; live **0.70%** | Anyone | [Liquity docs](https://docs.liquity.org/v2-faq/redemptions-and-delegation) |
| crvUSD | no redemption; PegKeepers withdraw below peg | n/a (soft floor only) | — | [Curve docs](https://docs.curve.finance/developer/crvusd/pegkeepers/overview) |
| USDC (Circle Mint) | USDC→USD | 0 to 5 bp over $2M/day (tiers from 2026-03-15; secondary sources conflict on some bands) | KYB institutions only | [Circle help](https://help.circle.com/s/article/USDC-redemption-structure) |
| USDT (Tether) | USDT→USD | max($1,000, 0.1%), $100k minimum, $150 verification | Verified customers, "several days" | [tether.to/fees](https://tether.to/en/fees/) |
| Ethena USDe | USDe→USDC | 0 bp for onboarded users (secondary source) | Whitelisted KYC/KYB | [Ethena docs](https://docs.ethena.fi/technical-design/minting-usde/mint-and-redeem-contract-v2) |

The counter-example matters most. **GHO launched in July 2023 with no PSM exit and traded
at about $0.96–0.98 for months.** Borrow-rate increases alone did not restore the peg. The GSM
exit did ([Blockworks](https://blockworks.co/news/gho-aave-peg-stablecoin-arbitrage),
[DL News](https://dlnews.com/articles/defi/aave-community-to-vote-on-gho-redemption-proposal/),
[GSM temp check](https://governance.aave.com/t/temp-check-gho-stability-module/13927)).
A CDP stablecoin whose only floor is "borrowers buy back to repay" has already been tried, and
it held about 2–4% under par. That is CDT's position on INT today.

### 2.4 Proposals

**X1. Public "pocket exit": CDT→USDC on the Transmuter, flat fee 5 bp, capacity = net public USDC inflow.**

- **Mechanism.** Add a public `transmute(cdtIn=true)` leg with its own counter
  `pocket = Σ public USDC in − Σ public USDC out`. A wallet may take USDC only while
  `pocket ≥ amount`. The leg never pays out LP-deposited USDC, the senior refill escrow, or
  USDC that carry has drawn.
- **Why the pocket.** Public entry swaps sold the LPs' CDT for USDC. A pocket exit buys
  that CDT back with the same USDC. LP composition returns to where it was before the entry
  swap, and the LPs keep both fees. This is the LitePSM "pocket" idea: the PSM pays out
  only the gem that its own swaps brought in.
- **Carry competition.** The pocket must be reserved from carry draws (`drawForVault`,
  `drawCarryForVault` on INT). Carry then draws only from LP-deposited USDC
  (`pairedSideTotal`, `Transmuter.sol:558`). This is the literal "exit first" order.
- **Values.**

  | Value | Proposed | Class |
  |---|---|---|
  | `PUBLIC_EXIT_FEE_WAD` | 5 bp (`5e14`). 0 bp is defensible (see 2.5). | Immutable constant |
  | Pocket bound | net public USDC inflow, live | Immutable rule (code) |
  | Pocket reserved from carry draws | 100% | Immutable rule (code). Owner decision. |

- **Compatibility with the 2026-09-10 ruling.** That ruling removed public redemption from
  the *RedemptionEngine* because a wallet redemption reduced lender live exposure without
  closing a lender claim. The board's own guard says "public monetary redemption, if
  retained, must not counterfeit lender-exposure closure" (board L12433). X1 touches no
  CuratorVault and no lender exposure, so it fits that guard. Whether to remove the public
  CDT→paired blocker is still listed as "genuinely open" (board L8417). X1 is a concrete
  answer to that open question.

**X2. Live utilization and a live LP floor (also fixes R31).** This change serves the exit
and the entry. It is described under entry (N1) because the curve prices entry.

**X3. Close the tranche round-trip only after X1 exists.** Recommended value: a one-block
minimum hold between `enterVault` and `exitVault` for the same user. That kills flash-loan
use (R31) at negligible user cost. With X1 live, the round-trip saves at most 5 bp, so the
composition gate can stay a market matter rather than a launch fuse.

**X4. Paired asset = native USDC.** The owner's ideal is a permissionless swap to an external
USD account. On-chain, the closest is CDT→USDC at par plus USDC's own off-ramp. USDC has the
cheapest off-ramp of the large stablecoins (section 4). A front end can route
CDT → pocket exit → USDC → bank. No protocol value changes. Keep USDC as the paired asset.

**Keep unchanged.** Lender exit through `RedemptionEngine` at par with no lender fee (INT).
`MAX_WALK = 32`. φ as a curator-side 5 bp bond tripwire (2026-09-11 ruling, board L12689).
These already put the exit cost on the curator, not the exiting lender.

### 2.5 Exit risks

| Risk | Effect under X1 | Bound |
|---|---|---|
| CDT trades below par (CDT dump) | Arbitrageurs drain the pocket to 0. LPs end up back in CDT, which is their pre-entry position. | Pocket bound. No LP-deposited USDC leaves. After CapController activation the ruled 1% deadband quote applies. |
| USDC depeg | Exit buyers pay out USDC that is worth less. That favours LPs. Entry is the risky side: see N1's live floor. | Live floor `pocket ≤ pairedSideTotal`. |
| Carry starved of USDC | Carry capacity falls by the size of the pocket. | Owner decision: 100% reservation is "exit first". A partial reservation (for example 50%) is the alternative. |
| Fee too low (0 bp) | Round-trip wash flow costs only gas (≈ $0.03–0.05 on L1 today, section 4), and LPs earn nothing for turning inventory. With live utilization (N1) a round trip leaves `u` unchanged, so wash flow cannot move the curve. | 5 bp: a $1M round trip costs $500 plus the entry fee. Sky runs 0/0 with no visible harm (section 4). |
| Pocket empty at a bad moment | Exit unavailable until new entry flow arrives. | This is honest: the exit is "always available up to what entry brought in". Holders above that size use the DEX or the lender route. |

---

## 3. CIRCULATION

### 3.1 Current values

| Value | Current | Class | Cite |
|---|---|---|---|
| Revenue split disco / junior / senior / reserve | 20 / 64 / 16 / 0 | Launch-window config, frozen at renounce | `DeployFullSystem.s.sol:398-400`; 14d+2d path `AccessControl.sol:229-269` |
| Founder revenue skim | 1% for 4 years | Immutable constant | `Constants.sol:294`, `:299`; `RevenueDistributor.sol:634-636` |
| Revenue dispersal window | 7 days | Immutable constant | `Constants.sol:143` (its NatSpec still says 1 day) |
| Interest on deployed (covered) debt | 0% | Immutable rule | `Cdp.sol:5985-5996`; ruling board L11921 |
| Interest on undeployed debt | the avoidance rate | Market-set (curator buckets) | `Cdp.sol:6151-6188`; `CuratorRegistry.sol:1044-1082` |
| Avoidance genesis seed | 1% | Immutable constant | `CuratorRegistry.sol:167` (INT `:189`) |
| Discovery set | master: lowest 0.5% bucket, member ≥ 3% of exposed AUM. INT: cheapest 9% of AUM, 0.1 pp bands. | Immutable constants | `CuratorRegistry.sol:149`, `:178`; INT `CuratorRateIndex.sol:17`, `:24` |
| Curator declared-rate change gate | 7 days | Immutable constant | `CuratorRegistry.sol:146` |
| φ | master: 50 bp floor × linear shortfall, withheld from the vault. INT: 5 bp bond tripwire, 12 h lock. | Immutable constants | `RedemptionEngine.sol:82`, `:302-306`; INT `CuratorBondEscrow.sol:41`, INT `CuratorPhiFacet.sol:22` |
| Transmuter swap-fee routing | `send_swap_fee = false`. CDT fees go to `undistributedFees` (credited pro rata). **USDC fees go to `pendingPairedRevenue`, which nothing reads.** | Launch config | `DeployFullSystem.s.sol:584`; `Transmuter.sol:3942-3971`, `:521` |
| Liquidation-queue premium | 1–50 (deploy max 30). **Never affects payout.** Bidders get collateral at oracle parity. | Market-set in name only | `LiqQueue.sol:254-256`; `DeployFullSystem.s.sol:203`; `LiquidationEngine.sol:2072-2074`; open item H6 |
| CDT as a pricing denomination | Never ("CDT is never a pricing denomination") | — | `oracle/DenomResolver.sol:12` |
| CDT payments | Auction buys, q-racing mint fee (25 CDT) and hatch fee (3 CDT), PointsSystem weights | — | `Auction.sol:494-497`; `script/DeployQRacingMint.s.sol:35`; `PointsSystem.sol:281-283` |

### 3.2 Where CDT can live, scored against the framework

| Venue | Why CDT is there | Moneyness or yield wrapper? |
|---|---|---|
| Wallet | Nothing pays it. | Money, if the exit is credible. Today it is not (section 2). |
| Transmuter tranche | 80% of revenue plus CDT usage fees. | Yield wrapper. It is also the swap inventory, so it does real work: it is the Transmuter's LP. |
| Liquidation-queue bid | Buys collateral in a liquidation. | **Settlement use.** But with no premium a rational bidder has no reason to stay (H6). |
| Repayment | Debt is in CDT and interest is not minted (`Debt.sol:367-374`). Borrowers must buy CDT. | **Unit-of-account demand**, like a tax paid in the issuer's money. Carry debt pays 0%, so carry creates no such demand. |
| Auction / q-racing | Pays in CDT. | Settlement, small. |
| CuratorVault (CDT-denominated) | Carry exposure. | Yield wrapper. CDT vaults are not redemption-exposed (`CuratorRegistry.sol:1088-1101`). |

### 3.3 Proposals

**C1. Credit USDC usage fees to the tranches that supplied the swap inventory.**
Today the public USDC→CDT fee lands in `pendingPairedRevenue` and no code reads it
(`Transmuter.sol:3969`; the same on INT `:4118`). The USDC sits in the balance as an
uncredited surplus. LPs who supplied the CDT that was sold get nothing from that fee.
Proposed value: 100% of the USDC usage fee is credited pro rata to tranche stake, the same as
CDT fees via `distributeSwapFees` (`Transmuter.sol:2695`). Class: code fix (owner OK).
Why it matters for circulation: with X1, LPs earn on both directions of a two-way flow. Then
the Transmuter is paid to be a deep CDT↔USDC market, not only a carry funding pool.

**C2. Make the liquidation-queue premium pay (H6).** A bid at premium p should receive
collateral worth `consumeCdt × (1 + p)` from the seized collateral, as in the Rust source
(`bid.rs:607-608`, per the H6 row of the `membrane-architecture-contract` skill; the
`membrane-failure-archaeology` skill records that "every rational bidder bids `MIN_PREMIUM`"). Values: keep premium tiers 1–30%
(deploy max), market-set by bidders. Class: code fix (owner OK). It needs the LiqQueue↔LE
re-architecture that H6 already names. Why: it gives CDT a non-yield, working-capital use.
Liquidation buyers must hold CDT before the event. That is settlement demand, and it is
deepest exactly when the system needs it.

**C3. Depth over width: three venues, not twelve.** Go deep on:

1. the Transmuter, two-way (X1 + N1 + C1);
2. **one** CDT/USDC AMM pool. The 2026-09-11 ruling needs a mature CDT pool before Disco can
   install a CDT price route (board L8391). Route activation needs ≥ 10% of the asset's Disco
   backing (Q10, board L1007). So this pool is on the critical path of the post-activation
   quote anyway;
3. the liquidation queue (C2).

INT adds five asynchronous venue-wrapper families and four ledgers (`IntermediateSettlement4626`,
`PushStreaming4626`, `ScheduledOneShot4626`, `StreamingClaim4626`, `SynchronousTerminal4626`).
That is width on the carry side. It does not add a single place where CDT itself is used.

**Keep unchanged (no evidence to move them).**

- Revenue split 20/64/16. No data here shows that a different split changes where CDT
  circulates. R30 (the hole recap takes junior revenue) is a separate open defect.
- Avoidance-rate discovery and the 1% genesis seed. They are market-set after genesis, which
  is the owner's preferred shape.
- CDT itself stays non-yielding. Yield stays in wrappers (tranche shares, `TrancheVault`).
  This is the USDS/sUSDS split. It keeps the base asset money-like rather than an MMF share.

---

## 4. Peer evidence

Collected by a research lane on 2026-10-10. "Chain" = read over public RPC at block
≈ 26,158,500. Items marked [2nd] have only a secondary source. The LitePSM fee read was
repeated by this session (section 2.3).

### 4.1 Primary mint / redeem paths

| Peer | Entry fee | Exit fee | Min size | Access | Source |
|---|---|---|---|---|---|
| Sky LitePSM (USDC↔DAI) | 0 | 0 | none | anyone, atomic | chain; [dss-lite-psm](https://github.com/makerdao/dss-lite-psm) |
| Sky old PSM, history | 1% → 0.1% → 0 (2020-21); **1% for 18 days in March 2023** (SVB); 1 bp Aug–Oct 2024 | 0.1% → 0 (2021); 1 bp Aug–Oct 2024 | none | anyone | [emergency exec, Mar 2023](https://vote.makerdao.com/executive/template-executive-vote-emergency-parameter-changes-march-11-2023); File events on [old PSM](https://etherscan.io/address/0x89B78CfA322F6C5dE0aBcEecab66Aee45393cC5A) |
| Spark PSM3 (L2) | 0 | 0 | none | anyone | [spark-psm](https://github.com/marsfoundation/spark-psm) |
| Aave GHO GSM | 0 | 10–15 bp (was 20 bp in Jan 2025) | exposure caps 175M / 85M | anyone | [ARFC](https://governance.aave.com/t/arfc-deploy-statausdc-and-statausdt-gsms-on-ethereum/20682) |
| Circle USDC | 0 (wire fees only) | 0; 5 bp over $2M/day on Standard / Institutional tiers | none stated | KYB institutions | [Circle Mint](https://www.circle.com/circle-mint) |
| Tether USDT | 0.1% | max($1,000, 0.1%) | $100k + $150 KYC | verified customers | [tether.to/fees](https://tether.to/en/fees/) |
| Ethena USDe | 0 [2nd] | 0 [2nd] | none found | whitelisted | [cryptobriefing](https://cryptobriefing.com/ethena-free-usde-usdc-minting-redemption/) |
| frxUSD (USDC custodian) | 0 | 0 (1 bp on RWA custodians) | 200M mint cap | — | [Aave ARFC thread](https://governance.aave.com/t/arfc-onboard-frxusd-to-aave-v3-core-instance-on-ethereum/23513/14) |

### 4.2 CDP stablecoins: borrowing side

| Peer | Borrow cost | Upfront fee | Min debt | Max LTV | Source |
|---|---|---|---|---|---|
| Liquity v2 BOLD | user-set rate; 75% of interest to the stability pool | 7 days of average interest; same fee for a rate change within 7 days | **2,000 BOLD** | 110% MCR on ETH (≈ 90.9%) | [Liquity docs](https://docs.liquity.org/v2-faq/borrowing-and-liquidations) |
| Liquity v1 LUSD | 0 | 0.5%–5% | 2,000 LUSD | 110% MCR | [Liquity v1 docs](https://docs.liquity.org/liquity-v1/faq/borrowing.md) |
| crvUSD | 3.5–3.6% (rate rises as price falls and PegKeeper debt rises) | none found | — | — | [Curve docs](https://docs.curve.finance/developer/crvusd/monetary-policy/agg-monetary-policy-v4) |
| Aave GHO | 4.50% variable, governance-set | none | — | per collateral | chain |
| **CDT (this memo)** | avoidance rate (genesis 1%) on undeployed debt; 0% on deployed | none (T14 → T16) | 20 (proposed 100) | 96% no-delay / 90% delayed | sections 3, 5 |

### 4.3 Market and gas

| Item | Value | Source |
|---|---|---|
| Uniswap v3 0.01% USDC→USDT, extra cost vs a $1k quote | 0.06 bp at $100k, 0.43 bp at $1M, 2.4 bp at $10M | chain (QuoterV2) |
| Curve 3pool fee | 1.5 bp | chain |
| Curve crvUSD/USDC (thin pool, $4.2M USDC) | breaks at $10M | chain |
| L1 base fee | 0.082 gwei (2026-10-10); 0.03–0.23 gwei over the past year in samples | chain |
| Cost of a 150–170k-gas swap on L1 | ≈ $0.03–0.05 | chain, ETH $2,487 |
| sUSDS savings rate / scrvUSD | 3.80% / ≈ 2.8% | chain |

### 4.4 What the evidence says about fee values

1. **Gas is no longer the friction; the fee is.** At $0.03–0.05 per swap, any fee above
   ≈ 1 bp sets the peg band for trades above ≈ $500. A two-sided fee pair `(f_in, f_out)` gives a
   band of about `[1 − f_out, 1 + f_in]` (`tripartite_fee_model.py`).
2. **No large peer charges more than 15 bp on its primary path,** and the PSMs (Sky, Spark)
   charge 0. The ruled 30 bp CDT entry base is 2× GHO's exit fee and 3× Tether's. Master's 1%
   equals Sky's 2023 *emergency* setting.
3. **Sky's lesson: default to 0, but keep separate in and out levers** so the inflow side can be
   closed in a reserve-asset depeg without touching exits (March 2023). After renounce CDT has
   no governance lever. A convex curve on **live** utilization is the immutable equivalent: it
   rises by itself as public USDC fills toward the LP floor, and it never touches the exit.
   Sky's emergency value (1%) is a reasonable ceiling for it.
4. **GHO's asymmetric fee (0 in, 10–15 bp out)** protects a finite reserve. X1 protects the
   reserve with the pocket bound instead, so the exit fee can be lower (5 bp).
5. **Liquity's dynamic redemption fee** is for redemptions against *borrowers' collateral*, where
   a run has a cost to third parties. The pocket exit takes no borrower collateral, so no
   run-pricing term is needed.
6. **Depth is the real limit for size.** Even Uniswap's deepest stable pool runs out of range at
   $10M on one leg. CDT will not have DEX depth like that early. That is why the Transmuter
   must be the exit venue, not a DEX.
7. **Issuer off-ramps are all KYC-gated.** No large stablecoin offers the owner's ideal
   (a permissionless swap to an external USD account). USDC is the cheapest gated off-ramp
   (0–5 bp; Coinbase 1:1 [2nd]). Tether is the most expensive (≥ 0.1%, $100k minimum).

---

## 5. ENTRY

### 5.1 Current values

| Value | Current | Class | Cite |
|---|---|---|---|
| Mint path | CDP borrow only; `Debt` is the sole minter | Immutable | `Debt.sol:338-365` |
| Origination / open / close fee | none (T14 → T16: rejected) | — | grep of `contracts/`, `script/`; board START HERE ruling index |
| Max LTV cap: no-delay class / delayed class | 96% / 90% | Immutable per listing | `Constants.sol:23`, `:32`; `DeployFullSystem.s.sol:269-272` |
| Borrow gap | 3% (borrow at cap − 3%) | Immutable constant | `Constants.sol:39` |
| Launch assets | sUSDS 96% cap, 25M supply cap. scrvUSD 96%, 5M. syrupUSDC 96%, supply cap **0** (blocked on 6-dec semantics). WETH 90%, delayed 4%/8h. | Launch config, cap immutable | `DeployFullSystem.s.sol:242-272` |
| Starting LTV max / move per period / glide | 40% / 5 pp / 14 days | Immutable constants | `Constants.sol:189`, `:221`, `:248` |
| Onboarding window | 90 days | Immutable constant | `Collateral.sol:83` |
| Borrow rate | avoidance rate on undeployed debt; 0% on deployed debt; 3% fallback while unwired | Market-set | `Cdp.sol:1030`, `:6151-6188`; `DeployFullSystem.s.sol:193`, `:1462` |
| Max adaptive rate | 200% at deploy; config hard cap 100% applies only to later writes | Launch config | `DeployFullSystem.s.sol:196`; `Constants.sol:69` |
| Debt cap | 1B CDT | Launch config | `DeployFullSystem.s.sol:194` |
| Daily mint quota | 10% of `cdt_minted` at window roll; genesis window falls back to the debt cap | Immutable hard cap 10% | `Debt.sol:344-350`, `:597-612`; `Constants.sol:85`; `DeployFullSystem.s.sol:197` |
| Minimum debt | 20 CDT at borrow; 2,000 CDT liquidation chunk floor; 100 in `DeploymentDefaults` | Launch config | `DeployFullSystem.s.sol:192`, `:486`; `DeploymentDefaults.sol:51` |
| Transmuter USDC→CDT base fee | master 1%; INT 30 bp (ruled 2026-09-11, board L8469) | Launch config, frozen at renounce | `DeployFullSystem.s.sol:582`; INT `:548` |
| Transmuter fee curve | `base + (5% − base) · u²`, `u = S / D` | Immutable | `Transmuter.sol:2394-2405` |
| Transmuter LP floor | `S + x ≤ D` | Immutable | `Transmuter.sol:2011-2027` |
| `S`, `D` | **lifetime, monotone**. One writer each, both `+=`. | — | `Transmuter.sol:1569` (D), `:2135` (S) |
| Gas | borrower pays; `CdpRouter` + ERC-2612 permit; INT adds gasless `permitPositionOperator` and one-tx `depositBorrowAndCarry`; no paymaster; mainnet only | — | `CdpRouter.sol:58-61`; INT `Cdp.sol:213-224`, INT `CdpRouter.sol:222`, `:304` |

### 5.2 Frictions

**E-1. The fee curve ratchets on lifetime counters.** `S` (public USDC swapped in) and `D` (LP
USDC deposited) only grow. LP exits, carry draws and CDT→USDC flows never reduce them. So `u`
is a lifetime ratio, not a utilization. Model output
(`docs/research/tripartite_fee_model.py`):

| Base fee | u = 0.25 | 0.50 | 0.75 | 0.90 | Volume-weighted average over the full capacity |
|---|---|---|---|---|---|
| 1% (master) | 1.25% | 2.00% | 3.25% | 4.24% | **2.33%** |
| 30 bp (INT, ruled) | 0.59% | 1.47% | 2.94% | 4.11% | **1.87%** |

The average follows from `∫₀¹ base + (cap − base)·u² du = base + (cap − base)/3`.

**E-2. Entry closes for good.** At `S = D` the floor reverts every public entry swap
(`ExceedsUsdcLpFloor`). With $10M of LP USDC and steady demand of $250k/day, entry closes on
day 40. With $50M it closes on day ~203. It reopens only if new LP USDC arrives. This hits
hardest in a carry-heavy system: carry draws drain Transmuter USDC and leave CDT inventory that
LPs want to sell, but the lifetime floor blocks that sale even while the pool holds no USDC.

**E-3. New defect candidate R31: the counters can be reset with a flash loan.** `D` rises on
any `enterVault` with USDC (`Transmuter.sol:1569`) and never falls. A senior or global senior
deposit can exit in the same transaction: post-onboarding seniors have no lock and no intent
gate (`Transmuter.sol:3781-3787`), and no exit fee was found. So a deposit-then-withdraw of
USDC raises `D` for gas only. That lowers `u`, resets the fee to its base, and loosens the LP
floor. A sophisticated buyer pays the base. A naive buyer pays the curve. Status: static read,
**untested** (forge unavailable here). Test in section 6.

**E-4. The daily mint quota throttles a young protocol.** The quota is 10% of `cdt_minted`
when the 24-hour window rolls (`Debt.sol:344-350`, `:609-611`). Only a window that opens with
zero minted falls back to the debt cap (`:606-607`). If day 1 mints $100k, day 2 may mint $10k.
Growth is capped at ×1.1 per day. The launch supply ceiling is about $28–31M (93% borrow LTV
on the 25M sUSDS and 5M scrvUSD token caps; sUSDS trades near $1.11). From $100k that takes
≈ 59–60 days of saturated demand. 10% is also the
immutable hard cap (`Constants.sol:85`), so no launch config can lift it.

**E-5. Three different minimum-debt values.** 20 CDT can be borrowed, but the liquidation
chunk floor is 2,000 CDT and the defaults library says 100. The owner wants minimum debt as
low as possible (board L13146).

**E-6. Interest is not minted** (`Debt.sol:367-374`). Aggregate debt exceeds CDT supply by
accrued interest, so borrowers must buy CDT to close. That is good demand for CDT (section 3.2),
but today the only on-chain source is the ratcheting entry curve.

### 5.3 Proposals

**N1. Live utilization and a live floor (fixes E-1, E-2, E-3).**

| Value | Current | Proposed | Class |
|---|---|---|---|
| Utilization `u` | `S_lifetime / D_lifetime` | `pocket / pairedSideTotal` (both live; `pairedSideTotal` already falls on LP exit, `Transmuter.sol:1121`) | Immutable rule (code change) |
| LP floor | `S_lifetime + x ≤ D_lifetime` | `pocket + x ≤ pairedSideTotal` | Immutable rule (code change) |
| Curve ceiling | 5% | **1%** | Immutable constant |
| Base fee | 30 bp (ruled) | **10 bp** recommended; 30 bp acceptable once the curve is live | Launch config (owner decision: revisits 2026-09-11) |

- The live floor keeps the anti-depeg intent: public USDC held never exceeds the USDC that LPs
  chose to deposit. Keep today's carve-out for a pool with no LP USDC at all
  (`cumulativePairedDeposited > 0` guard, `Transmuter.sol:2019`), or the CDT-only pool could
  never sell inventory. That carve-out is an owner detail.
- With a live `u`, the X1 pocket exit lowers `u` again, so the curve is a congestion price.
  It no longer works as a lifetime tax.
- Why a 1% ceiling: the hard capacity bound is the floor, not the fee. A 5% ceiling only
  prices the last units of capacity. That is where an honest buyer most needs the exit (or
  entry) to work. No PSM-style peer in section 4 charges more than 15 bp. Sky used 1% only
  as an 18-day emergency setting in March 2023.
- R31 dies with this change, because a deposit-then-withdraw no longer moves a live
  denominator in net. Add the one-block hold (X3) as a second guard.

**N2. Daily mint quota floor (fixes E-4).**
`quota = max(borrow_limit_pct × minted_at_window_start, Q_MIN)` with `Q_MIN` an immutable
constant. Proposed `Q_MIN = 2,000,000 CDT/day`. That reaches the $28–31M launch supply ceiling
in about 14–15 days of saturated demand. It still bounds a one-day oracle-manipulation mint to ~2M
(plus 10% of outstanding). The supply caps (25M, 5M) and the 96% caps already bound the
collateral side. Class: immutable constant (code change).

**N3. Minimum debt 20 → 100 CDT on the main CDP (fixes E-5).** The board's gas audit puts
the keeper break-even for a 96%-LTV position at about $98 of debt at 1.5 gwei, and about
$3,300 at 50 gwei (≈ 760k liquidation gas, ETH ≈ $3,600; board L13146). A 20 CDT no-delay
position is therefore unprofitable to liquidate even at low gas, which turns it into bad debt.
Proposed: `Cdp.debtMinimum = 100e18`, which matches `DeploymentDefaults.DEBT_MINIMUM`
(`DeploymentDefaults.sol:51`). Keep the 2,000 CDT liquidation chunk floor and its gas index
(`DeployFullSystem.s.sol:484-486`): it sizes partial-liquidation chunks, not positions. Class:
launch config. The owner's "minimum debt as low as possible" goal (board L13146) is better
served by the pooled lite-bucket CDP the owner likes (`docs/LITE-BUCKET-CDP-MEMO.md`), where
the liquidatable unit is the bucket, not the user.

**N4. Keep the LTV caps (96/93 for no-delay, 90 for delayed).** They are ruled (2026-09-17/19,
board L13135, L13809). They sit inside peer practice: Liquity v2's 110% minimum collateral ratio
is ≈ 90.9% LTV for ETH. Morpho Blue's governance-approved LLTV set reaches 98% for
correlated pairs (secondary source only:
[eco.com](https://eco.com/support/en/articles/13064566-what-is-morpho-morpho-blue-vaults-and-tvl-2026)).
No change proposed.

**N5. Distribution: no protocol paymaster.** The owner rule is no owner gates after launch. A
protocol paymaster would need a funding source and a policy, which is a gate. Front ends can
sponsor gas through ERC-4337 paymasters off-protocol. The INT one-transaction
`depositBorrowAndCarry` and gasless operator permit already remove the extra approval
transaction. Keep them.

### 5.4 Entry risks

| Risk | Proposal | Bound |
|---|---|---|
| USDC depeg floods the Transmuter with bad USDC | N1 | Live floor: public USDC held ≤ LP USDC deposited. |
| Oracle manipulation mints a lot in one day | N2 | `Q_MIN` + supply caps + 96% cap + the oracle breaker (Q10). |
| A lower base fee cuts LP income | N1 | C1 credits fees that today reach nobody. X1 adds exit-side fees. |
| A higher minimum debt (100) shuts out the smallest borrowers | N3 | That is the purpose: below about $98 a 96%-LTV position is not worth liquidating at 1.5 gwei (board L13146). The lite-bucket CDP is the route to smaller positions. |

---

## 6. Tests and simulations needed

None of these was run (forge unavailable in this container). Each one is a pass/fail gate for
its proposal.

| ID | Test | Pass condition | Kills or proves |
|---|---|---|---|
| T-R31 | Forge PoC on master: `enterVault(USDC, global senior)` then `exitVault` in one tx, then a public entry swap | Fee charged equals the base fee, and the floor admits more than the pre-reset room | Proves R31. Must fail after N1. |
| T-RATCHET | Forge: repeated public entry swaps until `S = D`; then LP exit; then another entry swap | Master: last swap reverts `ExceedsUsdcLpFloor` though USDC left the pool. After N1: it succeeds | Proves E-2; gate for N1. |
| T-POCKET | Invariant (two-sided, per N10): `pocket == Σ public in − Σ public out`; `pocket ≥ 0`; exit USDC paid never exceeds pocket; `pairedSideTotal` USDC never paid to an exit; carry draws never reduce pocket | All hold over a fuzzed mix of entry, exit, carry draw, LP enter/exit | Gate for X1. The attacker wants pocket to over-state (to drain LP USDC). |
| T-FEE-CREDIT | Balance-delta test: after a public entry swap, the tranche's claimable USDC rises by exactly the fee | Holds; no USDC surplus left uncredited | Gate for C1. |
| T-QUOTA | Replay a launch with a small day-1 mint; measure days to reach the supply ceiling with and without `Q_MIN` | ≤ 14 days with `Q_MIN = 2M` | Gate for N2. |
| T-PREMIUM | LE + real LiqQueue (no mock, see the C3 note in the architecture skill): a 10% premium bid receives 1.10× collateral value | Balance delta matches; sell wall gets the remainder | Gate for C2 (H6). |
| SIM-PEG | Agent-based arbitrage: CDT DEX pool + Transmuter both ways, with fees and gas, under a CDT dump and a USDC depeg | Price stays in `[1 − f_out − g/size, 1 + f_in + g/size]` while the pocket is non-empty; LP USDC is never paid out | Sizes `f_out` and the pocket reservation. |
| SIM-CARRY | Carry draws vs a reserved pocket over a growth path | Report the carry capacity lost to the reservation | Informs the owner decision in X1. |

---

## 7. Owner rulings this memo relies on (recovered from the board)

| Date | Ruling | Board |
|---|---|---|
| 2026-09-06 | T9/T13/T16/T17: φ is a redemption-only fee, linear, routed to the Transmuter. Superseded in shape on 2026-09-08 by a curator-funded tripwire; `MAX_PHI_WAD = 5e14` on 2026-09-11. | L9726, L9845, L9938, L9912, L11633, L12689 |
| 2026-09-09 | Deployed debt accrues 0% interest; the protocol is paid through the CuratorVault yield split; undeployed debt uses the avoidance rate. | L11659, L11921 |
| 2026-09-09 | The lender-exit guarantee is primary; borrower interest and rebalancing are fallback. | L11861 |
| 2026-09-10 | `RedemptionEngine` is Transmuter-share-only. Wallet CDT gives no redemption right. | L12437 |
| 2026-09-11 | Public USDC→CDT base fee 30 bp; curve and 5% ceiling kept; carry and recall fee-free. | L8469 |
| 2026-09-11 | Par quote until CapController activates, then a 1% deadband. Whether to remove the public CDT→paired blocker is "genuinely open". | L8391, L8417 |
| 2026-09-17/19 | Stable launch assets are no-delay; one listing parameter, `max_ltv_cap`; > 90% means no delay. | L13135, L13809 |
| launch rule | "nothing owner-gated outside launch"; resting shapes: self-expiring launch fuse, template-frozen factory, staked/slashable guardian. | `docs/COLLATERAL-SWAP-MODULE-DESIGN.md:161-163`; `docs/AUTONOMOUS-ORACLE-RISK-REGISTER.md:107-110` |

Memory files: `stable-collateral-no-delay-ruling` and `carry-requires-debt-deployment` were
recovered. `owner-rulings-2026-10-09-oracle-carry-rates` (oracle half only, via Q10),
`disco-ltv-slot-ladder-ruling`, `membrane-charges-through-venues` and
`cdt-demand-yielding-collateral-strategy` were recovered in part. `carry-gtm-plan` and
`savings-vault-yield-stickiness` were not found. If any of those memories conflicts with a
proposal here, the memory wins and this memo is stale.

---

## 8. Ranked shortlist: the five highest-leverage value changes

Ranked by how much each one moves a leg from "absent or janky" to "works", per unit of code.

| # | Change | Leg | Current → proposed | Class | Owner decision needed |
|---|---|---|---|---|---|
| 1 | **X1 public pocket exit** | Exit | wallet CDT→USDC on the Transmuter: blocked → open, fee **5 bp**, capacity = net public USDC inflow, pocket reserved from carry draws | Code + immutable constant | (a) Answer the open question at board L8417: remove the public CDT→paired blocker in this pocket-bounded form? (b) Confirm it is compatible with the 2026-09-10 Transmuter-share-only ruling (it does not touch lender exposure, board L12433). (c) Reserve 100% of the pocket from carry draws, or a fraction? (d) 5 bp or 0 bp? |
| 2 | **N1 live utilization + live floor** (closes R31) | Entry, and exit capacity | `u = S_life / D_life` → `pocket / pairedSideTotal`; ceiling 5% → **1%**; base 30 bp → **10 bp** | Code + immutable constants + launch config | (a) Approve the functional change. (b) Ceiling 1%? (c) Revisit the 2026-09-11 30 bp ruling, given that 30 bp on the lifetime curve averages 1.87%. |
| 3 | **N2 daily mint quota floor** | Entry | `10% × outstanding` → `max(10% × outstanding, 2M CDT/day)` | Code + immutable constant | Approve `Q_MIN` and its value. Or confirm that a large day-1 seed (lockdrop) makes it unnecessary. |
| 4 | **C1 credit USDC usage fees to tranches** | Circulation | USDC fee stranded in `pendingPairedRevenue` → 100% credited pro rata to tranche stake | Code fix | Approve. State whether the RevenueDistributor should take a slice (`send_swap_fee`, today `false`). |
| 5 | **C2 liquidation premium pays (H6)** | Circulation | bid premium has no effect → bidder receives `(1 + p)` × CDT value in collateral | Code fix (re-architecture named in H6) | Approve opening H6 now, or defer it past launch. |

Also recommended, smaller: **N3** minimum debt 20 → 100 CDT (launch config); **X3** one-block
enter→exit hold (kills flash use of the tranche round-trip); **X4** keep native USDC as the
paired asset for the off-ramp.

Not recommended to change: the revenue split (20/64/16), the avoidance-rate discovery and its
1% seed, the LTV caps (96/93/90), the junior 14+2 day notice, φ as a curator-side tripwire.
No evidence here shows that moving them improves any leg.

**Order of work if approved.** N1 first (it is the base that X1 and C1 sit on, and it closes
R31). Then X1 and C1 together (both touch `_transmuteCore` and fee routing; measure
Transmuter size against EIP-170 after each). N2 and N3 are independent. C2 is the largest and
can follow launch.

---

## 9. Owner response (2026-10-10) and revisions

This section supersedes the X1 fee value, the X3 fix, the C2 design and the section 8 ranking
where they conflict. Earlier sections are kept as written so the change is visible.

### 9.1 Why the CDT→USDC side is blocked, and which direction carries a USDC depeg

**Owner rationale (2026-10-10).** The blocker exists so that CDT does not track USDC in a USDC
depeg. In March 2023 USDC fell to about $0.87 and DAI followed it down. A 1:1 swap is needed
for the system to work, but that tracking must not happen.

**What carried the depeg in 2023.** USDC bottomed near $0.87 and DAI near $0.88 on 2023-03-11
([Decrypt](https://decrypt.co/123211/usdc-stablecoin-depegs-below-87-cents-amid-silicon-valley-bank-exposure),
[Cointelegraph](https://regional-front.cointelegraph.com/news/debtors-saved-over-100m-using-de-pegged-stablecoins-to-repay-loans)).
The Fed's review says the PSMs "were rapidly drained of liquidity"
([FEDS Notes, 2025-12-17](https://www.federalreserve.gov/econres/notes/feds-notes/in-the-shadow-of-bank-run-lessons-from-the-silicon-valley-bank-failure-and-its-impact-on-stablecoins-20251217.html)).
Arbitrageurs bought USDC at $0.87 and swapped it 1:1 into DAI. Maker's emergency fix was a 1%
fee on that **USDC→DAI** side (`tin`), not on DAI→USDC (section 4.1).

| Scenario | USDC→CDT (entry, open today) | CDT→USDC (exit, blocked today) |
|---|---|---|
| USDC depegs (the SVB case) | **This is the channel.** Arbitrageurs sell depegged USDC to the Transmuter for CDT at par. LPs end up holding bad USDC, and CDT is pulled toward USDC's price. | Unused. Nobody gives CDT worth $1 for USDC worth $0.87. |
| CDT trades below $1 (CDT-specific stress) | Unused. | Used. Holders take USDC at par and LPs receive CDT worth less. **This is the lender risk an exit fee must pay for.** |

So the CDT→USDC blocker does not protect against an SVB-type event. What protects against it
today is the LP floor on the entry side (`Transmuter.sol:2011-2027`). It bounds how much CDT
inventory depegged USDC can buy. Inside that bound CDT still follows USDC. Two bypasses remove
even that bound: R31 (section 5.2, E-3) and R32 (9.2).

### 9.2 R32: the tranche round-trip in the USDC→CDT direction has no fee and no floor

- `enterVault` values a USDC deposit 1:1 with CDT: `funds = fundsCdt + fundsPaired * pairedScale`
  (`Transmuter.sol:1421`).
- `exitVault(..., WithdrawAs.CDT)` pays that stake in CDT. The code calls the stake a
  "denomination-blind value claim" (`Transmuter.sol:1874-1883`).
- A global senior tranche position has no onboarding lock and no intent gate on exit
  (`Transmuter.sol:3781-3787`; `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md:34`). On INT, which has no
  global senior tranche, a per-asset senior position works the same once its 90-day onboarding
  window ends.
- CapController checks only CDT deposits (`Transmuter.sol:1496-1509`). The composition gate is
  off at launch (`compositionLeeway == 0`, `:1523-1525`).
- So deposit USDC, then exit as CDT, in one transaction. That is a USDC→CDT swap with no fee,
  no LP floor and no cap. Only escrow-free CDT bounds it.
- In a USDC depeg this is the SVB channel with no brake at all. It is the mirror of the
  CDT→USDC round-trip proved by INT commit `ef15d946`.
- **A hold time does not fix it.** A depositor who must wait still holds a free option: exit in
  USDC if USDC recovers, exit in CDT if it does not. LPs write that option for nothing.
- Fix direction (not decided): an exit that pays a different token than the user deposited is a
  swap, so it must pass the swap's gates (fee, LP floor and, after activation, the market quote).
  The alternative is to allow only `PROPORTIONAL` payout for the part of a stake that exceeds
  the user's own deposit composition.
- Status: static read, **untested**. Test T-R32: in one transaction, deposit USDC into the
  global senior tranche and exit with `WithdrawAs.CDT`. Pass if CDT out equals USDC in (×
  `pairedScale`) with no fee. Run it again with a public entry swap that is already blocked by
  `ExceedsUsdcLpFloor`: R32 is proved if the round-trip still succeeds.

**Revision to X3.** A one-block hold kills flash-loan use (R31). It does not close R32. Close
R32 with the fix direction above.

### 9.3 Is the fee curve volume-based or utilization-based?

It is written as utilization-based, but it behaves as a lifetime-volume ratchet.

- Formula: `fee = base + (5% − base) × u²` (`Transmuter.sol:2394-2405`).
- `u = S / D`. `S` is all USDC ever swapped in through the public entry side. `D` is all USDC
  ever deposited by LPs. Both only go up (`:2135`, `:1569`).
- Example with a 30 bp base. LPs deposit $10M USDC, so `D = 10M`. Buyers swap $5M USDC in, so
  `S = 5M`, `u = 0.5` and the fee is 0.3% + 4.7% × 0.25 = **1.475%**.
- Now LPs withdraw all their USDC and carry draws empty the pool. `S` and `D` do not change, so
  `u` is still 0.5 and the fee is still 1.475%. Only new LP USDC lowers it.
- A true utilization curve (N1) uses what is in the pool now: public USDC currently held,
  divided by LP USDC currently deposited.

The curve is not the SVB defence either way. A 13% USDC discount beats a 5% ceiling. The
defences are capacity (the LP floor) and a price check (9.5).

### 9.4 Exit fee: the owner wants one unless no fee is proven better for lenders

**Owner position (2026-10-10).** If CDT→USDC opens, charge a fee that pays lenders for the risk,
unless it can be proven that no fee benefits them.

Lender P&L on exit flow, per unit of CDT exited:

- Arbitrage exits happen when CDT trades at `P < 1 − f_out`. The LP pays `1 − f_out` USDC and
  receives CDT worth `P`. LP loss = `1 − f_out − P`. A fee cuts the loss on every unit and
  removes the exits inside the band.
- With `f_out = 0`, LPs lose `1 − P` on every exit. The only offset is indirect: a tighter peg
  may bring more CDT demand, more borrowing and so more revenue (LPs get 80% of revenue).
- That offset depends on how demand responds to peg quality, which no on-chain data here
  measures. So "no fee is better for lenders" cannot be proven now. **Default to a fee.** The
  owner's instinct holds on the direct P&L.

**Revised X1 fee: dynamic, priced for runs.**

| Value | Proposed | Class |
|---|---|---|
| Base exit fee | 10 bp | Immutable constant |
| Run term | Liquity v1 shape: each exit adds `½ × amount / pocket` to a base rate that halves every 12 h ([Liquity v1 docs](https://docs.liquity.org/liquity-v1/faq/lusd-redemptions)) | Immutable constants |
| Cap | 1%. That gives a hard CDT floor of $0.99 while the pocket lasts. It matches the ruled 1% post-activation deadband (board L8391). | Immutable constant (owner decision: 1% or 2%) |

This is volume-based on purpose: a CDT-specific run pays lenders more as it grows, and it slows
itself. Normal two-way flow pays 10 bp.

### 9.5 A USDC-depeg check on the entry side

The 2026-09-11 ruling already neutralises an SVB-type event after CapController activation. The
paired→CDT quote is `min(1, 1.01 / q)` with `q = CDT price / USDC price` (board L8391). At USDC
= $0.87 and CDT = $1, a USDC buys about 0.88 CDT, not 1. But activation needs at least 180 days
and a 10% external ratio. Until then the entry side quotes par.

Proposed: close the public USDC→CDT side (and every cross-denomination exit, R32) while the
Oracle reports USDC below `1 − δ` or `isPriceSafe` fails for it. Suggested `δ = 1%`, the same
as the deadband. It is the immutable equivalent of Maker's emergency `tin`. It needs a USDC price
route in the Oracle, and the Q10 breaker and staleness rulings apply to it. Class: code +
immutable constant. Owner decision.

### 9.6 Does the liquidation-queue premium pay?

**Today: no.** Every premium tier receives the same collateral per CDT. The queue splits the
collateral it was sent pro rata to CDT consumed, the same in every tier
(`LiqQueue.sol:1698`, `slotCollateral = sentAmount × consume / wantTotal`). The engine sends
collateral worth exactly the CDT consumed, at oracle price (`LiquidationEngine.sol:2072-2074`).
So a 20% bid and a 1% bid both earn 0%. The premium only sets the fill order, lowest first.
That is open item H6.

**The owner's question: if the best swap costs 10% and a bidder asks 20%, should they earn 20%
or 10%?**

- The 20% bid should not fill while a 10% route can take that slice. Filling it costs the
  borrower (and, past the buffer, the tranches) 10 points more than needed.
- When a bid does fill, pay its own premium (pay-as-bid, as in the Rust source). Lowest-first
  filling then makes bidders compete their premium down.
- So in the example the 20% bidder earns nothing and the 10% route takes the slice. The 20% bid
  fills, at 20%, only for size that no cheaper route can absorb.
- **No premium may exceed the position's collateral buffer.** At a 96% cap a position has
  `1/0.96 − 1 ≈ 4.2%` of collateral above its debt, before the protocol and caller fees. Any
  premium above that turns into bad debt. At 90% the buffer is about 11.1%.
- Today every queue is created with `LQ_MAX_PREMIUM = 30` (`DeployFullSystem.s.sol:203`, used at
  `:732` and `:1134`). That is harmless only because the premium pays nothing. Once it pays, 30%
  is far above both buffers.

**Revised C2.**

| Value | Proposed | Class |
|---|---|---|
| Payout | pay-as-bid: a filled bid at premium p receives collateral worth `(1 + p)` × CDT spent | Code (H6) |
| Fill rule | fill a tier only while `p` < the sell wall's quoted cost for the same slice | Code |
| `maxPremium`, no-delay assets (96% cap) | 3 (whole percent) | Launch config per queue |
| `maxPremium`, delayed assets (90% cap) | 9 | Launch config per queue |

### 9.7 Daily mint quota floor: agreed

**Owner ruling (2026-10-10).** The daily mint quota needs a floor. Board tag T21. The value is
not ruled yet. This memo proposes `Q_MIN = 2,000,000 CDT/day` (N2).

### 9.8 Revised ranking

| # | Change | Status |
|---|---|---|
| 1 | **Close R32 and R31, and add the USDC-depeg check (9.5).** These are the open SVB channels. They serve the owner's stated reason for the blocker directly. | Defects + owner decision on 9.5 |
| 2 | **Daily mint quota floor (N2).** | Ruled (T21); value open |
| 3 | **Live counters (N1).** | Owner decision |
| 4 | **Pocket exit (X1) with the dynamic fee of 9.4.** Only after item 1, so the exit opens on an entry side that cannot be flooded. | Owner decision |
| 5 | **Pay-as-bid liquidation premium with the fill rule and caps of 9.6.** | Owner decision (H6) |

C1 (credit USDC usage fees to the tranches) stays recommended. It is a small fix, not a ranking
item.

---

## 10. Owner rulings, second round (2026-10-10), and the value sheet

This section records the owner's second answer. Where it conflicts with sections 0–9, this
section wins. Board tags T21–T26.

### 10.1 Rulings

| Tag | Ruling (owner, 2026-10-10) | Notes |
|---|---|---|
| T21 | Daily mint quota floor = **2,000,000 CDT/day**: `quota = max(10% × cdt_minted at window roll, 2M)`. | Value now ruled. |
| T22 | **Open public CDT→USDC as a swap with a 5 bp fee.** The fee leaves room for external markets to offer cheaper trades later. | Owner accepts the carry-bypass trade-off: regular borrow interest still applies, and protocol carry should beat a manual carry. See 10.2. |
| T23 | **Fix the USDC usage fees.** Split them to the collateral assets equally, then tranche-weight within each asset. | Equal-per-asset weighting has a known weakness. See 10.3. Open sub-questions there. |
| T24 | **Liquidation premiums must pay. No premium caps.** Liquidate at any price to minimise bad debt. The market finds the best price. | Supersedes the 3 / 9 caps of 9.6. See 10.4. |
| T25 | **Close public USDC→CDT when USDC is more than 1% below peg, for non-deployed capital only.** Carry recalls are never blocked and stay fee-free. | Needs the recall seams of 10.5 first. |
| T26 | **A cross-denomination exit is a swap for the part outside the proportional exit.** That part pays the swap fee and passes the floor and the T25 breaker. A proportional exit, which draws what is behind the vault tokens, pays nothing. | This is the R32 fix direction. |

### 10.2 T22: does opening CDT→USDC let users route around carry?

The blocker's original second purpose was to keep USDC inside the carry system, so that users
could not swap around it and avoid carry fees. That route already exists today:

- `Cdp.increaseDebt(..., pegDebt=true)` mints CDT and swaps it to USDC for the borrower through
  the Transmuter, with no fee (`Cdp.sol:2030-2045`; INT `Cdp.sol:1997`). The Cdp is fee-exempt
  (`Transmuter.sol:1993-1996`).
- So a "manual carry" (borrow USDC, deploy it yourself) is possible now, at 0 fee, paying the
  normal borrow rate on the peg-debt pool.
- A wallet CDT→USDC swap at 5 bp is a more expensive version of the same route. It adds no new
  bypass. The owner's reasoning holds: manual carry pays interest, protocol carry pays from
  yield.

Open (asked before, not yet answered): is the pocket reserved from carry draws and from peg
borrows, fully or in part? A peg borrow takes Transmuter USDC the same way a carry draw does.

### 10.3 T23: the USDC usage fee split, and the weakness of an equal split

- Today the USDC fee lands in `pendingPairedRevenue` and nothing reads it (`Transmuter.sol:3969`).
  The CDT fee goes to `undistributedFees`, and `distributeSwapFees` pays it pro rata to stake
  across every tranche (`Transmuter.sol:2684-2694`).
- **Weakness of "equal per collateral".** Collateral assets are onboarded permissionlessly
  through Disco. Anyone who onboards a junk asset and stakes a small tranche in it would take
  `1/N` of every USDC fee. The board's global senior tranche review rejected an equal `G/N`
  weighting for this reason ("N inflatable by junk onboarding"; `membrane-change-control` N14
  corollary: a weight whose denominator is a count of permissionless objects is
  attacker-controlled).
- **Proposed instead:** split across assets by something that costs real value. Two candidates:
  1. each asset's share of tranche stake (what the CDT fee uses today), or
  2. each asset's share of outstanding debt (what drives its revenue).
  Then tranche-weight within the asset.

Open sub-questions for the owner:

1. Equal per asset, or weighted by stake or debt?
2. "Tranche-weighted" within an asset: pro rata to junior and senior stake, or the
   RevenueDistributor ratio (64 : 16, that is 80 : 20)?
3. Where does the global senior tranche fit? It holds no single collateral asset.
4. Should the CDT usage fee follow the same rule, so both fees use one split?

### 10.4 T24: making the premium pay, with no cap

**How the queue shipped without a working premium.**

- Rust prices each bid at `oracle_price × (1 − liq_premium)` (`bid.rs:607-608`). The port
  replaced that with Liquity's pro-rata pool. That pool gives every tier the same collateral per
  CDT (`slotCollateral = sentAmount × consume / wantTotal`, `LiqQueue.sol:1698`).
- The July 2026 audit found it as H6 (2026-07-05/06). It was deferred as a "model-level
  re-architecture" (`membrane-failure-archaeology` FA-11;
  `audit/artifacts-2026-07/06-REMEDIATION.md:215`).
- The C3 fix in the same wave made the engine send collateral worth exactly the CDT consumed, at
  oracle price (`LiquidationEngine.sol:2060-2074`). Before C3 the queue got all of the
  collateral for part of its value. After C3 every bid earns exactly 0%. Each fix was reviewed
  alone, and neither review asked what a bidder earns.

**The fix is smaller than "re-architecture" suggests.** The queue already keeps one Liquity P/S
pool per premium tier. All bids in a tier share one price, so the in-tier P/S math does not
change. Only the cross-tier split changes:

- tier `p` receives collateral worth `consume_p / (1 − p)` at oracle price, not a uniform
  pro-rata share;
- the engine must send the sum over tiers, so the engine↔queue call becomes quote-then-consume
  instead of `(maxAmount, sentAmount)`.

**Order of fill (reading of "the market finds the best price").** For each slice, take the
cheapest source:

1. queue tiers whose premium is below the sell wall's cost for that slice, lowest first;
2. the sell wall;
3. any remaining queue tiers, at any premium.

The liquidation always completes. No tier is refused for its price. A fill above the position's
buffer (about 4.2% at a 96% cap) books the shortfall as bad debt into the waterfall. The owner
accepts that as cheaper than not liquidating.

**Value.** Deploy every queue at the code maximum, `MAX_PREMIUM = 50` (`LiqQueue.sol:256`),
instead of `LQ_MAX_PREMIUM = 30` (`DeployFullSystem.s.sol:203`). Whether to lift the code
maximum itself is open.

### 10.5 T25: the depeg breaker needs authenticated recall seams first

On master every carry conversion back to CDT calls the **public** `transmute(false, ...)`:

| Call site | What it is |
|---|---|
| `CuratorVault.sol:955` (`settleProtocolPayment`) | protocol yield payment |
| `CuratorVault.sol:1641` (`repayUserDebt`) | liquidation recall |
| `DeploymentVaultBase.sol:590` (`repayUserDebt`) | liquidation recall |
| `DeploymentVaultBase.sol:711` (`rebalanceBuffer`) | buffer rebalance |
| `DeploymentVaultBase.sol:966` (`extFulfillIntent`) | borrower repay intent |

INT still has four of them (INT `CuratorVault.sol:1027`, INT `DeploymentVaultBase.sol:588`,
`:709`, `:964`). Each one pays the usage fee and counts against the LP floor today. The
2026-09-11 ruling already lists this as an open conformance gap (board L8469). With T25 it
becomes blocking: a breaker on the public side would also block every recall during a USDC
depeg.

So the order is:

1. route all five through authenticated, fee-free, breaker-exempt seams;
2. then add the breaker to the public side and to cross-denomination exits (T26).

**Why exempting recalls is safe.** A recall returns USDC that carry drew from the Transmuter.
`retireForVault` is bounded by `retiredOf ≤ drawnOf` (`Transmuter.sol:2370-2377`), so a recall
can never bring in more USDC than carry took out. During a depeg the LPs bear the loss on their
own USDC either way. The yield-payment path is bounded by realized gain.

### 10.6 Answers to the owner's questions

**Is 10 bp too high, given that we don't want to tax users?** 5 bp is ruled (T22), and it sits
inside peer practice: Sky charges 0, Circle 0–5 bp, GHO 10–15 bp. The 10 bp base plus run term
in 9.4 is withdrawn. With the pocket bound, a CDT run can cost the LPs at most the pocket. Keep a
run term only if SIM-PEG (section 6) shows that loss is too large.

**Do we need the fee curve?** Recommendation: **no. Drop it and keep a live LP floor.**

- With both directions open, the floor caps the **net** USDC imbalance, not the volume.
  Entry fills the pocket and exits drain it, and both pay the fee. Turnover is unlimited, so
  LPs earn on gross volume. The floor does not hold back fee income.
- When the floor binds, there is more demand for CDT than the Transmuter can serve. CDT then
  trades above `1 + fee`, which makes minting and selling profitable. The CDP supplies the rest.
  That is the right response, and it needs no price curve.
- The floor has to be live (N1). The lifetime version holds back exactly the utilization the
  owner is worried about.
- The SVB defence is T25 and the floor, not the curve.

**Entry fee.** The 30 bp base (2026-09-11) was ruled when the curve existed. If the curve is
dropped, a flat 5 bp on both sides gives a band of `[0.9995, 1.0005]` and the same room for
external markets that T22 wants. Owner decision.

### 10.7 Value sheet (current → ruled or proposed)

| Value | Current (master) | Ruled / proposed | Status |
|---|---|---|---|
| Public CDT→USDC | blocked | open, **5 bp**, capacity = pocket (net public USDC inflow) | T22 ruled |
| Pocket reserved from carry draws and peg borrows | n/a | 100% recommended | open |
| Public USDC→CDT base fee | 1% (INT 30 bp) | 30 bp ruled 2026-09-11; **5 bp** proposed if the curve is dropped | open |
| Fee curve | `base + (5% − base)·u²`, lifetime `u` | **drop** | open (recommended) |
| LP floor | lifetime `S ≤ D` | live: `pocket ≤ pairedSideTotal` | open (N1) |
| USDC-depeg breaker | none | close public entry and cross-denomination exits while USDC < $0.99; recalls exempt | T25 ruled; needs 10.5 |
| Cross-denomination exits | free, no floor (R32) | swap for the non-proportional part | T26 ruled |
| USDC usage fee credit | stranded | split to assets, then tranche-weighted | T23 ruled; weighting open (10.3) |
| Liquidation premium | pays 0% | pay-as-bid, best execution, no cap; queues at `MAX_PREMIUM = 50` | T24 ruled |
| Daily mint quota | 10% of outstanding | `max(10%, 2M CDT/day)` | T21 ruled |
| Minimum debt | 20 CDT | 100 CDT | open (N3) |

---

## 11. Owner rulings, third round (2026-10-10), and a workflow gate for the H6 class

Where this section conflicts with sections 0–10, this section wins. Board tags T27–T30 and Q14.

### 11.1 Rulings

| Tag | Ruling (owner, 2026-10-10) | Notes |
|---|---|---|
| T27 | **Drop the fee curve. The public Transmuter fee is 5 bp in both directions.** | Supersedes the 2026-09-11 30 bp base, the `u²` curve and the 5% ceiling. The live LP floor (N1) stays as the capacity bound. Band `[0.9995, 1.0005]`. |
| T28 | **Usage fees (CDT and USDC) go to the RevenueDistributor, split across assets by debt.** The RevenueDistributor applies its own ratio split. The global senior tranche is paid as a senior: it is a collection of the existing seniors, not a new tranche. | Plumbing in 11.2. |
| T29 | **Liquidation fill order: queue tiers, lowest premium first, at any premium. The sell wall is always last.** | Supersedes the fill order in 10.4. Risk in 11.3. |
| T30 | **Carry draws and peg borrows may not take pocket USDC.** The pocket serves public exits only. | Applies to `drawForVault`, INT `drawCarryForVault` and `Cdp.increaseDebt(..., pegDebt=true)`. |

Minimum debt: the owner expects more than 100 CDT. See 11.4.

### 11.2 T28 plumbing

- **Per-asset debt is already tracked.** `supplyCaps[].debt_total` holds principal per asset
  (`Cdp.sol:267`, incremented at `:2020`, reduced on repay at `:2226`, `:2567`, `:2667`,
  `:2824`). The Transmuter needs a view of it to weight the fee.
- **The RevenueDistributor takes CDT only** (`IERC20 public immutable cdt`,
  `RevenueDistributor.sol:143`). Its entry point is `recordRevenue(asset, amount)`, gated to the
  Cdp and an owner allowlist (`:466-474`). So:
  1. the Transmuter must be added with `setRevenueSource` **before** renounce, or the gate
     freezes it out for life;
  2. the USDC fee needs a CDT form. Recommended: convert at par inside the Transmuter. The
     fee USDC stays in the pool and an equal amount of escrow-free CDT goes to the
     RevenueDistributor. LP value does not change; only composition shifts by the fee. The
     alternative is a USDC leg in the RevenueDistributor and every sink, which is much larger.
- **Global senior tranche.** `Transmuter.addRevenue` already shares each asset's senior revenue
  with the global senior tranche in the ratio `s : E`, the same ratio it uses for loss
  (`Transmuter.sol:2810-2826`). Routing fees through the RevenueDistributor pays it exactly as
  T28 says, with no new rule.
- **Consequence to confirm.** The RevenueDistributor split includes Disco (20%). Today the CDT
  swap fee goes 100% to the tranches (`distributeSwapFees`, `Transmuter.sol:2684-2694`). Under
  T28 swap fees pay Disco 20%, juniors 64% and seniors 16%. Assumed intended.
- `distributeSwapFees` and `undistributedFees` become dead once both fees route this way.
  Remove them in the same change, or the scan in 11.5 flags them.

### 11.3 T29: one risk to note

With no cap and the sell wall last, a thin queue lets one high bidder take a whole liquidation
at up to `MAX_PREMIUM = 50`%. Competition between bidders is the only bound. At a 96% cap any
fill above ≈ 4.2% books the difference as bad debt into the waterfall. The owner has accepted
"liquidate at any price"; this note records the mechanism, not a proposal to change it.

### 11.4 Minimum debt

| Source | Value |
|---|---|
| Board gas audit: keeper break-even at 96% LTV, ≈ 760k liquidation gas, ETH $3,600 (board L13146) | $98 at 1.5 gwei, $3,300 at 50 gwei (≈ $66 per gwei) |
| Liquity v1 and v2 minimum debt (section 4.2) | 2,000 |
| LE liquidation chunk floor (`DeployFullSystem.s.sol:486`) | 2,000 CDT, gas-indexed upward |

**Proposed: 2,000 CDT.** It matches the engine's chunk floor and Liquity. At 96% LTV it keeps a
liquidation profitable up to ≈ 30 gwei at ETH $3,600, or ≈ 45 gwei at today's $2,487. To cover
a 50 gwei crash day at 96%, the value would be ≈ 3,300. Owner decision: 2,000 or 3,300. Users
below that size belong in the lite-bucket CDP.

### 11.5 The workflow gate: catch the H6 class before a mechanism lands (task Q14)

**What escaped, and why the suite missed it.** H6 passed every conservation check. Collateral
in equalled collateral out, and CDT burned equalled debt repaid. No test asked the question the
mechanism exists for: does a bidder who asks a higher premium get more? This session found a
second hole of the same shape: USDC fees accumulate in `pendingPairedRevenue` and nothing ever
reads it. Both are **write-only state**. A value is set by state-changing code, but no
state-changing code reads it, so it cannot change who gets paid.

**Proposed gate, in three parts.**

1. **Payoff table before code.** A mechanism's design memo states, for each actor, what they
   pay and receive as a function of what they choose. This is the same row-before-handler
   discipline as `CAPITAL_LOSS_SURFACE` (change-control N2).
2. **One balance-delta test per payoff row, plus a sensitivity test per choice.** For every
   input an actor chooses (premium, declared rate, fee, amount), change the input and assert
   that the payoff moves in the stated direction by the stated amount. A choice that moves no
   payoff fails the test. One such test would have caught H6 in July: bid at 1% and at 20%,
   then compare collateral per CDT.
3. **Mechanical class detector in CI.** A write-only-state scan over `contracts/`, with a
   register of justified exceptions (analytics counters, telemetry, getters read by other
   contracts, event-only intents). An unregistered new hit fails the PR. This is the same
   pattern as `scripts/unguarded-mutators.json` and the selector-conformance waivers.

Proposed as a new change-control non-negotiable, wired into the §7 pre-merge checklist and the
`evm-defi-audit` debug finds. Its number is assigned when it lands: board L4152 already reserves
N15 for a pending N14 renumbering.

**Prototype evidence** (`docs/research/write_only_state_scan.py`, a regex heuristic; the CI
version should read the solc AST with forge `ast = true`):

| Ref | Candidates | Known holes caught | Notes |
|---|---|---|---|
| `origin/master` | 96 (`write_only_state_scan.master.txt`) | **both**: `LiqQueue.liqPremium` (`LiqQueue.sol:306`) and `Transmuter.pendingPairedRevenue` (`Transmuter.sol:521`) | The value-bearing hits in core organs were triaged by hand: `RevenueDistributor.seniorHaircutHeld` and `LtvDisco.excessYieldOf` are analytics counters beside a real consumer (`LtvDisco.sol:1416` `revenuePoolOf`). `DiscoCapVoting.appliedCap` is telemetry beside `cdp.setVotedSupplyCap` (`DiscoCapVoting.sol:236-237`). No third hole found. |
| INT `ef15d946` | 166 (`write_only_state_scan.int.txt`), 82 names new vs master | not applicable | The new names cluster in the new ledgers that record value **owed**: `PairedRevenueCreditLedger.totalOutstandingNative` and `outstandingByOrigin`, `PendingUserYieldLedger.pendingNative` and `maturedUnclaimedNative`, `LenderYieldAllocationLedger.totalJuniorDue`. These have no payout consumer yet. Not triaged; each needs a consumer or a register reason **before INT merges**. |

Precision on master: 2 real holes in 96 hits. So the gate is only usable with the register. The
first run produces the register, and from then on CI fails only on a new, unregistered hit. The
heuristic misses a choice that is read but has no effect on payout (a premium read only for
ordering, for example). Part 2 covers that case, and it is the more general guard.

### 11.6 Updated value sheet (supersedes 10.7)

| Value | Current (master) | Ruled / proposed | Status |
|---|---|---|---|
| Public CDT→USDC | blocked | open, 5 bp, capacity = pocket | T22, T27 ruled |
| Public USDC→CDT fee | 1% + `u²` curve (INT 30 bp) | flat 5 bp, no curve | T27 ruled |
| LP floor | lifetime `S ≤ D` | live `pocket ≤ pairedSideTotal` | recommended with T27 |
| Pocket use | n/a | public exits only; carry draws and peg borrows barred | T30 ruled |
| USDC-depeg breaker | none | public entry and cross-denomination exits close below $0.99; recalls exempt | T25 ruled; needs 10.5 |
| Cross-denomination exits | free (R32) | swap for the non-proportional part | T26 ruled |
| Usage fees (CDT + USDC) | CDT pro rata to stake; USDC stranded | to the RevenueDistributor, by per-asset debt, then its ratio split | T28 ruled |
| Liquidation premium | pays 0% | pay-as-bid; queue lowest first at any premium; sell wall last; queues at `MAX_PREMIUM = 50` | T24, T29 ruled |
| Daily mint quota | 10% of outstanding | `max(10%, 2M CDT/day)` | T21 ruled |
| Minimum debt | 20 CDT | 2,000 (or 3,300) | open |
| H6-class gate | none | payoff table + sensitivity tests + write-only scan with register (new N rule) | Q14 |

---

## 12. Owner rulings, fourth round (2026-10-10)

Where this section conflicts with sections 0–11, this section wins. Board tags T32–T33 (T31 was taken by another session).

### 12.1 Rulings and confirmations

| Tag | Ruling (owner, 2026-10-10) |
|---|---|
| T32 | **Minimum debt is 2,000 CDT.** Gas optimisations are under way so that it can be lowered later. |
| T28 (confirmed) | Disco's 20% of usage fees is intended. |
| T33 | **A usage fee stays in the token it was charged in.** The CDT fee goes through the RevenueDistributor as CDT. The USDC fee goes through it as USDC. No par conversion (this withdraws the conversion proposed in 11.2). |
| T29 (owner reasoning) | A high-premium bidder either takes the liquidation or the liquidation is skipped and becomes bad debt. Taking it cannot be worse. |

### 12.2 T33: where USDC revenue goes today

The owner's understanding is that carry vaults pay in USDC. The code splits two ways:

| Flow | Master | INT |
|---|---|---|
| Carry yield payment (`CuratorVault.settleProtocolPayment`) | converts USDC→CDT through the **public** swap and pays CDT (`CuratorVault.sol:955`) | the same: public `transmute(false, ...)` then CDT to the RevenueDistributor (INT `CuratorVault.sol:1015-1033`) |
| φ proceeds | n/a | paid in USDC: `RevenueDistributor.recordPairedRevenue` sends **100%** to the Transmuter's `unallocatedPairedRevenue` (INT `RevenueDistributor.sol:518-546`, INT `Transmuter.sol:3020-3031`) |

So no USDC path through the ratio split exists on either ref:

- INT's `recordPairedRevenue` deliberately bypasses the split: no founder skim, no Disco, no
  tranche or reserve legs. It does no per-asset weighting.
- `unallocatedPairedRevenue` is only held back from exit payouts (INT `Transmuter.sol:4185-4197`).
  Nothing allocates it to a tranche. It is the same shape as master's `pendingPairedRevenue`, on a
  branch the owner notes is not finished.

**Proposed: one USDC revenue path for carry USDC and the USDC usage fee.**

1. The RevenueDistributor gets a USDC split. Weight across assets by debt (`supplyCaps[].debt_total`).
   Then apply the same ratios as the CDT split (founder 1% skim, Disco 20 / junior 64 / senior 16 /
   reserve 0).
2. **Tranche legs:** pay the USDC into the Transmuter and credit tranche value at par. This works
   because a stake is a denomination-blind value claim (`Transmuter.sol:1876-1878`). The senior leg
   shares with the global senior tranche by the existing `s : E` rule (`Transmuter.sol:2810-2826`).
3. **Disco leg:** Disco pays depositors from a CDT pool (`revenuePoolOf`, `LtvDisco.sol:1416`).
   Either Disco gets a USDC claim pot, or its 20% leg alone converts to CDT. **Owner decision.**
4. Carry yield payment (`settleProtocolPayment`) then pays USDC down this path. It stops using the
   public swap, which also closes one of the five fee-and-breaker call sites in 10.5.
5. INT's `recordPairedRevenue` and `unallocatedPairedRevenue` become this path, or are retired.

### 12.3 T29: the alternative to a high bid is the sell wall, not a skip

This is recorded as ruled. One point, made once. Under T29 the engine fills the queue first and
then sells the remainder on the sell wall (`LiquidationEngine` Step 4, then Step 5). So the choice
for a slice is "high-premium bid" or "sell wall", not "bid" or "skip".

Example: $10,000 of collateral, sell-wall cost 1%, a lone bid at 50%.

- The bid loses $5,000 of collateral value.
- The sell wall loses $100.
- At a 96% cap the position holds $400 above its debt ($9,600 debt), so the bid creates about
  $4,600 of bad debt where the sell wall creates none.

"Taking it cannot be worse" holds only when the sell wall cannot clear the slice: no route (R24),
or a cost above the bid. The guard from 10.4 does not reorder anything: skip a queue tier only for
a slice the sell wall can clear more cheaply. The sell wall still runs last. Offered as an option,
not a recommendation to override T29.

### 12.4 INT write-only candidates

The owner notes that INT is not finished, so holes are expected there. The 82 INT-only
candidates (11.5) are a triage list for when the branch completes. They are not findings now.
