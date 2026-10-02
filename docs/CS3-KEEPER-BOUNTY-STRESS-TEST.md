# CS-3 Carry Keeper Bounty Stress Test

**Status:** design analysis only; no keeper economics are production-wired.
**Date:** 2026-09-14.

## Question and pass bar

This note tests the proposed fee-funded reserve plus rising keeper reward against
deployed keeper payment patterns, the dormant Membrane ledgers, and adversarial
keeper behavior. Before the run, the pass bar was that ten failure classes must
not permit duplicate payment, the 500-bps fee-source cap to be charged twice,
senior-liability bypass, curator-controlled job fragmentation, or permanent
liveness loss from an outdated bounty. A conditional result requires an explicit
production rule; it is not implementation evidence.

## What “existing work” must mean

“Existing work” cannot mean merely that a keeper preview currently returns
`workable`, and it cannot mean only an `AsyncExitLedger` ticket: `START` exists
before the venue request creates that ticket. The durable boundary is a
protocol-created **work root**:

```text
authenticated bounded exit demand
  -> workRootId + snapshotted fee-funded terms
       -> START(workRootId)
            -> async ticket / external request
                 -> FINALIZE(workRootId, ticketId)
                 -> REKICK(workRootId, ticketId, attempt)
```

The whole descendant lifecycle is existing work after `workRootId` is committed.
`FINALIZE` and each `REKICK` are new replay-protected actions, but they do not
create a fresh 500-bps allowance or permit the curator to reset the fee-funded
ceiling. A later voluntary sponsor contribution may increase one job's available
maximum because it uses newly donated capital and does not receive senior
priority or a reimbursement promise.

## Source yield lot versus keeper reserve

A **source yield lot** is not capital or a separate reserve. It is the immutable
accounting record for one authenticated realized-yield event: origin vault and
venue, gross native-unit yield, recognition identity and time, cumulative keeper
allowance, and the amount already charged to that allowance. It exists solely to
prove that fee-derived keeper value never exceeds the configured rate, capped at
500 bps, and is never charged twice.

The **curator keeper reserve** is actual paired-asset capital available to pay
future work. Earlier drafts called it the ordinary reserve or keeper execution
reserve; use curator keeper reserve in design and UI language. One custody
balance may hold it, but production accounting must
distinguish its provenance:

```text
fee-derived reserve
  curator fee redirected from a realized source yield lot
  -> consumes that lot's keeper allowance once

voluntary reserve
  curator or third-party paired-asset contribution
  -> has no source yield lot and does not consume a yield allowance

keeper-first job escrow
  current curator-fee slice moved ahead of senior liabilities solely for
  current work
  -> source-tagged, job-restricted, and nonwithdrawable by the curator
```

Thus a curator's manual reserve deposit is separate from the source lot. A
curator fee automatically redirected into the reserve is both actual reserve
capital and source-tagged fee-derived capital. Physical custody may be shared,
but these accounting buckets cannot borrow ownership, withdrawal, reimbursement,
or 500-bps capacity from one another.

### Curator keeper reserve ownership

The protocol owner selected curator-tenure ownership on 2026-09-14. A curator
fee routed into the curator keeper reserve and a direct curator deposit mint
nontransferable reserve shares to that curator's tenure. Any third-party deposit
is explicit sponsorship credited to the active curator's tenure; it does not
create a third-party claim or control right. Ownership survives succession, so
a new curator cannot take an earlier curator's unused reserve value. Productive
keeper spending reduces all outstanding curator-keeper-reserve shares pro rata.

This ruling applies only to the curator keeper reserve. Keeper-first job escrow
remains job-restricted and creates no curator withdrawal or recovery right.
The curator keeper reserve has a fourteen-day withdrawal cooldown and an exact
half-open two-day execution window. Pending shares remain active reserve capital
and stay exposed to pro-rata keeper spending during the cooldown. Execution
revalues the owner's shares and releases only value above all existing locked
stage budgets and the configured reserve floor while reserve-backed automation
is enabled. Disabling that automation permits the remaining unlocked capital to
leave after the same cooldown but cannot release capital committed to existing
work. A missed execution window cancels the request. Depleted-reserve recovery
is settled below. (protocol owner decision 2026-09-14)

### Curator keeper reserve recovery

Successful productive keeper spending creates a capped junior
`reserveRecoveryDue` claim for the curator tenures whose reserve shares lost
value, allocated in the same pro-rata amounts. Recovery uses only later eligible
curator economics and the relevant source yield lot's unused cumulative
500-bps allowance. It follows current keeper work, `lenderYieldDue`, `owedPhi`,
and `bridgeDeficit`, but precedes formation of new curator or affiliate fee
claims. It cannot consume user yield, lender entitlement, protocol funding,
principal, either bond pool, or the lender bridge. Execution cost above the
yield-funded ceiling remains curator operating cost.

Recovered value is claimable by its original curator-tenure owners unless an
owner's existing routing toggle directs it back into the curator keeper reserve.
Job-specific voluntary supplements remain outside automatic recovery. Recovery
is not guaranteed when later eligible curator economics never materialize.
When a source yield lot can fund only part of its linked recovery claims, divide
the payment pro rata among every eligible claim. A source lot cannot repay
unrelated keeper work, and curator succession does not change priority. Use a
cumulative recovery index with pull claims so funding does not enumerate curator
tenures. Native-atom division residue remains permanently neutral and
unallocated. (protocol owner decision 2026-09-14)

## Existing-system comparison

| System | How it avoids arbitrary static overpayment | Carry implication |
|---|---|---|
| [Chainlink Automation](https://docs.chain.link/chainlink-automation/guides/gas-price-threshold) | Network gas estimation plus configurable gas-price limits; the documentation warns that a low ceiling can delay or entirely prevent execution. | Gas ceilings are liveness choices. Membrane cannot copy gas reimbursement without the gas/payment-asset pricing feed it deliberately rejected. |
| [Keep3r](https://docs.keep3r.network/core/jobs) | Pre-funded job credits pay measured gas plus a premium; insufficient credits stop work. Keep3r can dispute malicious jobs. | Pre-funding and exact work validation are proven patterns. Membrane cannot rely on a permissioned keeper registry or discretionary slashing to reject fabricated work. |
| [Gelato 1Balance](https://docs.gelato.cloud/web3-services/1balance) | Charges actual successful transaction cost plus a service fee from a funded USDC balance after observing the receipt. | Post-success charging avoids simulation overpayment but depends on Gelato's external billing service; an on-chain permissionless contract cannot authenticate that invoice by itself. |
| [GMX](https://docs.gmx.io/docs/api/contracts/fees/) | Requires an execution fee when the async request is created, estimates gas from action-specific limits and `tx.gasprice`, and refunds excess after execution. | This strongly supports funding and locking later-stage execution before opening a request. It pays in the native gas asset, avoiding Membrane's ETH/paired-asset conversion problem. |
| [OpenZeppelin Relayer](https://docs.openzeppelin.com/relayer/1.3.x/evm) | Estimates gas offchain, applies a safety buffer, reserves pending transaction cost, and supports gas-price caps. | This supports the neutral preflight and locked-budget model, but it is an operator tool rather than a trustless on-chain payment formula. |

The common pattern is measured gas plus pricing infrastructure or explicit
pre-funding. The rising reward is Membrane's oracle-free market substitute. It
can bound payment but cannot prove a keeper's actual cost.

## Numerical sensitivity

The current USDe harness measures 115,081 gas to start cooldown and 39,231 gas
to claim after maturity (`docs/CS3-CARRY-REDEMPTION-GAS-HARNESS.md`). These are
illustrative lower-complexity actions, not generic-adapter production ceilings.
Using a maximum equal to 120% of hypothetical cost at 100 gwei and $4,000/ETH:

| Action | Maximum | Gross yield needed to fund it at 5% |
|---|---:|---:|
| `START` / `REKICK` | $55.24 | $1,104.78 |
| `FINALIZE` | $18.83 | $376.62 |
| locked `START + FINALIZE` package | $74.07 | $1,481.40 |

At 5 gwei and the same ETH price, a lone keeper that waits for the maximum earns
about 24 times the modeled gas cost. At 200 gwei, the configured maximum covers
only 60% of modeled cost and no rational keeper executes. Competition may drive
execution toward cost, but neither a dead curator nor a thin keeper market can
assume competition. Therefore the maximum bounds monopoly rent, while a
permissionless voluntary supplement or waiting for cheaper gas preserves
liveness when the maximum becomes stale.

## Failure matrix

| # | Stress | Dormant/proposed result | Required production rule |
|---:|---|---|---|
| 1 | `START`/`REKICK` precedes new yield | Unknown yield cannot fund the current call. | First cycle needs existing reserve, voluntary sponsorship, or a voluntary zero-reward caller. Fee routing funds later cycles. |
| 2 | Five percent of a large lot dwarfs gas | A percentage alone grossly overpays. | `reward = min(timeQuote, actionMaximum, fundedStageBudget)`; 500 bps only limits fee-derived source funding. |
| 3 | Lone keeper waits for maximum | Rising reward does not remove monopoly rent. | Accept only bounded rent: conservative maximum, delayed execution tolerance, and UI visibility. Tie deadline-sensitive curves to the venue's objective executable window. Eliminating monopoly rent requires a gas/payment oracle or bid-selection delay. |
| 4 | Gas rises above the frozen maximum | Original “cannot raise existing work” rule can strand a dead-curator vault. | Freeze the fee-funded work-root ceiling, but allow anyone to add a job-specific voluntary supplement with no keeper-first repayment or guaranteed recovery. Add it as a separate executable bonus without resetting the base clock or invalidating prior quotes. |
| 5 | Same action is submitted twice | `KeeperExecutionReserveLedger` is exact-once for `(ticketId, executionId)` but accepts arbitrary authenticated IDs. | Derive one stable payment key from vault, work root, stage, and authenticated attempt/progress index. Quote version is validation metadata only; requoting, sponsorship, succession, cancellation, or ticket replacement cannot reopen the key. Debit only after productive transition succeeds. |
| 6 | Keeper calls too early, after another keeper, or on a no-op | The reserve ledger does not inspect venue progress. | Atomic work/version revalidation; failed, stale-quote, and no-op execution pays zero. |
| 7 | Curator splits one economic job into many rewards | Async external keys are permanent per venue, but they do not aggregate protocol demand or keeper budgets. | Only authenticated protocol demand creates bounded work roots; cumulative fee-source accounting is independent of receipt/request fragmentation. |
| 8 | Curator or keeper farms `REKICK` | `AsyncExitLedger` enforces stale time, a fresh external key, and increments attempts, but the bound vault supplies `nextStaleAt`. | Immutable adapter policy defines minimum staleness and proves the prior request is no longer serviceable; one reward per attempt; partial progress alone cannot fabricate a new payable cycle. |
| 9 | Many concurrent jobs spend the same balance | Current reserve has only aggregate `availableNative`; no locked-stage accounting exists. | Reserve `FINALIZE` before paying `START`; track `available`, `locked`, and `spent` separately; every new paid action checks post-lock solvency. |
| 10 | Keeper-first routing bypasses lender/phi/bridge claims | Replenishing old spend or releasing surplus to a curator would launder the priority exception. | Keeper-first credit is source-tagged, job-restricted escrow and creates no withdrawal/recovery entitlement. Fund only the current package's shortfall after compatible locked funds. Unused/cancelled surplus returns to the settled senior-liability waterfall while its source-lot allowance remains consumed. |
| 11 | Curator configures a huge maximum and operates its own keeper | Static payment lets the curator recapture otherwise blocked fees; excluding known curator addresses does not stop a Sybil. | Assume the curator may win. Security rests on objective work, stable payment identity, the work-root ceiling, and cumulative 500-bps source limits. Any amount above that must be voluntary capital. |
| 12 | Curator disappears with toggle off or obsolete terms | Automatic routing cannot create assets retroactively. | Permissionless sponsorship is a rescue path, not a liveness guarantee. UI must distinguish “automation funded,” “self-service,” and “sponsor required.” |
| 13 | Venue requires several partial claims/conversions | One FINALIZE bounty either pays too early or leaves later progress unfunded. | Each adapter declares bounded required stages. Authenticated progress IDs may draw from a separately capped progress budget and cannot consume the locked terminal-FINALIZE budget; raw receipt count creates no reward. |

## Verdict and revised candidate

The original dual-cap/rising-reward idea is viable only after the work-root,
stage-lock, source-provenance, and voluntary-supplement repairs above. The
current dormant contracts correctly preserve aggregate reserve conservation,
exact-byte replay protection, ticket value, permanent venue keys, staleness,
and terminal immutability. Focused offline tests pass 12/12 for
`KeeperExecutionReserveLedger` and 17/17 for `AsyncExitLedger`, including its
10,000-run conservation fuzz property. They do not implement or prove bounty
sizing, productive-work authentication, stage locks, source-lot 500-bps
accounting, auctions, or senior-priority behavior.

The revised candidate is:

```text
fee-derived reserve credit
  <= remaining 500-bps allowance of the realized source-yield lot

work-root fee ceiling
  = snapshotted once for the whole async lifecycle

base reward
  = min(time-rising base quote, snapshotted stage ceiling, locked base budget)

supplement bonus
  = min(job-specific advertised bonus, locked voluntary supplement)

current bounty
  = base reward + supplement bonus
```

A fee-derived unit is charged once when routed or paid and cannot later be
reimbursed again. A voluntarily funded unit may receive recovery only under the
later owner-set reserve-recovery rules, behind settled senior liabilities and
without using the keeper-first carveout; otherwise it remains the sponsor's
operating cost. A new
`REKICK` is a distinct payable action but remains under the original work root,
so it cannot reset the yield-source cap.

## Astra adversarial review

A final Astra review returned **ACCEPT WITH REQUIRED REVISIONS**. The revisions
are incorporated above: keeper-first escrow cannot become withdrawable reserve;
payment identity excludes quote version; partial-receipt adapters need bounded
progress stages; supplements add an executable bonus without resetting the
clock; and the design assumes bounded curator self-dealing and conditional
liveness rather than claiming address exclusions or sponsorship guarantee them.
The protocol owner accepted the complete revised policy on 2026-09-14. This is
the production design authority for the keeper implementation; the dormant
ledgers remain implementation substrate rather than evidence that the policy is
already wired. (review and owner acceptance 2026-09-14)
