# Membrane state machine — membrane-solidity + membrane-app

The canonical editable model is maintained in `triccs/membrane-board/state-machines/`.
Follow the [shared maintenance procedure](https://github.com/triccs/membrane-board/blob/main/state-machines/README.md).
Code-repo copies are CI mirrors.

Pinned: membrane-solidity `16e12329`, R40 items re-done at `82d6ba69` (the only `contracts/` change since), membrane-app (`The-Membrane/membrane-app`) `27753ea1` — 2026-10-16.

Source of truth: [`machines.json`](machines.json). Everything below the
"generated" marker is rendered from it by `python3 state-machines/machine.py render`
from the membrane-board checkout. Edit `state-machines/machines.json` here, not a CI mirror or the tables.

## How this was asked for (deepen-prompt, applied 2026-10-16)

Original prompt: *"Create a state machine for all of membrane-solidity and
membrane-app. Part of that state machine should be assumed states as much as
current states since we are in dev."*

```text
Deepen (field: protocol systems architecture — formal state modeling of an EVM DeFi protocol and its dApp)
1. Professional moves:
   - One machine per entity lifecycle (Position, Liquidation, Transmuter, peg regime, oracle route,
     config change, deployment, app transaction ...), composed through cross-machine guards.
     One global graph explodes and hides the guards.
   - Every transition carries trigger (external function or user action), actor (role), guard
     (the revert/modifier) and effect. Every machine lists its forbidden transitions, tied to the
     InvariantId / revert that enforces them, or flagged "not enforced in code".
   - Every state and transition is tagged CURRENT (in code at the pinned commit, cited path#symbol)
     or ASSUMED (dev plan, cited to its basis: board tag, design doc, TODO, app expectation).
     Assumed items get the same detail as current ones.
   - Map the app <-> contract seam both ways: app states with no contract backing, and contract
     states the app never shows.
2. Rawest material: contracts/**/*.sol, script/Deploy*.s.sol, contracts/invariants/Invariants.sol;
   membrane-app hooks/, services/, contracts/abis, Tx components, middleware.ts, TODO.md;
   board entries by tag (triccs/membrane-board); git log of both repos.
   (not: .claude/skills/*, specs/verbose/*, SPEC_MAP.md, READMEs, architecture summaries)
3. Methods and tools: grep/regex extraction of every external/public mutating function (forge is not
   installed in this environment); parallel per-domain extraction lanes; one JSON registry as the
   single source; Mermaid stateDiagram-v2 rendered from it (assumed states dashed); a stdlib checker.
4. External check: the source code, via scripts/state-machine.py check. It fails when a CURRENT
   trigger does not exist as an external/public mutating function, when a ref does not resolve,
   when a transition names an undeclared state, or when this doc drifts from the registry. It warns
   (fails with --strict) when an ASSUMED trigger has landed in code, or when an in-scope mutating
   function is neither modeled nor explicitly excluded.
Rewritten prompt: "Build the state machine of membrane-solidity and membrane-app as per-entity
machines. Start from the Solidity source, deploy scripts and invariant IDs, the app's hooks/ABIs/
transaction components, and the board — not from skills or spec summaries. For each machine give
states and transitions with trigger, actor, guard and effect, plus forbidden transitions tied to
their enforcement. Tag every item CURRENT (cited path#symbol at a pinned commit) or ASSUMED (cited
to its basis), with equal weight. Map the app-contract seam and list the gaps both ways. Keep it in
one JSON registry, render Mermaid from it, and ship a checker that lets the code, not the author,
say whether it is right."
```

## How to use it

Run these commands from the **membrane-board** checkout. Supply the source checkout
that the model should describe. Add `--app` when app references must be checked.

```bash
python3 state-machines/machine.py list
python3 state-machines/machine.py get position
python3 state-machines/machine.py check --solidity ../membrane-solidity
python3 state-machines/machine.py check --solidity ../membrane-solidity --app ../membrane-app
python3 state-machines/machine.py check --solidity ../membrane-solidity --strict
python3 state-machines/machine.py render
```

Edit the canonical `state-machines/machines.json`. Follow [README.md](https://github.com/triccs/membrane-board/blob/main/state-machines/README.md)
to compare and export its CI mirror. The code repository's `scripts/state-machine.py check`
validates that mirror inside its own checkout. It does not maintain the shared model.

When an ASSUMED trigger lands in code, `check` says "promote to CURRENT". Change
its `status`, replace `basis` with a `ref`, and render. A planned change to a
function that already exists (a new guard, a new fee) is an ASSUMED transition
with `"modifies": true`: the checker then requires the function to exist and
does not ask for promotion. Delete the item when the change lands. When a design is
retired, remove its ASSUMED items from the active model and preserve the decision
and retry conditions in linked knowledge and a tagged board entry.

## How far to trust it (measured 2026-10-16)

The checker proves that every cited function and symbol EXISTS. It cannot prove
that a guard or effect is described correctly. To measure that, an independent
agent audited a seeded random sample (`random.Random(20261016)`, 20 CURRENT
items incl. 3 forbidden lines, 10 ASSUMED) against source and the board:

| | Correct | Imprecise (one field) | Wrong |
|---|---|---|---|
| CURRENT | 14 | 5 | 1 |
| ASSUMED | 5 | 5 | 0 |

All 11 sampled defects are fixed. Expect roughly the same rate in the unsampled
remainder, concentrated in these patterns:

- **Guards stop at the entry function.** Reverts in the organ it calls are
  often missing (e.g. a vault-side `onlyAllocator`). Read the callee before
  relying on a guard cell.
- **Lifecycle order inside a machine was sometimes asserted, not traced.** The
  one wrong item put engine wiring before queue listing in `collateral-asset`;
  every real path does the reverse. Check the deploy script order.
- **A forbidden line cites one revert.** The real bound can sit elsewhere (a
  loop condition), or a governance escape exists by design.
- **`modifies` names the external entry point.** The planned edit can live in
  the organ that the entry point calls.
- **Some ASSUMED bases are thin.** A doc section that only touches the topic,
  or an inference from an existing function. These say "inferred" where known.

Structural limits: three machines flatten orthogonal dimensions into one state
set. `collateral-asset` has registration × wiring × LTV glide × freeze.
`position` has health × freeze. `oracle-route` has configuration mode × feed
health × median status. Read them as parallel regions, not one path. Actors and effects held up in
the sample (0 actor errors).

**Legend.** Dashed italic state = ASSUMED. Edge label suffix `(assumed)` =
ASSUMED transition. `[*]` = outside the system (not created / destroyed).
Trigger `Contract.fn` = external entry point on that contract. Other triggers
(`time`, `price-move`, `deploy-script`, `user:` …) are not code-checkable.

<!-- BEGIN GENERATED: scripts/state-machine.py render -->
## Index

### [Positions, liquidation, bad debt, redemption, collateral](core-cdp.md)

| Machine | Repo | States (CURRENT / ASSUMED) | Transitions (CURRENT / ASSUMED) |
|---|---|---|---|
| [Position (CDP)](core-cdp.md#position-cdp) | solidity | 12 / 1 | 29 / 2 |
| [Rate segment (interest accrual)](core-cdp.md#rate-segment-interest-accrual) | solidity | 6 / 2 | 13 / 2 |
| [Position collateral freeze verdict](core-cdp.md#position-collateral-freeze-verdict) | solidity | 3 / 0 | 7 / 0 |
| [Liquidation episode](core-cdp.md#liquidation-episode) | solidity | 10 / 0 | 18 / 9 |
| [Bad-debt event (waterfall)](core-cdp.md#bad-debt-event-waterfall) | solidity | 11 / 0 | 16 / 2 |
| [Auction: MBRN bad-debt sale allocation](core-cdp.md#auction-mbrn-bad-debt-sale-allocation) | solidity | 4 / 0 | 9 / 1 |
| [Auction: fee-asset auction](core-cdp.md#auction-fee-asset-auction) | solidity | 2 / 0 | 4 / 0 |
| [Auction: frozen-collateral (blacklist) auction](core-cdp.md#auction-frozen-collateral-blacklist-auction) | solidity | 3 / 0 | 7 / 2 |
| [LiqQueue escrowed bid](core-cdp.md#liqqueue-escrowed-bid) | solidity | 6 / 0 | 10 / 2 |
| [LQ shared-principal leg (HP-50 VIRT/PHY)](core-cdp.md#lq-shared-principal-leg-hp-50-virtphy) | solidity | 5 / 0 | 12 / 0 |
| [Redemption request / seniority claim](core-cdp.md#redemption-request--seniority-claim) | solidity | 5 / 3 | 8 / 5 |
| [Collateral asset listing + LTV glide](core-cdp.md#collateral-asset-listing--ltv-glide) | solidity | 13 / 3 | 17 / 6 |
| [Position custody clone](core-cdp.md#position-custody-clone) | solidity | 4 / 1 | 10 / 2 |
| [Position deployment-venue pointer](core-cdp.md#position-deployment-venue-pointer) | solidity | 4 / 2 | 6 / 3 |
| [Debt basket borrow gate](core-cdp.md#debt-basket-borrow-gate) | solidity | 4 / 0 | 4 / 1 |
| [CdpRouter operator relationship](core-cdp.md#cdprouter-operator-relationship) | solidity | 2 / 0 | 5 / 2 |

### [Peg, Transmuter, tranches, LTV Disco, oracle, revenue](peg-capital.md)

| Machine | Repo | States (CURRENT / ASSUMED) | Transitions (CURRENT / ASSUMED) |
|---|---|---|---|
| [Protocol peg regime](peg-capital.md#protocol-peg-regime) | solidity | 8 / 2 | 9 / 2 |
| [CapController activation (CDT-side LP cap)](peg-capital.md#capcontroller-activation-cdt-side-lp-cap) | solidity | 7 / 1 | 10 / 2 |
| [Transmuter swap (CDT<->paired, tranche capital as inventory)](peg-capital.md#transmuter-swap-cdt-paired-tranche-capital-as-inventory) | solidity | 10 / 6 | 17 / 8 |
| [Transmuter switching intent](peg-capital.md#transmuter-switching-intent) | solidity | 5 / 1 | 8 / 1 |
| [Transmuter tranche position](peg-capital.md#transmuter-tranche-position) | solidity | 10 / 0 | 29 / 2 |
| [Senior haircut claim epoch](peg-capital.md#senior-haircut-claim-epoch) | solidity | 5 / 0 | 8 / 0 |
| [TrancheVault position](peg-capital.md#tranchevault-position) | solidity | 8 / 1 | 14 / 1 |
| [LtvDisco backing deposit](peg-capital.md#ltvdisco-backing-deposit) | solidity | 8 / 1 | 22 / 5 |
| [LtvDisco auction freeze](peg-capital.md#ltvdisco-auction-freeze) | solidity | 4 / 0 | 7 / 1 |
| [LtvDisco asset bootstrap and queue](peg-capital.md#ltvdisco-asset-bootstrap-and-queue) | solidity | 5 / 0 | 4 / 0 |
| [LtvDisco lower-LTV move intent](peg-capital.md#ltvdisco-lower-ltv-move-intent) | solidity | 4 / 0 | 6 / 0 |
| [LtvDisco oracle route voting](peg-capital.md#ltvdisco-oracle-route-voting) | solidity | 7 / 1 | 12 / 2 |
| [LtvDisco quote-asset switch window](peg-capital.md#ltvdisco-quote-asset-switch-window) | solidity | 3 / 0 | 6 / 0 |
| [Oracle feed and route health](peg-capital.md#oracle-feed-and-route-health) | solidity | 14 / 2 | 24 / 4 |
| [Oracle adapter anchor (4626 / expiry series / Chainlink)](peg-capital.md#oracle-adapter-anchor-4626--expiry-series--chainlink) | solidity | 8 / 0 | 12 / 0 |
| [Oracle template factory registration](peg-capital.md#oracle-template-factory-registration) | solidity | 4 / 1 | 4 / 1 |
| [TWAL liquidity buffer](peg-capital.md#twal-liquidity-buffer) | solidity | 4 / 0 | 5 / 0 |
| [Volatility tracker window](peg-capital.md#volatility-tracker-window) | solidity | 5 / 0 | 6 / 0 |
| [Revenue distribution epoch](peg-capital.md#revenue-distribution-epoch) | solidity | 6 / 1 | 16 / 4 |
| [Founder revenue skim and vault](peg-capital.md#founder-revenue-skim-and-vault) | solidity | 4 / 0 | 4 / 0 |
| [Uniswap V3 sell wall](peg-capital.md#uniswap-v3-sell-wall) | solidity | 3 / 0 | 6 / 0 |
| [DiscoVault backing book](peg-capital.md#discovault-backing-book) | solidity | 7 / 0 | 15 / 0 |
| [Disco-voted supply cap](peg-capital.md#disco-voted-supply-cap) | solidity | 5 / 0 | 8 / 0 |
| [System timed discount window](peg-capital.md#system-timed-discount-window) | solidity | 4 / 0 | 6 / 0 |

### [Deployment, admin, governance, vaults, curators, incentives](system-gov.md)

| Machine | Repo | States (CURRENT / ASSUMED) | Transitions (CURRENT / ASSUMED) |
|---|---|---|---|
| [System deployment lifecycle](system-gov.md#system-deployment-lifecycle) | solidity | 8 / 9 | 7 / 9 |
| [Organ owner / governance / init](system-gov.md#organ-owner--governance--init) | solidity | 6 / 0 | 14 / 0 |
| [Timelocked config change](system-gov.md#timelocked-config-change) | solidity | 5 / 3 | 9 / 4 |
| [SET-ONCE cross-organ sink](system-gov.md#set-once-cross-organ-sink) | solidity | 2 / 0 | 7 / 0 |
| [Governance proposal](system-gov.md#governance-proposal) | solidity | 9 / 5 | 23 / 5 |
| [Staking deposit](system-gov.md#staking-deposit) | solidity | 6 / 0 | 12 / 3 |
| [Vesting allocation (legacy)](system-gov.md#vesting-allocation-legacy) | solidity | 6 / 0 | 10 / 0 |
| [Vesting transmutation schedule](system-gov.md#vesting-transmutation-schedule) | solidity | 4 / 0 | 4 / 0 |
| [Founder proportional vest](system-gov.md#founder-proportional-vest) | solidity | 5 / 0 | 9 / 0 |
| [Acquisition window (organ not deployed)](system-gov.md#acquisition-window-organ-not-deployed) | solidity | 5 / 0 | 6 / 0 |
| [Acquisition deposit (organ not deployed)](system-gov.md#acquisition-deposit-organ-not-deployed) | solidity | 3 / 0 | 8 / 0 |
| [Points emissions epoch weight](system-gov.md#points-emissions-epoch-weight) | solidity | 6 / 3 | 11 / 3 |
| [Borrower volatility window](system-gov.md#borrower-volatility-window) | solidity | 2 / 0 | 4 / 0 |
| [Sacrifice tithe ledger](system-gov.md#sacrifice-tithe-ledger) | solidity | 5 / 0 | 10 / 0 |
| [Curator vault registration](system-gov.md#curator-vault-registration) | solidity | 6 / 5 | 15 / 10 |
| [Curator vault instance](system-gov.md#curator-vault-instance) | solidity | 7 / 5 | 19 / 7 |
| [Curator vault venue cap](system-gov.md#curator-vault-venue-cap) | solidity | 5 / 1 | 9 / 2 |
| [Curator allocator position](system-gov.md#curator-allocator-position) | solidity | 2 / 1 | 9 / 2 |
| [Carry pending user yield lot](system-gov.md#carry-pending-user-yield-lot) | solidity | 0 / 2 | 0 / 2 |
| [DeploymentVault instance](system-gov.md#deploymentvault-instance) | solidity | 5 / 0 | 19 / 0 |
| [DeploymentVault upgrade delay](system-gov.md#deploymentvault-upgrade-delay) | solidity | 4 / 0 | 8 / 0 |
| [sUSDe cooldown](system-gov.md#susde-cooldown) | solidity | 2 / 0 | 4 / 0 |
| [DeploymentVaultFactory allowlists](system-gov.md#deploymentvaultfactory-allowlists) | solidity | 6 / 0 | 6 / 0 |
| [LqBidderVault (rule vault)](system-gov.md#lqbiddervault-rule-vault) | solidity | 6 / 0 | 14 / 0 |
| [RotationStrategist](system-gov.md#rotationstrategist) | solidity | 2 / 0 | 4 / 0 |
| [Q-Racing mint voucher](system-gov.md#q-racing-mint-voucher) | solidity | 6 / 0 | 8 / 0 |
| [Dormant internal scheduled-work binding](system-gov.md#dormant-internal-scheduled-work-binding) | solidity | 0 / 8 | 0 / 14 |
| [Historical-owner bridge recovery notice clock](system-gov.md#historical-owner-bridge-recovery-notice-clock) | solidity | 0 / 4 | 0 / 6 |
| [Bridge historical owner index and immutable lot prefixes](system-gov.md#bridge-historical-owner-index-and-immutable-lot-prefixes) | solidity | 0 / 3 | 0 / 6 |
| [Inactive bridge funding reconciliation allocation facts](system-gov.md#inactive-bridge-funding-reconciliation-allocation-facts) | solidity | 0 / 4 | 0 / 6 |

### [membrane-app (frontend)](app.md)

| Machine | Repo | States (CURRENT / ASSUMED) | Transitions (CURRENT / ASSUMED) |
|---|---|---|---|
| [App route & chain guard](app.md#app-route--chain-guard) | app | 9 / 0 | 9 / 0 |
| [App session: EVM target & RPC health](app.md#app-session-evm-target--rpc-health) | app | 5 / 2 | 3 / 2 |
| [App wallet connection & demo mode](app.md#app-wallet-connection--demo-mode) | app | 5 / 0 | 9 / 0 |
| [App EVM transaction lifecycle](app.md#app-evm-transaction-lifecycle) | app | 13 / 1 | 22 / 1 |
| [App fixture confirm-sheet (mock execution)](app.md#app-fixture-confirm-sheet-mock-execution) | app | 4 / 0 | 4 / 0 |
| [App borrow / mint (CDP position)](app.md#app-borrow--mint-cdp-position) | app | 6 / 1 | 13 / 2 |
| [App position health display](app.md#app-position-health-display) | app | 6 / 2 | 7 / 2 |
| [App liquidation bids & keeper](app.md#app-liquidation-bids--keeper) | app | 8 / 1 | 9 / 2 |
| [App LTV Disco deposit](app.md#app-ltv-disco-deposit) | app | 5 / 2 | 4 / 6 |
| [App earn / tranche seat / transmuter](app.md#app-earn--tranche-seat--transmuter) | app | 4 / 3 | 5 / 5 |
| [App carry (deployed debt)](app.md#app-carry-deployed-debt) | app | 1 / 2 | 1 / 2 |
| [App defend (curator / rule vault design)](app.md#app-defend-curator--rule-vault-design) | app | 1 / 1 | 2 / 1 |
| [App MBRN staking](app.md#app-mbrn-staking) | app | 5 / 1 | 8 / 2 |
| [App governance proposals](app.md#app-governance-proposals) | app | 5 / 1 | 6 / 1 |
| [App points & sacrifice](app.md#app-points--sacrifice) | app | 4 / 3 | 2 / 3 |
| [App acquisition (Lend / transmuter page)](app.md#app-acquisition-lend--transmuter-page) | app | 4 / 0 | 3 / 0 |
| [App lockdrop / vesting](app.md#app-lockdrop--vesting) | app | 3 / 0 | 3 / 0 |
| [App nav claim-all aggregator](app.md#app-nav-claim-all-aggregator) | app | 3 / 0 | 3 / 0 |
| [App allowance, permit & operator consent](app.md#app-allowance-permit--operator-consent) | app | 6 / 0 | 5 / 1 |
| [Position measured cost and income tracker](app.md#position-measured-cost-and-income-tracker) | app | 0 / 7 | 0 / 11 |

## Composition between domains

Edge label = number of cross-machine guards. Each domain page draws its machine-level graph.

```mermaid
flowchart LR
    m_core_cdp["Positions, liquidation, bad debt, redemption, collateral"]
    m_peg_capital["Peg, Transmuter, tranches, LTV Disco, oracle, revenue"]
    m_system_gov["Deployment, admin, governance, vaults, curators, incentives"]
    m_app["membrane-app (frontend)"]
    m_app -->|19| m_core_cdp
    m_app -->|7| m_peg_capital
    m_app -->|12| m_system_gov
    m_core_cdp -->|33| m_core_cdp
    m_core_cdp -->|12| m_peg_capital
    m_core_cdp -->|3| m_system_gov
    m_peg_capital -->|24| m_core_cdp
    m_peg_capital -->|29| m_peg_capital
    m_peg_capital -->|3| m_system_gov
    m_system_gov -->|1| m_app
    m_system_gov -->|11| m_core_cdp
    m_system_gov -->|12| m_peg_capital
    m_system_gov -->|34| m_system_gov
```

## Owner conflicts (modeled as neither side)

| Topic | Side A | Side B | Affects |
|---|---|---|---|
| phi definition | board:T9/T13 (2026-09-06): phi is a >=50bp linear swap fee | board:[653]/[559] (2026-09-11): one-time 0.05% charge on tracked AUM from the paired bond; routes to the Transmuter (T17) | curator-registration, curator-vault, revenue, transmuter |
| Failed-venue exclusion window | board:T6/T10 (2026-09-06): static 14-day exclusion after a failure | board:[605]/[627]/[559] (2026-09-09/10): failed venue keyed by inner venue address, skipped 12h | curator-registration, curator-vault, redemption |
| Peg: Transmuter always 1:1 vs market-aware quote | board:[227] R1 (2026-09-28, branch claude/cool-knuth-pwllme): Transmuter always 1:1, the peg does not float | board:[570] (2026-09-11): market-aware quote with 1% deadband after the CapController latch and a live safe CDT route | app-earn, cap-controller, peg-regime, transmuter |
| Disco revenue share | code/deploy and board:T28: Disco gets 20% of revenue | board:D16 (OPEN): about 16% | revenue |

## App ↔ contract seam

| App call site | Contract | Status | Note |
|---|---|---|---|
| app:components/NeutronMint/hooks/useDepositTransaction.ts#useDepositTransaction | `Cdp.deposit` | WIRED-EVM | mounted /mint DepositModal; also orphan useMint, NeutronMint Home hooks |
| app:components/NeutronMint/hooks/useBorrowTransaction.ts#useBorrowTransaction | `Cdp.increaseDebt` | WIRED-EVM | mounted; 3-arg CDT variable works; USDC/fixed call removed 5-arg DebtSplit overload (stale ABI) -> sim revert |
| app:components/NeutronMint/hooks/useRepayTransaction.ts#useRepayTransaction | `Cdp.repay` | WIRED-EVM | mounted /mint RepayModal; CDT only |
| app:components/Mint/hooks/useMint.ts#useMint | `Cdp.withdraw` | WIRED-EVM | ORPHAN: components/Mint not rendered; no mounted withdraw |
| app:components/Home/hooks/useCloseCDP.ts#useCloseCDP | `Cdp.closePosition` | WIRED-EVM | ORPHAN: NeuroGuard tree not mounted; also useNeuroClose |
| app:hooks/usePositionOperator.ts#usePositionOperator | `Cdp.setPositionOperator` | WIRED-EVM | ORPHAN consumer (useMint) |
| app:services/chain/router.ts#buildDepositAndBorrow | `CdpRouter.depositAndBorrow` | WIRED-EVM | ORPHAN via useMint; router address from missing DeployLocalRouter.s.sol |
| app:services/chain/router.ts#buildRepayAndWithdraw | `CdpRouter.repayAndWithdraw` | WIRED-EVM | ORPHAN via useMint |
| app:components/NeutronMint/hooks/useDepositTransaction.ts#useDepositTransaction | `Cdp.setAffiliate` | PLANNED | TODO(evm-migration): affiliate tagging dropped |
| app:components/Borrow/Borrow.tsx#handleBorrow | `CdpRouter.depositAndBorrow` | MOCK | /borrow fixture 'Sign & mint' |
| app:components/Position/PositionHeader.tsx#PositionHeader | `Cdp.repay` | MOCK | /position 'Repay from wallet' fixture |
| app:components/Position/PositionHeader.tsx#PositionHeader | `Cdp.deposit` | MOCK | /position 'Add collateral' fixture |
| app:components/Position/PositionHeader.tsx#PositionHeader | `Cdp.withdraw` | MOCK | /position 'Withdraw collateral' fixture |
| app:components/Bid/hooks/useBid.ts#useBid | `LiqQueue.submitBid` | WIRED-EVM | mounted /liquidate; premium capped by Cosmos max_premium field (fallback 10) |
| app:components/Bid/hooks/useUpdateBid.ts#useUpdateBid | `LiqQueue.retractBid` | WIRED-EVM | mounted |
| app:components/Bid/hooks/useClaimLiquidation.ts#useClaimLiquidation | `LiqQueue.claimLiquidations` | WIRED-EVM | mounted; also Nav claim-all; bid ids from BidSubmitted logs |
| app:components/Nav/hooks/useLiquidations.ts#useProtocolLiquidations | `LiquidationEngine.liquidate` | PLANNED | msgs [] until an indexer feeds candidates (TODO in hook; app TODO.md liq bot) |
| app:components/Earn/hooks/useEarn.ts#useEarn | `Transmuter.enterVault` | WIRED-EVM | ORPHAN; trancheAmounts not scaled by pairedScale |
| app:components/Earn/hooks/useEarn.ts#useEarn | `Transmuter.exitVault` | WIRED-EVM | ORPHAN; VT amount taken 1:1 from underlying |
| app:components/Earn/hooks/useUSDCVaultCrankAPR.ts#useUSDCVaultCrankAPR | `Transmuter.addToRateHistory` | WIRED-EVM | ORPHAN keeper crank |
| app:components/Earn/hooks/useUSDCVaultCrankAPR.ts#useUSDCVaultCrankAPR | `Transmuter.updateVolumeWindow` | WIRED-EVM | ORPHAN keeper crank |
| app:components/EarnPage/utils.ts#buildStakeRequest | `Transmuter.enterVault` | MOCK | /earn seat stake fixture |
| app:components/EarnPage/Hero.tsx#sacrificeRatio | `Transmuter.transmute` | PLANNED | no Transmuter swap UI; board:T22 opens public CDT->USDC at 5bp |
| app:components/Stake/hooks/useStake.ts#useStakeing | `Staking.stake` | WIRED-EVM | mounted /stake; Staking KNOWN-BY-DESIGN unused |
| app:components/Stake/hooks/useStake.ts#useStakeing | `Staking.unstake` | WIRED-EVM | mounted; contract unbonds all non-perpetual deposits regardless of amount; also useUnstake |
| app:components/Stake/hooks/useRestake.ts#useRestake | `Staking.restake` | WIRED-EVM | ORPHAN: no consumer |
| app:components/Stake/hooks/useStakingClaim.ts#useStakingClaim | `Staking.claimRewards` | WIRED-EVM | mounted + Nav claim-all; pays nothing (STAKING-REWARDS-PAYOUT-GAP) |
| app:components/Stake/hooks/useClaimUnstake.ts#useClaimUnstake | `Staking.withdrawMatured` | WIRED-EVM | mounted + Nav claim-all; maturity from hard-coded 4 days |
| app:components/Stake/hooks/useAuction.ts#useAuction | `Auction.swapForFee` | WIRED-EVM | ORPHAN: AuctionClaim commented out in Stake.tsx |
| app:components/Governance/hooks/useSubmitProposal.ts#useSubmitProposal | `Governance.submitProposal` | WIRED-EVM | mounted; voting power/total stake default 0 -> InsufficientTotalStake revert |
| app:components/Governance/hooks/useCastVote.ts#useCastVote | `Governance.castVote` | WIRED-EVM | mounted; VoteButton passes no votingPower -> msgs [] |
| app:components/Governance/hooks/useEndProposal.ts#useEndProposal | `Governance.endProposal` | WIRED-EVM | mounted; totalVotingPower never passed -> inert |
| app:components/Governance/hooks/useExecuteProposal.ts#useExecuteProposal | `Governance.executeProposal` | WIRED-EVM | mounted; proposal list read from dead Cosmos service |
| app:components/Governance/hooks/useRemoveProposal.ts#useRemoveProposal | `Governance.removeCompletedProposal` | WIRED-EVM | mounted; same list caveat |
| app:components/Lockdrop/hooks/useWithdrawUnlocked.ts#useWithdrawUnlocked | `Vesting.withdrawUnlocked` | WIRED-EVM | mounted /lockdrop (hidden while allocation null) + Nav claim-all |
| app:components/Nav/hooks/usePointsClaim.ts#useClaimPoints | `PointsSystem.redeem` | MISSING-IN-CONTRACT | redemption surface deleted; stale ABI; reads revert so CTA inert |
| app:components/Position/PointsCard.tsx#ClassRow | `PointsSystem.setSacrifice` | MOCK | /position PointsCard + /earn 'step 2 of 2'; app ABI lacks setSacrifice |
| app:components/Position/PointsCard.tsx#ClassRow | `PointsSystem.claim` | PLANNED | APP-INTEGRATION-NOTES §4 pendingReward/claim; app ABI lacks claim |
| app:components/Disco/hooks/useDiscoDeposit.ts#useDiscoDeposit | `LtvDisco.submitDeposit` | COSMWASM-ONLY | sends cosmwasm submit_deposit to address ''; app ABI arity stale |
| app:components/Disco/hooks/useDiscoMoveDeposit.ts#useDiscoMoveDeposit | `LtvDisco.moveDeposit` | COSMWASM-ONLY | cosmwasm move_deposit; inert |
| app:components/Disco/hooks/useDiscoUnstake.ts#useDiscoUnstake | `LtvDisco.requestUnstake` | COSMWASM-ONLY | cosmwasm request_unstake; inert |
| app:components/Disco/hooks/useDiscoUnstake.ts#useDiscoUnstake | `LtvDisco.completeUnstake` | COSMWASM-ONLY | cosmwasm complete_unstake; inert |
| app:components/Disco/hooks/useDiscoUnstake.ts#useDiscoUnstake | `LtvDisco.cancelUnstake` | COSMWASM-ONLY | cosmwasm cancel_unstake; inert |
| app:components/Disco/hooks/useDiscoClaim.ts#useDiscoClaim | `LtvDisco.claimRevenueForUser` | COSMWASM-ONLY | ORPHAN; cosmwasm points.claim_disco_revenue_and_give_points; display must use FrontendLens.previewClaimRevenue |
| app:components/acquisition/hooks/useAcquisitionDeposit.ts#useAcquisitionDeposit | `Acquisition.submitDeposit` | COSMWASM-ONLY | cosmwasm lock to address ''; organ retired from deploy, do not wire |
| app:components/acquisition/hooks/useAcquisitionWithdraw.ts#useAcquisitionWithdraw | `Acquisition.withdraw` | COSMWASM-ONLY | organ retired from deploy |
| app:components/acquisition/hooks/useAcquisitionClaim.ts#useAcquisitionClaim | `Acquisition.claim` | COSMWASM-ONLY | organ retired from deploy |
| app:components/Carry/Carry.tsx#Carry | `CuratorAllocator.allocate` | PLANNED | board:[610] allocate(positionId, curatorVault, amount); HEAD signature allocate(vault, amount); Carry code only on INT branch |

## Retired (deliberately not modeled as assumed)

- LqProfileRegistry tier-2 + its Quint module — board:[685]
- Liquidation D4 oracle price memo — board:B5
- Liquidation G4 (not merged) — board:G4
- Liquidation HP-45 — board:HP-45
- FORGIVEN state — board:T4
- canonicalCoverageVault as the interest-coverage gate (still at HEAD: DeploymentVaultFactory.canonicalCoverageVault, Cdp.registerDeploymentVenue STEP 4b) — board:[607]
- Borrower Cdp.registerDeploymentVenue (still CURRENT at HEAD; replaced by allocation auto-bind) — board:[610]
- Deployed debt accruing the declared rate — board:[559] superseded Carry assumptions
- Redemption slash bond floor R-A / slash-to-redeemer R-B (REDEMPTION-WAVE memo, NOT RATIFIED); treated as retired with bonds-as-penalty — board:[584.1]
- Redemption-PASS tests (CS-3 v2 drop) — board:[584.1]
- CreditPriceController 30% peg->float gate, CdtOracle, under-peg rate bump — commit:f7efdfd9, commit:58398ea8 (2026-07-21); config-flags + architecture skills stale
- Transmuter fee curve u^2, 5% ceiling, 30bp base — board:T27 RULED (supersedes [574])
- Par conversion of USDC fee to CDT — board:T33
- Volatility-driven LTV — doc:specs/OPEN_QUESTIONS.md#3. Volatility tracker — UN-SUSPENDED (narrow scope)
- Equal G/N global-senior weight — doc:docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md#11. Adversarial review (2026-09-27) — findings and disposition
- Price freeze on ordinary CDT moves — board:[570]
- Quadratic voting (Governance quadratic_voting flag + isqrt still in code) — board:Q3
- Acquisition organ (code present, not deployed, no MINTER_ROLE) — script/DeployFullSystem.s.sol#run ACQUISITION REMOVED; HONEYPOT HP-22
- CS-3 v2 drops: kappa, 30-day trailing window, T_BASE, declaredApr bounds, open/close fees, challenges, ramp penalty, redemption-PASS tests; bonds as penalty — board:[584.1], T1, T11, T14->T16
- Superseded Carry assumptions: CDT bridge, bridge paying principal, bridge shortfall debiting NAV, user yield refilling bridge, deployed debt accruing declared rate — board:[559] Do not revive
- Lockdrop memo §14: points boosts (and Aave rehypothecation, borrower cap auction) — branch:claude/clever-davinci-twexno@b5a0276c docs/LOCKDROP-V2-DESIGN.md §14
- Cosmos/Neutron app paths (osmosis/osmosis-v2/neutron routes, cosmos-kit wallets, CosmWasm services) — board RETIRED list; app:docs/EVM_MIGRATION.md (2026-07-06)
- '4% window is the guarantee' wording (mint page SEO copy) — board RETIRED (launch assets now no-delay)
- Fixed-rate 1/3/6-month borrow tranches (useBorrowTransaction DebtSplit, useFixedRateCaps) — contracts/Cdp.sol increaseDebt natspec: removed 2026-08-17 (PORT ADJUDICATION)
- PointsSystem redemption surface (balances, redeem, redemptionRates, rewardTokens) — doc:docs/LENS-MIGRATION-MAP.md#Wave 1 — evaluated and SKIPPED (owner ruling 2026-08-19)
- Wallet-CDT redemption CTA (useCDPRedeem) — board:[642] RULED (RedemptionEngine becomes Transmuter-share-only)
- Stability pool / Omni-pool bidding — app:services/chain/liquidation.ts (no stability pool in the port)
<!-- END GENERATED -->
