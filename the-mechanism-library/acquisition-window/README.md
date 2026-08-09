# The Acquisition Window

### A pinpoint incentive program for lending TVL

**Status:** Retired by ruling — HP-22, 2026-07-21 (`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:186`).
Code, spec, tests, and deploy wiring are all still intact and green. The *strategy*
was withdrawn, not the implementation.

---

## 1. The problem it solves

You need lending-side TVL in a specific asset, at a specific moment, and you are
willing to pay for it in governance token. The default tool for this is liquidity
mining, and liquidity mining is a blunt instrument:

- you emit at a fixed rate to whoever shows up,
- you cannot control how long they stay,
- you cannot control what they do with the tokens you paid them,
- and you find out your cost per durable dollar of TVL only in hindsight, if ever.

The acquisition window is the same trade — token for TVL — with every one of those
degrees of freedom turned into a dial. That is the whole thesis: **a liquidity-mining
program where targeting is the primary feature and emission is the incidental one.**

## 2. How it works

A *window* is a bounded campaign. The owner opens one (`startAcquisitionWindow`,
`Acquisition.sol:310`), depositors deposit during it, and MBRN accrues to a pool that
is distributed against those deposits. Windows are numbered and re-openable, so this
is a repeatable campaign primitive, not a standing subsidy.

### The four targeting axes

| Axis | Mechanism | Where |
| --- | --- | --- |
| **Which asset** | `ProtocolConfig.deposit_token` — one denom per window | `Acquisition.sol:151` |
| **When** | `deposit_period_days` + `withdrawal_period_days`, timers started lazily by the *first* deposit rather than by the owner's clock | `Acquisition.sol:367-394` |
| **How long capital stays** | `cliff_period_seconds` + clawback: leave after the withdrawal window but before the cliff and the MBRN claim is forfeit | `Acquisition.sol:437-470` |
| **Where the reward goes** | `MbrnIntentOption[]` — the depositor pre-commits, at deposit time, a ratio split across `Stake` / `DepositViaMarsMirror` / `SendToAddress`; ratios must sum to 1 ± 1e15 | `Acquisition.sol:128-143`, `:356-365` |

The last axis is the non-obvious one. A depositor who pre-commits their emission to
`Stake` is paid in tokens that never reach the market. The program can therefore price
in *what the recipient will do with the money* — an emission that recycles into
alignment costs the protocol less than an identical emission that gets sold, and the
intent split is the depositor telling you which one they are, before you pay them.

### The control loop

Four separate governors sit on the emission:

1. **Efficiency clamp.** `efficiency = total_deposits / accrued_MBRN`
   (`specs/quint/organs/acquisition.qnt:157`) — dollars of TVL bought per MBRN spent.
   Rate mutations are gated on this holding up, bounded by `efficiency_threshold`,
   `max_rate_change_per_mutation`, and `mutation_cooldown_seconds`. This is the piece
   most liquidity-mining programs lack entirely: **an automatic shutoff keyed to
   cost-per-dollar-acquired.** When the program stops buying TVL cheaply, it stops
   bidding.
2. **Ramp.** `ramp_factor` scales emission from `accrual_ramp_start_fraction` up to 1.0
   over `accrual_ramp_seconds` from first deposit (`acquisition.qnt:148-155`). A
   first-block sniper cannot capture the window at full rate.
3. **Hard budget.** `max_mbrn_emission`, enforced by `inv_pool_under_max` which
   *reverts* rather than clamps (`Acquisition.sol:780-786`). The program cannot exceed
   budget even under a buggy or hostile crank.
4. **Cross-organ rate assurance.** The window's deposit total is checked against the
   Transmuter's mirror copy on every accrue/claim/route (`Acquisition.sol:754-762`). The
   two ledgers must agree within ±1 or the call reverts.

### The demand-side leg (deleted)

The crank also produced a `bump_rate` — a flat add-on to **peg-debt interest in the CDP**.
The cap was a split gate: 9% by default, rising to 100% only when the Transmuter clears
**both** ≥$10M total deposit value **and** >90% utilization (`Acquisition.sol:183-186`,
`:525-545`). So the program had a second lever: when the stable inventory was drained,
borrowing got more expensive, pushing repayment and refilling the inventory.

Supply-side emission and demand-side rate pressure, keyed off the same utilization
signal. This is the most interesting idea in the mechanism and it is the piece that
is now fully gone at the consuming end — see §5.

## 3. Evidence

**It is not a sketch.** It is deployed, wired, and tested:

- Constructed with real parameters in `script/DeployFullSystem.s.sol:379` (`_deployAcquisition`, `:465-502`) and back-wired at `:583`.
- `test/Acquisition.t.sol` — 847 lines, 56 tests.
- `test/invariants/AcquisitionInvariants.t.sol` — 368 lines, 11 tests, including `invariant_no_unilateral_capital_loss_path_AQ` and `invariant_rate_assurance`.
- Live cross-organ hooks that are exercised, not merely declared: `LtvDisco.sol:855` (Acquisition is the only address permitted to deposit on behalf of another), `LtvDisco.sol:1096` (`acquisitionUnstake` — bypasses the unstake cooldown specifically to make clawback executable), `Transmuter.sol:1449-1635` (acquisition-path deposits bypass usage-fee and intent gates), `Transmuter.sol:2950` (`vaultInfoForAcquisition`).
- Formal spec + tests + a composition flow: `specs/quint/organs/acquisition.qnt`, `specs/quint/tests/acquisition_test.qnt`, `specs/quint/compositions/acquisition_to_disco_flow.qnt`.

**It has been attacked.** The July 2026 audit found and we fixed **C5** — `sendAcquisitionRewardsToDisco` minted a *caller-supplied* `boostedAmount`, letting any post-cliff depositor mint unbounded MBRN. The fix makes the argument inert and mints only the deposit's own consumed entitlement, one-shot (`Acquisition.sol:576-621`, regression `test_SendDisco_C5_SecondCallReverts`).

## 4. Known defects — read before reviving

These are load-bearing. The mechanism as it currently sits in `contracts/` is **not
runnable as an incentive program**, for reasons beyond the HP-22 ruling:

| # | Defect | Evidence |
| --- | --- | --- |
| D1 | **`accruePool` has no access control.** Anyone can pin `bump_rate` to `_effectiveBumpCap()` and reset accrual timers at will. Bounded inputs mean it is not a mint primitive, but it is an unauthorized economic lever. Audit H13 — CONFIRMED, **still open**; the only gated functions in the file are `startAcquisitionWindow` and `initialize`. | `audit/artifacts-2026-07/01-FINDINGS.md:179` |
| D2 | **The control loop is not on-chain.** `accruePool` takes `newAccrued`/`newRate`/`newBumpRate`/`poolMaxed` as *arguments*. The efficiency clamp, the ramp, and the utilization feedback all live in the Quint spec — Solidity only enforces the bounds. This is an off-chain crank with on-chain guardrails, not an on-chain controller. Combined with D1, that is the whole exposure. | `Acquisition.sol:475-508` |
| D3 | **The reward leg is inert.** No on-chain path writes `mbrn_claim_amount`. The owner setter was deleted in Phase O Stream 3.D; the replacement it names — `_finalizeMbrnClaim` — does not exist in the file. `claim()` therefore always mints 0. | `Acquisition.sol:647-661`, `:556`, `:598` |
| D4 | **Intents are stored but never executed.** `_userIntents` has no reader outside the view functions. The best idea in the mechanism (§2, fourth axis) is spec-only in the port. | `Acquisition.sol:215`, `:399-406` |
| D5 | **Clawback burns nothing.** `withdraw` computes the `clawback` flag and emits it, then explicitly skips the burn because the spec passes `0`. It also never returns the deposited asset — there are **no token transfers anywhere in the contract**. Acquisition is a ledger; custody lives in the Transmuter, which is why the rate-assurance mirror exists. | `Acquisition.sol:464-470` |
| D6 | **No CDP-side consumer.** `setAcquisitionBumpRate` was never ported. Acquisition was supposed to call into CDP for the bump and no such call exists — and the receiving term has since been deleted outright (§5). | `audit/Cdp-parity.md:236`, `contracts/lib/CdpInternal.sol:385-388` |
| D7 | **No deposit handoff.** There is no `transferDepositOwnership` equivalent; an acquisition deposit cannot be reassigned without unwinding it entirely. Open parity gap P-6. | `audit/Transmuter-parity.md:149` |

## 5. Why it is not live

Two independent kills, three days apart in the design record.

**The strategic kill.** HP-16 (`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:100`) got the
model stated correctly for the first time — *MBRN yield paid to attract lenders when
liquidity is scarce; not a purchase, not revenue-funded* — and immediately downgraded it:
with redemptions providing priced lender liquidity, it is "mostly obsolete (optional
bootstrap topper only)." HP-22 (`:186`) finished the job: **"Acquisition model fully
retired. The 'MBRN bootstrap topper' was the acquisition model; owner: no use for it.
No MBRN emissions leg in this design."**

The substance of that ruling is worth keeping straight, because it is not "the mechanism
was bad." It is: **redemption pricing solved the same problem without spending token.**
If lenders can name a payment rate and get priced, deterministic redemption exposure,
you do not need to bribe them into the pool. The acquisition window was buying a thing
the protocol learned to produce for free.

**The plumbing kill.** Independently, on 2026-07-21, W1 Stage 3 deleted the receiving end
of the demand-side leg: `RatesConfig.acquisitionBumpRate`, the `cdp.acquisition_bump_rate`
config field, and the `computeBorrowRate` bump term with its peg-vs-regular distinction
all went, and peg and regular debt now quote the same weighted adaptive rate
(`contracts/lib/CdpInternal.sol:385-388`, `contracts/Cdp.sol:4228`,
`specs/SOLIDITY_PORT_GUIDE.md:273`). Even if the ruling were reversed tomorrow, the
demand-side half of the mechanism has nowhere to land.

**The live contradiction, stated plainly:** the contract is still constructed, initialized,
and back-wired by `DeployFullSystem.s.sol`, and still guards live entrypoints in LtvDisco
and Transmuter — while the design docs say the model is retired and the CDP consumer is
deleted. Shipped code, abandoned strategy. That is a deployment-surface question someone
has to answer before mainnet, not a documentation nit.

## 6. Revival conditions

Bring this back only if **all** of the following hold:

1. There is a **specific asset and a specific window** where redemption pricing demonstrably fails to attract lending TVL. Retiring it was the right call precisely because that condition did not hold; reviving it needs the condition, not a hunch.
2. There is a **budget denominated in MBRN that the protocol is happy to lose**, because the efficiency clamp bounds the waste but does not eliminate it.
3. **D1 and D2 are fixed together** — move the control loop on-chain, or gate the crank to a keyed keeper with the loop attested off-chain. Fixing the ACL alone leaves a trusted oracle for emissions.
4. **D3 and D4 are implemented**, or the program is honestly re-scoped as "MBRN paid pro-rata against deposit-seconds" with the intent machinery dropped. Shipping the current state would pay depositors nothing.
5. The demand-side leg is either **rebuilt against the current rate engine** (`IAvoidanceRateSource`) or explicitly dropped. Do not re-add a flat bump to a rate engine that has since been re-pointed.

If (1) does not hold, do not revive it. Everything else is engineering; that one is the thesis.

## 7. Artifacts

| Artifact | Path |
| --- | --- |
| Implementation | `contracts/Acquisition.sol` (796 lines) |
| Invariant library | `contracts/invariants/AcquisitionInvariants.sol` |
| Formal spec | `specs/quint/organs/acquisition.qnt` (614 lines) |
| Spec tests | `specs/quint/tests/acquisition_test.qnt` |
| Composition flow | `specs/quint/compositions/acquisition_to_disco_flow.qnt` |
| Unit tests | `test/Acquisition.t.sol` (56 tests) |
| Invariant tests | `test/invariants/AcquisitionInvariants.t.sol` (11 tests) |
| Deploy wiring | `script/DeployFullSystem.s.sol:379`, `:465-502`, `:583` |
| Retirement rulings | `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:100` (HP-16), `:186` (HP-22) |
| Rate-engine removal | `specs/SOLIDITY_PORT_GUIDE.md:273`, `specs/verbose/01-credit-core.md:166`, `:1579` |
| Audit findings | C5 (fixed) + H13 (open) — `audit/artifacts-2026-07/01-FINDINGS.md:179`, `00-EXECUTIVE-SUMMARY.md:14,94` |
