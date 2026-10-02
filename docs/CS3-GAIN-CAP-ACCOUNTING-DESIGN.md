# CS-3 gain-cap accounting and fee retrieval

**Status:** design and verification work in progress, 2026-09-10. This memo
defines the arithmetic that the APR simulation and Foundry harness must test.
The φ downward-rate lock is twelve hours; the numeric φ percentage remains a
separate launch constant.

> **Controlling owner correction, 2026-09-14 — vault-level obligations.** Carry
> liabilities and requirements remain attached to the CuratorVault through
> curator renunciation and succession. They are not novated into personal
> curator debt. The bond, lender bridge, their live floors, `lenderYieldDue`,
> `owedPhi`, and `bridgeDeficit` continue at vault scope; contributor ownership
> remains recorded, permissionless settlement remains live, and future curator
> economics are subordinate to existing vault obligations. Historical funded
> curator and affiliate claims remain claimable. Any later wording in this memo
> that describes curator novation, `curatorLenderOwed`, or personal foreclosure
> is superseded and must not be activated. (protocol owner decision 2026-09-14)
>
> While `bridgeDeficit > 0`, no new curator or affiliate fee claim forms. The
> candidate curator slice is redirected before the affiliate split to restore
> the vault-level deficit; historical funded fee claims and the users' ordinary
> yield share remain unchanged. New fee formation resumes at a zero deficit.
> (protocol owner decision 2026-09-14)
>
> **Subsequent BO=1 ruling:** bridge owners retain nontransferable pro-rata
> recovery entitlements after bridge use, including full physical depletion;
> succession cannot transfer them. Recovery claims are not backing or
> withdrawable assets. Every owner withdrawal rechecks the current aggregate
> excess after the live vault-wide floor, so concurrent cooldown requests never
> reserve the same capital. The current full-depletion epoch reset must not erase
> recovery history. (protocol owner decision 2026-09-14)
>
> **Subsequent VC=1 ruling:** every voluntary contribution explicitly selects
> `BRIDGE_REFILL` or `CLAIM_REPAYMENT`. Refill creates live backing and new
> nontransferable shares for the active curator but does not reduce historical
> recovery claims. Claim repayment restores BO1 owners pro rata, reduces
> `bridgeDeficit`, and creates no new shares. The two routes are mutually
> exclusive per received asset unit. Source-linked recovery and BD1-directed
> curator economics use claim repayment. (protocol owner decision 2026-09-14)
>
> **Subsequent E=1 ruling:** assign every Transmuter exposure increment to its
> originating bound borrower position. An ordinary exit closes exposure,
> allocator principal, and CV shares only for value actually recovered and
> applied to that position. Resulting CDT goes to Cdp and repays existing bad
> debt before ordinary debt. Partial or failed recalls preserve the user's
> corresponding shares, principal, exposure, and recovery claim; no unresolved
> exposure may be shifted to remaining borrowers. Zero-principal curator and
> affiliate fee shares receive no borrower exposure. (protocol owner decision
> 2026-09-14)
>
> **Subsequent PA=1 ruling:** Carry accepts the immutable Transmuter paired
> asset at any otherwise-supported decimal precision only when every accounting
> transfer proves the exact requested sender debit and recipient credit before
> committing ledger state. Non-exact transfer behavior reverts. Passive
> rebasing or any autonomous balance change is unsupported and cannot be
> classified as principal, yield, funding, credit, or loss. Transfer and custody
> invariants enforce the rule without a permissioned asset registry. (protocol
> owner decision 2026-09-14)
>
> **Subsequent OP=1 ruling:** the eventual atomic production cutover removes
> legacy `owedProtocol` storage, mutation, getter, and terminology without a
> migration alias. The dormant `CuratorYieldLiabilityLedger` is an exact native-
> amount journal: `recordRecognitions` appends amounts already selected by the
> production gain-cap/APR path, `recordFunding` appends proven physical debits,
> and `recordCancellations` appends already-selected permanent cancellations.
> It does not recompute rates, exposure, elapsed time, decimals, rounding, or
> curator tenure, and it never novates vault debt to a curator. Until the atomic
> cutover, Registry/Vault remain the amount authority and the journal has no
> production caller. Cancellation has no production caller either and the
> journal does not choose protocol-versus-curator priority. At cutover,
> `lenderYieldDue` becomes the sole vault-level rate-derived lender entitlement:
> recognition increases that current scalar, while proven funding and selected
> cancellation decrease it. Funding and cancellation do not select or iterate
> recognition lots. The journal deliberately stores no lifetime aggregate totals,
> so a cleared maximum-value cycle cannot make a later valid recognition overflow.
> This does not change amounts, timing, NAV, or priority. Distinct phi,
> bridge-deficit, pending-yield, and already-funded
> fee claims remain separate. (protocol owner decision 2026-09-14)
>
> **Subsequent KP=1 ruling:** use one keeper-payment waterfall. A bounded
> productive-action reward consumes the current gross curator fee before the
> affiliate split, then the current user-yield remainder. There is no user-first
> mode. Lender entitlement, protocol-priority lender funding, principal,
> historical funded fees, bond, and lender bridge are never fallback sources.
> If eligible yield is insufficient, the reward shrinks and the keeper may wait
> for more yield; the optional curator-funded execution reserve may front the
> same one-time reward without permitting double payment. Failed/no-op work
> earns zero. Expose a preflight profitability quote and enforce caller minimum
> reward during execution. (protocol owner decision 2026-09-14)
>
> **Subsequent KQ=1 ruling:** Chainlink, Keep3r, Gelato, and relayer
> patterns all simulate workability/execution offchain before submission.
> Implement a provider-neutral bounded preview on a keeper satellite that
> returns work identity/calldata, previewable gross yield, target and fundable
> paired-asset reward, reserve availability, timing, and a quote version. The
> keeper estimates gas and paired-asset profitability offchain; execution
> revalidates the productive transition and caller-supplied minimum reward.
> Do not add an onchain gas-price or ETH/paired oracle solely for automation.
> An unpreviewable yield estimate is explicitly unavailable, not zero, and the
> keeper may still simulate the permissionless execution with `eth_call`.
> (protocol owner decision 2026-09-14)
>
> **Subsequent K2 ruling:** the 500-bps ceiling is cumulative per yield lot only
> for compensation funded from realized curator/user yield. Async reserve
> bounties are separate curator-funded costs and may make the lifecycle cost
> more. Give START, FINALIZE, and each paid REKICK cycle distinct replay-protected
> budgets; lock FINALIZE before paying START, and give the initiator no claim on
> finalization funding. Later yield may reimburse already-spent reserve capital
> within the 500-bps ceiling but cannot pay a keeper twice. (protocol owner
> decision 2026-09-14)
>
> **Subsequent curator-fee routing ruling:** expose a curator-controlled toggle
> that diverts newly earned curator fees into the optional asynchronous keeper
> reserve until its configured target is funded, after which later curator fees
> become normally claimable. The reserve funds START, the FINALIZE bounty locked
> before a paid start, and separately budgeted REKICK cycles. This creates a
> self-funding automation path for a vault whose curator later becomes inactive,
> but only if the toggle was enabled before the reserve ran dry; permissionless
> third-party reserve contributions therefore remain available. Never source
> this routing from lender entitlement, protocol-priority lender funding, user
> yield, or principal. The exact budget required to progress current
> asynchronous work receives a limited curator-fee-first operating carveout
> ahead of `lenderYieldDue`, `owedPhi`, and `bridgeDeficit`; the carveout cannot
> fill the whole discretionary reserve target, and remaining curator fees keep
> the settled liability order. START and REKICK occur before the yield they may
> unlock is known, so their accepted dual-cap sizing uses precommitted
> paired-asset stage maxima rather than unknown contemporaneous yield. Exact
> recovery/depletion and withdrawal rules remain open. (protocol
> owner decision 2026-09-14)
>
> **Keeper-bounty stress-test result:** define existing work as the complete
> lifecycle descending from one protocol-created work root. Its fee-funded
> ceiling is snapshotted once; START, FINALIZE, and each REKICK have distinct
> action identities but cannot reset that ceiling. Do not freeze liveness:
> anyone may add a job-specific voluntary supplement after gas changes, but the
> supplement has no senior priority or guaranteed reimbursement. A time-rising
> quote bounds payment by the funded stage maximum; it does not eliminate the
> rent a lone keeper can obtain by waiting. See
> `docs/CS3-KEEPER-BOUNTY-STRESS-TEST.md`. The owner accepted the complete
> Astra-revised policy, including conditional liveness and bounded
> curator-controlled keeper rent, on 2026-09-14. (analysis and protocol-owner
> acceptance 2026-09-14)
>
> **Subsequent curator-keeper-reserve ownership ruling:** curator fees routed
> into the curator keeper reserve and direct curator deposits mint nontransferable
> reserve shares to that curator's tenure. Any third-party deposit is explicit
> sponsorship credited to the active curator's tenure and creates no
> third-party claim or control right. Ownership survives succession, and keeper
> spending reduces all outstanding curator-keeper-reserve shares pro rata.
> Keeper-first job escrow remains nonwithdrawable and creates no recovery right.
> (protocol owner decision 2026-09-14)
>
> **Subsequent curator-keeper-reserve withdrawal ruling:** withdrawals use a
> fourteen-day cooldown and an exact half-open two-day execution window. Pending
> shares remain active reserve capital and exposed to pro-rata keeper spending.
> Execution revalues the shares and releases only value above every existing
> locked work budget and the configured floor while reserve-backed automation is
> enabled. Disabling that automation permits remaining unlocked capital to leave
> after the same cooldown, but cannot release capital committed to existing
> work. Missing the window cancels the request. (protocol owner decision
> 2026-09-14)
>
> **Subsequent curator-keeper-reserve recovery ruling:** productive keeper
> spending creates a capped junior `reserveRecoveryDue` claim for the curator
> tenures whose reserve shares lost value, allocated pro rata. Only later
> eligible curator economics within the relevant source lot's unused cumulative
> 500-bps allowance can pay it. Payment follows current keeper work,
> `lenderYieldDue`, `owedPhi`, and `bridgeDeficit`, and precedes new curator or
> affiliate claims. It cannot use user yield, lender entitlement, protocol
> funding, principal, bonds, or the lender bridge. Excess cost is curator
> operating cost. Recovery is claimable by the original tenure unless its
> routing toggle sends it back to the curator keeper reserve. Voluntary job
> supplements receive no automatic recovery. Partial funding from a source
> yield lot is allocated pro rata among every recovery claim linked to that
> source's work; it cannot repay unrelated keeper work, and succession does not
> change priority. Use a cumulative recovery index plus pull claims rather than
> enumerating curator tenures. Native-atom division residue remains permanently
> neutral and unallocated. (protocol owner decision 2026-09-14)

### Owner-ratified asset and lender-exposure boundaries

For the current Transmuter lane, let `Q = USDC`, the paired asset lenders are
entitled to receive. The CuratorVault's CDT buffer has one separate purpose:
LiquidationEngine recall delivers CDT to Cdp so borrower debt can be burned.
It is not lender liquidity (protocol owner decisions 2026-09-10).

```text
CDT recall buffer ------> LiquidationEngine/Cdp borrower-debt repayment
paired asset Q (USDC) --> Transmuter-share redemption and lender-yield payment
```

The ordinary curator bond, lender bridge, protocol-yield funds, shareholder
idle liquidity, optional keeper reserve, and CDT recall buffer are disjoint
ledgers. For the current lane the bond and bridge are USDC-denominated. Future
lanes use their exact served paired asset `Q` and must define normalization;
one global USDC balance cannot back another lane. Protocol yield stays in `Q`
and is useful to lenders immediately. It must not be converted to CDT merely to
fit the current CDT-only RevenueDistributor path.

Both lender-facing weights use authenticated live Transmuter exposure:

```text
liveExposure = drawnOf - retiredOf - redeemedOf       // normalized to Q
redemptionWeight = liveExposure                       // immediate
0 <= avoidanceWeight <= liveExposure                  // matured in <= 7 days
```

Exact allocator-authenticated `trackedAum` remains the principal, share,
solvency, backing, and protocol-obligation ledger. Capital that has not consumed
Transmuter liquidity has zero redemption and avoidance weight. A successful
lender redemption closes live exposure immediately; converting the received
CDT buffer back into `Q` through a new draw creates fresh exposure with age zero.
Moving the same outstanding exposure among venue, idle, and buffer locations
does not change either lender-facing weight.

`RedemptionEngine` is only a Transmuter-share exit router. Its public entry must
live on Transmuter and authenticate the caller's internal `(asset, junior)`
`userTranches` claim plus the existing tranche exit gates. Transmuter supplies
escrow-free CDT to an `onlyTransmuter` engine route. The engine returns unused
CDT to Transmuter, and Transmuter burns the inverse share value only for paired
asset actually served. A partial fill preserves the unserved claim; wallet CDT
alone grants no redemption authority (protocol owner decision 2026-09-10).

These rulings are design requirements, not descriptions of current production.
Current mismatches are recorded rather than silently normalized:

| Current implementation | Required direction |
|---|---|
| `RedemptionEngine.redeem` pulls wallet CDT from any caller (`contracts/RedemptionEngine.sol:131-149`). | Transmuter-authenticated share exit; engine route is `onlyTransmuter`. |
| The engine withholds φ from CDT sent to the vault and routes the difference to Transmuter (`contracts/RedemptionEngine.sol:216-255`). | Full served-value CDT enters the recall buffer; φ is a separate USDC bond debit and cannot reduce lender output, share value, or vault CDT receipt. |
| The Transmuter tracks only `drawnOf` and explicit `retiredOf` (`contracts/Transmuter.sol:575-580`, `2232-2269`). | Add an authenticated redemption-closure ledger such as `redeemedOf`; do not redefine explicit paired-asset retirement. |
| `CuratorVault._refillBuffer` combines `idleLedger` and `cdtBufferLedger` against one target (`contracts/vaults/CuratorVault.sol:721-725`). | Separate the USDC lender-liquidity target from the CDT liquidation-recall target. |
| Protocol settlement routes through CDT-only revenue accounting (`contracts/RevenueDistributor.sol:739-746`, `contracts/Transmuter.sol:2713-2736`). | Keep the lender/protocol leg in the paired asset and add the paired-asset claim/funding seam. |

Still open downstream: the exact maturation curve and duration within the
owner-set maximum of seven days; removal ordering for partial exposure closure;
native-unit/share inverse rounding for partial fills; the numeric φ constant;
native-unit normalization for applying the selected bond/bridge floor shapes;
and the bounded claim
records needed to preserve junior/senior cost basis, sacrifice debt, senior
haircut/refill state, and switching-intent gates. No choice in this memo resolves
those parameters.

## 1. Debt and carry lanes

Every amount the protocol records as deployed debt accrues zero borrower
interest. Vault contracts do not grant that treatment. The protocol-owned
allocation ledger records the principal actually received by a factory-template
venue and retires it when the borrower's shares burn. Factory membership governs
which contracts may receive deployed capital; it does not authorize the rate
discount. The deployed principal itself is the authority.

The deployed principal's protocol payment comes from realized yield received
from the venue. The avoidance rate is the benchmark for that yield-payment
split; a φ trip may floor the effective protocol rate at the avoidance snapshot
without changing borrower interest. Deployed positions are also liquidation-
recallable and, where applicable, redeemable.

Undeployed debt follows the ordinary Cdp interest formula, whose calculated
base rate is the avoidance rate.

A contract that does not follow an accepted deployment-factory template cannot
be recorded as deployed debt. If the protocol still supports it for liquidation
recall, that exposure must be represented as recall-only collateral rather than
as deployed principal. Asset volatility alone does not decide the lane.
Recallability and redemption eligibility remain explicit capabilities. Tests
and UI must never combine them with the deployed-principal ledger.

The current `canonicalCoverageVault` owner allowlist and vault-authored
`coverageOf()` query do not belong in borrower-interest calculation. The
protocol can read its own measured `CuratorAllocator.principalOf(user, vault)`
ledger after checking the one-position claim. Existing factory provenance and
permissionless registry listing are sufficient to enforce the accepted-template
rule. Nested venue selection affects curator/depositor risk and settlement; it
does not retroactively decide whether recorded deployed debt earns 0% interest.
CuratorVault should enforce `DeploymentVaultFactory.isFactoryVault(venue)` (or
the equivalent bit from another already accepted template factory) when a venue
cap activates. That is the whole provenance check: proof of factory-template
creation, not an owner judgment about the particular venue address.

### 1.1 Automatic deployment binding and ownerless vaults

The borrower-facing `Cdp.registerDeploymentVenue` step should be removed, but
its liquidation linkage must be created atomically during allocation. The
direct-user allocator entrypoint becomes
`allocate(positionId, curatorVault, amount)`. After measuring the actual
received principal, an authenticated Cdp callback binds the user and
CuratorVault to that position and inserts the bounded recall pointer. Repeated
allocation to the same tuple updates principal without adding another pointer.
A user's shares in one CuratorVault remain assignable to only one Cdp position
unless a future position-scoped share ledger is introduced.

The borrower flow should also expose one atomic router call:

```text
CdpRouter.depositBorrowAndAllocate(...)
  -> deposit collateral for the user
  -> increase position debt; borrowed CDT is delivered to the user
  -> pull the newly borrowed CDT under the user's permit/allowance
  -> CuratorAllocator.allocateFor(positionId, user, vault, amount)
  -> mint CuratorVault shares to the user
  -> record user principal and bind the liquidation-recall pointer
```

The existing `CuratorAllocator.allocate(vault, amount)` cannot be called from
the router unchanged: it keys `shareOf` and `principalOf` to `msg.sender` and
deposits shares to `msg.sender`, which would make the router the recorded
depositor. `allocateFor` must accept a distinct payer and beneficiary, verify
that the beneficiary owns the Cdp position and authorized the router as its
operator, and preserve balance-delta measurement. A permit signed before the
transaction may authorize the router to pull CDT even though the CDT is minted
earlier in the same transaction. The allocator then pulls from the router and
mints shares directly to the user. Direct allocation remains available through
the user-keyed wrapper.

Every DeploymentVault and CuratorVault admitted to deployed-principal accounting
must have `owner() == address(0)`. DeploymentVaults must renounce upgrade
authority before ownership because the reverse order makes upgrade renunciation
unreachable. Leaf DeploymentVault policy should be immutable; allocation policy
lives in the outer CuratorVault.

CuratorVault's curator remains a separate live role after contract ownership is
renounced. Curator nomination and two-step succession must therefore be
curator-controlled rather than owner-controlled. Protocol wiring and the first
curator acceptance complete before the owner is removed. Factory listing is the
clean admission boundary at which to assert ownerless state.

### 1.2 Poison-deposit grief and the admission boundary

Adversarial trace on 2026-09-10 found that the current allocator credits the
entire accepted deposit to user principal and Registry `trackedAum` before the
CuratorVault proves that the CDT was placed into a venue. Any amount that does
not fit the supply queue remains in the vault's idle ledger. Cdp nevertheless
uses the allocator principal as 0%-interest carry coverage. Because healthy
vault deposits are currently unlimited, a borrower can mint CDT, allocate it in
the same router transaction, and fill a curator's unused capacity with
non-earning idle principal. A future bridge minimum based on that AUM would then
rise, disable new Transmuter use, and suppress curator economics.

There is no reliable identity test that distinguishes this borrower from an
ordinary depositor. The protection must therefore apply to every deposit at the
economic admission boundary.

Merely excluding idle CDT above the configured buffer from the bond or bridge
basis is insufficient. If Cdp still grants 0% carry for the full allocator
principal, the excluded amount receives free debt without paying or backing the
protocol obligation. If the excess remains redemption-weighted, it can also add
cheap liquid depth to a low-paying vault while avoiding the corresponding phi
reserve. Conversely, replacing exact tracked principal globally with current
venue location would let a curator shed obligations by recalling capital after
admission.

Owner-confirmed 2026-09-10, the admission rule is:

```text
acceptedDeposit <= curatorLocalDepositCeiling - trackedAum
acceptedDeposit <= AUM supported by the live phi bond and lender bridge
acceptedDeposit <= immediate venue headroom + pre-authorized buffer headroom

otherwise: revert the entire deposit/allocation transaction
```

The same accepted amount must atomically become allocator principal,
`trackedAum`, APR exposure, bridge/bond minimum basis,
and 0%-interest carry coverage. It becomes lender-facing redemption and
avoidance weight only when the vault consumes Transmuter liquidity. The protocol
must never mint an intermediate
class of shares that is carry-covered but economically unsupported. An amount
accepted into the buffer remains fully counted; CDT above the buffer target is
rejected rather than accepted and hidden from AUM. Buffer headroom must be
computed from capital admitted before the attempted deposit, or from a curator
set absolute limit, so the incoming deposit cannot enlarge its own allowance.

The CuratorVault also needs a curator-controlled `depositsEnabled` switch and a
local total-deposit ceiling. Disabling or lowering the ceiling takes effect
immediately and affects only new deposits; withdrawals, redemption service,
recalls, settlement, and claims remain live. `maxDeposit` exposes the minimum of
the local ceiling, funded bond/bridge capacity, and immediate placement
capacity, and `_deposit` repeats the checks atomically. This bounds a mempool
race to the capacity the curator had already offered. Direct ERC-20 transfers
to the vault mint no shares, enter no protocol ledger, and affect none of these
limits.

After admission, `supportedAum` in this memo means exact allocator-authenticated
`trackedAum`. Moving accepted principal among a venue, `idleLedger`, and
`cdtBufferLedger` must not reduce its phi reserve, bridge floor, APR exposure,
or carry coverage. Separately, moving outstanding Transmuter exposure among
those locations must not change its redemption or matured-avoidance weight.
This location invariance prevents a
curator from recalling capital, lowering the bonded minimum, withdrawing the
released backing, and redeploying.

The owner resolved the Carry-index basis on 2026-09-10: accepted AUM does not
receive lender-facing weight merely because it was deposited. A Transmuter draw
adds full redemption exposure immediately and adds avoidance weight only as the
new exposure matures. The fixed `$5` floor still applies only to avoidance
discovery; it is not a redemption, solvency, or obligation floor.

This is a weight-injection problem, not a need to synchronously pull venue
yield. Every exposure mutation checkpoints the prior live exposure and matured
subset before changing them; the authenticated funded numerator changes only
when paired-asset venue yield actually settles. A forced venue crank would make
deposit, withdrawal, and liquidation recall depend on potentially expensive or
failing venue and conversion calls.

The accounting must keep three values distinct: exact AUM for immediate
obligations and solvency, live Transmuter exposure for immediate redemption,
and the matured subset stored in the avoidance tree. A new draw must not inherit
the vault's old avoidance weight. A closure reduces redemption exposure
immediately and caps matured avoidance weight at the remaining live exposure.
Which age lot a partial closure removes remains open.

“Maturation horizon” means only the age used to convert a new draw into eligible
avoidance weight. It is not a deposit lock, withdrawal delay, fee period, or
delay in protocol obligations or redemption assignment. The owner capped it at
seven days. The exact `H <= 7 days`, linear versus another bounded curve, and
partial-closure lot order remain open. Old exposure-time cannot season a later
draw, and a redraw after closure starts at age zero.

The bounded sensitivity sweep in
[`CS3-DISCOVERY-MATURATION-SIM.md`](./CS3-DISCOVERY-MATURATION-SIM.md) tests
horizons through seven days. It finds that maturation removes same-transaction
weight and scales short-hold influence by `t/H`, but every tested horizon reaches
full influence at `t = H`; the sweep does not select the exact production
duration or curve within the owner-set bound. Its
blended-rate rekey cases are conditional sensitivities rather than a model of
gain recognition or settlement.

## 2. Lender-exit guarantee and window recognition

### Primary design under owner review: curator-prefunded lender yield

The first objective is to preserve zero-interest borrower carry while ensuring
that a Transmuter lender who exits either receives all accrued lender yield or
retains an exact, fully backed claim to it. A CuratorVault liability against
future venue proceeds is insufficient: if the venue never realizes the expected
yield, `owedProtocol` has no asset with which to pay the lender.

The proposed guarantee therefore reserves curator-owned paired asset `Q`
(USDC in the current lane) before a
CuratorVault receives new outbound Transmuter capacity or curator performance-
fee eligibility:

```text
requiredYieldReserve = ceil(
    supportedAum * declaredProtocolRate * BRIDGE_HORIZON / YEAR
)

curator Q reserve   -> accrued lender yield -> Transmuter lender index
venue proceeds      -> replenish reserve
venue shortfall     -> consumes curator capital
```

Here, accrued lender yield means the protocol APR obligation created by the
CuratorVault's canonical `declaredProtocolRate`. A φ trip writes that declaration
up to the avoidance-rate snapshot; there is no separate effective-rate floor. It does not promise
all gross venue yield to Transmuter lenders. Gain above that obligation remains
subject to the confirmed protocol/curator/user split.

Owner-confirmed bridge timing (2026-09-09) uses a fourteen-day withdrawal lock
and sizing horizon. The same age is retained provisionally as an overdue signal:

```text
BRIDGE_WITHDRAWAL_DELAY = 14 days
UNSTAKE_EXECUTION_WINDOW = 2 days
BRIDGE_HORIZON = 14 days
BRIDGE_STALE_AFTER = 14 days
```

The first is the curator's withdrawal delay for posted bridge capital. The
two-day window begins when that delay matures. A withdrawal not completed in
that window relocks automatically and requires a new cooldown; the capital
remains bonded, bridge-usable, and exposed to applicable loss throughout the
cooldown and execution window. The second fourteen-day value sizes the live
floor. The third is a recovery and UI deadline. New
outbound Transmuter usage is disabled
immediately whenever liquid `bridgeAvailable` is below the live floor; a venue
receivable never counts as liquid backing. The 14-day mark does not add another
economic penalty, erase a receivable, confiscate earned fees, or change existing
deployed debt unless the owner later approves a separate consequence. Accrued
lender yield is distributed through
a cumulative per-tranche yield-per-share index. Every mint, transfer, and burn
checkpoints the lender. On exit the lender receives available `Q` immediately;
any unpaid amount remains as a per-user claim after the lender owns zero tranche
shares.

**Implemented dormant ownership substrate.** `SacrificeLedger` now contains a
policy-neutral paid-yield index keyed by `(asset, junior)` plus per-lender
ownership. Its `recordPaidLenderYield` and whole-native
`consumePaidLenderYield` hooks are `onlyTransmuter`, but Transmuter does not call
either hook yet; allocation and payout therefore remain intentionally
unreachable until a later activation. When activated, the upstream caller must
supply the asset, tranche side, and already-determined native amount. The ledger
chooses no rate, junior/senior split, source, maturity, grace, payment route, or
other funding policy, and it transfers no token
(`contracts/SacrificeLedger.sol:381-435`).

Allocation uses a split whole-native plus `1e36` fractional index. New entrants
anchor at the current split index and inherit no history. Every existing
transfer, exit, and draw hook materializes ownership before changing the share
mirror, so accrued ownership remains with the pre-change holder; materialized
whole-native claims and fractional remainders survive a tranche wipe and later
reentry (`contracts/SacrificeLedger.sol:283-332,480-570`). `mulDiv` plus
`mulmod` avoids an `amountNative * 1e36` intermediate, allowing an arbitrary
token-decimal domain and the full `uint256` native-amount range without a
scaled-amount cap. Each allocation divides independently: its division residue,
and the whole allocation when supply is zero, remain explicitly unallocated and
never migrate to later holders (`contracts/SacrificeLedger.sol:381-419,
577-641`; `test/LenderYieldLedger.t.sol:45-239`).

**Implemented dormant historical-interval allocator.**
`LenderYieldAllocationLedger` is a separate, per-vault, no-custody accounting
satellite for immutable lender-yield liabilities. Liability creation fixes
`juniorDue = floor(totalDue * 80 / 100)` and assigns the exact complement to
senior. Each installment computes the LF1 split from the cumulative funded
prefix, rather than rounding the installment independently, so one-shot and
partitioned funding end at the same tranche totals
(`contracts/vaults/LenderYieldAllocationLedger.sol:137-175,220-241`;
`test/LenderYieldAllocationLedger.t.sol:260-316`).

Each nonzero tranche delta becomes a historical share-time lot over the fixed
`[earningFrom, earningTo)` interval. Entitlement reads
`SacrificeLedger.totalShareSeconds` and `userShareSeconds`; current ownership
cannot replace that history, and the existing current-supply paid-yield index
above is not used for this allocation
(`contracts/vaults/LenderYieldAllocationLedger.sol:243-258,421-469`;
`test/LenderYieldAllocationLedger.t.sol:318-371`). Per-user realization is
bounded to 1–32 lots per call through a persistent cursor. Both lot indexes and
user accounts carry whole native units plus a `1e36` fraction. The irreducible
AR1 residue remains explicit as `unallocatedNative/unallocatedFraction`
(`contracts/vaults/LenderYieldAllocationLedger.sol:298-358,382-481`;
`test/LenderYieldAllocationLedger.t.sol:485-561`).

Liability-source replay and settlement-consumption replay are separate exact
identities. Conflicts and overfunding revert before another source credit can
be consumed (`contracts/vaults/LenderYieldAllocationLedger.sol:147-156,185-218,275-296,483-489`;
`test/LenderYieldAllocationLedger.t.sol:373-483`). The satellite has no token
custody, payout path, production caller, or production factory activation.
`trancheAsset` remains deliberately opaque because the production mapping from
an origin CuratorVault to a Transmuter tranche key is an explicit owner decision.
Production must also derive exactly one allocation from each canonical
vault-liability record. Accepting multiple freely keyed copies of one economic
liability would reapply the senior rounding complement. Funding activation must
add an authenticated aggregation or installment-cardinality rule as well:
native-atom installments otherwise create an unbounded permanent lot backlog
even though every individual materialization call is bounded.

### Carry-owned unstake execution windows

For this Carry build, the ordinary curator bond and lender bridge use their
fourteen-day cooldown followed by exactly a two-day execution window. Missing
the window makes withdrawal ineligible by timestamp without requiring a keeper
transaction; the assets remain in their bonded bucket and a new cooldown is
required. Permissionless cleanup may delete expired request storage, but cleanup
is not the security boundary.

The request snapshots its eligible amount and unlock time. Capital added later
does not inherit the existing cooldown. Balance reductions or slashes reduce
the executable amount. Partial withdrawals may use the remaining eligible
amount during the same two-day window; any remainder relocks at expiry. Capital
continues to bear its ordinary slash/loss exposure and rewards until actual
transfer. For curator bond and lender bridge withdrawals, execution additionally
recomputes the live AUM/rate-backed floor and caps the transfer to current excess.

Applying the two-day rule to non-Carry protocol exits is a separate Board task
and is outside this implementation slice. An external venue's asynchronous
request/claim lifecycle remains governed by that venue and the generic adapter
state machine; Membrane must not claim it can relock assets that have already
left its custody.

Owner direction now favors a separate paired-asset lender-yield bridge rather than a
sub-bucket of the ordinary curator bond. The ordinary bond must independently
satisfy the φ single-charge floor, Transmuter capacity, and any confirmed
realized-loss obligation. The bridge invariant is therefore:

```text
ordinaryBond >= phiAndTransmuterRequirement
termEligible = activeTerm && initialCommitment >= startupRequirement
bridgeReceivable = cumulativeBridgeAdvances - cumulativeBridgeRecoveries
withdrawableBridge = max(bridgeAvailable - liveBridgeMinimum, 0)
```

Unbonding, φ charges, venue-loss coverage, curator fees, and shareholder
withdrawals may not consume the yield bridge. A legitimate advance moves capital
from `bridgeAvailable` into a curator-owned `bridgeReceivable`. The receivable is
neither liquid nor withdrawable and cannot satisfy the live minimum for new
Transmuter use. `initialCommitment` remains the historical term-eligibility
record; legitimate bridge use does not claw back benefits or fees already earned.
Later source-linked venue yield automatically uses the settled
`CLAIM_REPAYMENT` route. It increases `bridgeAvailable`, restores the historical
BO1 owners' depleted physical claims pro rata, and reduces `bridgeDeficit`
without minting new shares. No curator action or routing toggle is required, so
a sufficient recovery can restore the live floor and reopen new Transmuter use
in the same transaction. Returned principal never repays a yield-bridge claim.
The UI must separately show liquid bridge availability, bridge receivables, and
realized bridge loss so later lenders can see how much immediate protection
remains.

There is no special bridge-closed state. Each newly accrued shortfall uses the
spendable balance first:

```text
bridgePaid = min(newShortfall, bridgeAvailable)
newBorrowerShortfall = newShortfall - bridgePaid
```

The second amount alone enters the prospective borrower index. A prior
`bridgeReceivable` never migrates into borrower debt. Replenishment can cover
later shortfalls prospectively. A bridge withdrawal remains subject to the
fourteen-day delay and must recheck live supported AUM at execution; after the
withdrawal, liquid `bridgeAvailable` must still be at least
`liveBridgeMinimum`. Outstanding receivables cannot be counted around this
floor. The matured request is executable for two days. On expiry it becomes
inert, the capital remains in the bridge, and a new fourteen-day cooldown is
required.

The guarantee is denominated in the paired asset `Q` because that is both the
lender's redemption asset and the lender-yield payment asset. Venue proceeds
and reward-sale proceeds reduce the `Q` reserve shortfall only after they are
realized in or converted to `Q`. They are not converted to CDT. Curator
performance fees remain limited to positive realized terminal-asset gain.

A 12-hour redemption-failure exclusion pauses new redemption assignment only.
It does not remove zero-interest treatment from protocol-recorded deployed debt.
The effective protocol APR and lender-yield obligation continue through the
exclusion, using bridge backing when settlement is delayed.

### Keeper-first settlement and bridge sizing

Permissionless keeper settlement should be built before sizing the bridge. It
can keep the ordinary unfunded interval short and make the bridge a timing
backstop rather than long-duration idle capital. Let `r` be the effective
protocol APR. The owner-confirmed fourteen-day startup floor is:

```text
ordinaryPhiLossBondFloor = ceil(proposedOrCurrentTrackedAum * MAX_PHI_WAD / WAD)
bridgeFloor = ceil(liveTransmuterRedemptionExposure * r * 14 days / YEAR)
startupFunding = bridgeFloor + conversionMargin
```

**Implemented live-exposure boundary.** The ordinary φ/loss bond remains sized
from proposed AUM during admission and current Registry `trackedAum` afterward.
The lender bridge is separate: its live floor uses Registry
`redemptionExposure`, the authoritative Transmuter exposure cache, rather than
total vault AUM (`contracts/CuratorRegistry.sol:826-842,1161-1176`;
`contracts/vaults/CuratorBondEscrow.sol:300-352`). AUM admission passes both the
proposed post-admission AUM and the current live exposure into one centralized
escrow coverage check. Thus idle or otherwise non-Transmuter capital increases
the ordinary bond requirement without creating a bridge requirement
(`contracts/CuratorRegistry.sol:828-838`;
`contracts/vaults/CuratorBondEscrow.sol:367-385`).

A draw first rounds the requested canonical CDT down to the exact amount
representable in the paired asset's native decimals, adds that amount to
cumulative drawn exposure net of prior retirement/redemption, and checks the
resulting post-draw exposure before pulling CDT or sending paired assets. The
Transmuter delegates the combined `(trackedAum, postDrawExposure)` gate to the
canonical escrow (`contracts/Transmuter.sol:2220-2247,2488-2506`). Sub-native
dust therefore creates no exposure. Repeated draws are checked cumulatively,
and a failed coverage check rolls back balances, counters, and Registry
exposure. Bridge withdrawal requests and matured executions remain capped by
the requester's claim and live `excessBridge()`, which recomputes the floor from
current `redemptionExposure`; a cooldown cannot reserve capital against a stale
lower floor (`contracts/vaults/CuratorBondEscrow.sol:231-273,420-443`).

| Verification obligation | Required property | Current evidence |
|---|---|---|
| `BRIDGE-LIVE-1` | At 0, 6, and 18 paired-asset decimals, native ceil conversion, dust exclusion, cumulative post-draw sizing, AUM admission, cooled withdrawal, and every insufficient-floor failure preserve `bond >= bondFloor(trackedAum)` and `bridge >= bridgeFloor(redemptionExposure)` atomically. | `test/CuratorBondGate.t.sol:188-237,275-303,374-510,668-736` |

The current bridge rate input remains Registry `declaredRate`
(`contracts/vaults/CuratorBondEscrow.sol:322-339`). The owner-directed bootstrap
and observed-funded-rate cutover described in §6.1 are still pending; this
live-exposure correction does not activate either policy.

Fourteen-day bridge examples, denominated in USDC for the current lane and
assuming no fee
receipts during the full interval:

| Protocol APR | Bridge / AUM | 100k AUM | 1m AUM | 10m AUM | 100m AUM |
|---:|---:|---:|---:|---:|---:|
| 0.5% | 0.01918% | 19.18 USDC | 191.78 USDC | 1,917.81 USDC | 19,178.08 USDC |
| 1% | 0.03836% | 38.36 USDC | 383.56 USDC | 3,835.62 USDC | 38,356.16 USDC |
| 3% | 0.11507% | 115.07 USDC | 1,150.68 USDC | 11,506.85 USDC | 115,068.49 USDC |
| 5% | 0.19178% | 191.78 USDC | 1,917.81 USDC | 19,178.08 USDC | 191,780.82 USDC |
| 10% | 0.38356% | 383.56 USDC | 3,835.62 USDC | 38,356.16 USDC | 383,561.64 USDC |

Keeper cadence determines how often the same bridge capital can be reused; it
does not lower the fourteen-day capacity floor.

The keeper earns only for a productive state transition: terminal assets or CDT
delivered, a cooldown successfully started, a matured cooldown claimed, or a
failure state recorded. For carry-owned positions, the bounty is a bounded
percentage of actual realized venue yield and is carved from curator economics.
There is no separate prefunded keeper-budget floor. It must not reduce protocol
or lender entitlement, depositor NAV, or returned principal. Direct user yield
intents remain a separate system with their existing user-selected keeper fee.

The curator has no reason to post optional idle capital by itself. The confirmed
positive incentive is that the startup commitment enables curator performance-
fee eligibility for its full term. Curator points are earned from actual revenue,
not from idle capital; the bridge only makes the curator eligible to participate
in the later points system. Legitimate bridge use does not stop either benefit.
When venue proceeds repay an advance, the amount actually received in or converted
to `Q` automatically reduces `bridgeReceivable` and increases `bridgeAvailable`.
It is a return of advanced curator capital, not a performance fee, and therefore
creates no affiliate claim, fee points, or second observed-payment credit. This
mandatory auto-refill is separate from the optional routing of funded curator
performance fees into protocol-recognized bonded buckets. Track gross fee
earned, bridge recovery, and bridge availability separately.

There is no separate "lender-yield ranking." The relevant ranking is the
CuratorVault's redemption ladder position. `observedFundedRate` uses only
authenticated venue-funded paired asset. A successful φ debit separately sets the
ladder-only `phiRankRate` to the avoidance snapshot, so
`redemptionRankRate = max(observedFundedRate, phiRankRate)`. The incident
correction moves the vault into the avoidance snapshot's rate band without
misreporting curator capital as venue yield. A declaration alone cannot assign
`phiRankRate`.
Bridge capital, borrower payment, donation, and late reimbursement cannot buy a
better ladder rank.

Keepers reduce ordinary delay but do not guarantee transaction inclusion, venue
callability, conversion output, or eventual auction settlement. A venue with no
hard settlement deadline can still use the adapter: the bridge advances only its
fixed committed amount and inherits the venue receivable. Block new outbound
Transmuter usage immediately whenever actual available `Q` is below the full live
`bridgeFloor`.
Refilling availability with fresh curator `Q` or routed funded fees does not
erase the bridge's venue receivable; later venue receipts still fund the
bridge automatically. Curator fees continue to accrue during restriction only
for fully venue-funded cycles; optionally routed funded fees may also cure the
bridge. Keep fee conversion, replenishment,
settlement, lender claims, and
existing zero-interest deployed debt active. Partial repayment consumes oldest
advances first. Partial bridge refills cannot reset their timestamps or re-enable
liquidity. This full-available-floor rule removes the need for a dust tolerance
and prevents a no-deadline venue receivable from permanently blocking a fully
recapitalized curator. The 14-day age remains a soft overdue signal for recovery
and UI unless the owner approves another consequence. Never erase the claim or
declare a loss merely because time elapsed.

Keeper mode is a curator toggle over rewards, not call permission:

```text
OPEN_IMMEDIATE -> any productive caller may earn the bounty immediately
SELF_PREFERRED -> curator/self-keeper gets a bounty-free grace period;
                  third-party bounty activates after the missed deadline
```

All state-changing recovery calls remain permissionless from the first block.
There is no curator-only mode. Excluding the curator or a registered self-keeper
address cannot prevent a curator-controlled Sybil from winning a public bounty.
The accounting must therefore remain safe when the curator is the winning
keeper: objective work formation, stable payment identity, the immutable
work-root budget, and cumulative source-lot limits bound that behavior.

Cooldown venues normally require two keeper actions: initiate the request, then
claim after maturity. Production precedent supports asynchronous execution when
the compensation is escrowed or otherwise made solvent before work; it does not
support asking the starter to float gas against an unknown future yield receipt.
The owner selected an optional, separate curator-funded keeper execution reserve
for both calls (protocol owner decision 2026-09-09). It is segregated from the
lender-yield bridge. A curator who leaves it disabled accepts self-servicing or
slower public execution. The reserve pays or secures each bounded reward when its productive transition
occurs. Fee-derived replenishment and later reimbursement are cumulatively
charged once against the source realized-yield lot's keeper allowance. The
owner accepted the Astra-revised work-root, rising-quote, stage-budget, and
voluntary-supplement policy on 2026-09-14;
`docs/CS3-KEEPER-BOUNTY-STRESS-TEST.md` records its exact boundaries.

The finalizer's fee-derived reward can be funded when actual yield arrives,
subject to both its stage maximum and the source lot's remaining cumulative
500-bps allowance. An auction
re-kick may also earn a bounded reward because it advances recovery without
giving the caller trading profit. An auction taker already earns the market
spread and receives no keeper bounty. Cumulative reward accounting, with the
final delta receiving any rounding remainder, prevents partial receipts from
overpaying. If realized yield is zero and no protocol-required principal recovery
action exists, no keeper task or percentage reward is needed.

Primary-source benchmark (researched 2026-09-09):

| System | Caller/keeper compensation | Payment timing |
|---|---:|---|
| [Beefy](https://docs.beefy.finance/developer-documentation/strategy-contract#harvest) | 0.05%-0.5% of harvested yield | immediate from realized harvest |
| [Convex](https://github.com/convex-eth/platform/blob/main/contracts/contracts/Booster.sol) | 0.5% default; 0.1%-1% allowed | immediate from harvested CRV |
| [Aura](https://github.com/aurafinance/convex-platform/blob/e7c23cf/contracts/contracts/Booster.sol) | 0.5% default; 0.1%-1% allowed | immediate from harvested BAL |
| [Pancake Auto CAKE](https://github.com/pancakeswap/pancake-smart-contracts/blob/master/projects/cake-vault/contracts/CakeVault.sol) | 0.25% contract default; capped at 1% | immediate from harvested CAKE |

The evidenced gross-yield band is 0.05%-0.5%, with 0.5% a common default for
simple synchronous reward claims. The earlier 0.25% default recommendation is
withdrawn: it was not tested against historical Ethereum gas or this design's
two-call async path. At reward rate `k`, a keeper breaks even only when realized
yield is at least `gasCost / k`: 2,000x gas cost at 0.05%, 1,000x at 0.1%, 400x
at 0.25%, and 200x at 0.5%. No production percentage should be selected until
the harness pins initiation and finalization gas independently and together.

The UI recommends keeper terms from expected yield per cycle and measured
multi-call gas. The percentage base remains gross actual realized venue yield,
with a cumulative 500-bps ceiling. The later KP1 ruling supersedes the earlier
separate user-funded and curator-sponsored modes: productive keeper cost uses
current gross curator fee before the affiliate split, then the current user-yield
remainder. Lender/protocol-priority funding and principal are never keeper
sources. The optional reserve and curator-fee routing handle asynchronous calls
under the separate stage-budget rules.

An archive-node history of every post-London Ethereum block reports median
base fees of 81.04, 22.44, 22.07, 10.30, 0.553, and 0.109 gwei for 2021 through
2026 YTD; the corresponding p90 values are 150.95, 94.29, 50.06, 37.05, 4.59,
and 0.442 gwei. Base fee excludes the priority tip. Current sub-gwei conditions
therefore cannot anchor a permanent keeper parameter. The owner accepts delayed
execution during fee peaks when regular economical cycling keeps withdrawals
healthy (protocol owner decision 2026-09-09). Size and test the ordinary cycle
against historical 25-100 gwei conditions; do not subsidize rare peaks by
default. Source and method:
[GriffNode archive-node dataset](https://learn.griffnode.com/research/crypto-transaction-fees)
and [EIP-1559](https://eips.ethereum.org/EIPS/eip-1559).

[GMX](https://docs.gmx.io/docs/api/contracts/fees/) requires an execution-fee
escrow when an asynchronous request is created, and
[Synthetix V3](https://github.com/Synthetixio/synthetix-v3/blob/main/markets/spot-market/README.md)
escrows order assets and configures a settlement reward before later settlement.
[ERC-7540](https://eips.ethereum.org/EIPS/eip-7540) provides the reusable
`Pending -> Claimable -> Claimed` request shape but does not standardize keeper
economics. These sources support bridged or escrowed async compensation; they do
not support an unsecured IOU whose amount depends on unknown future yield.

There are two claim owners. When the bridge pays a lender in full, the lender's
claim is extinguished and the curator-owned bridge records the venue receivable.
When the bridge pays only part, the lender retains the unpaid claim and the
bridge records a receivable for only its advance. While pending, that receivable
is non-liquid. Later terminal receipts pay the lender's unpaid claim first, then
automatically reduce `bridgeReceivable` and refill `bridgeAvailable`, then enter
the ordinary realized-yield split. Every bridge payment
transfers claim ownership atomically so one unit cannot be collected twice.

### 2.1 Confirmed keeper/bridge boundaries and remaining parameters

The liveness and exact-once harness is green for current vault behavior. The
owner has now confirmed these production boundaries:

1. **Immediate bridge gate.** A post-action state may use new outbound
   Transmuter liquidity only when liquid `bridgeAvailable` meets the full live
   floor for the resulting supported AUM and declared protocol APR. A fully refilled
   bridge passes this gate even while it owns an older venue receivable; that
   receivable remains collectible and cannot receive duplicate observed-rate or
   points credit.
2. **Optional two-call execution reserve.** For carry-owned positions, keeper
   compensation is a curator-selected percentage of actual realized venue yield.
   A separate curator-funded reserve may pay both async initiation and
   finalization; the lender-yield bridge may not fund keeper compensation.
3. **Exact-once reward basis.** Rewardable yield and keeper compensation are
   cumulative. `newReward = cumulativeRewardTarget - alreadyCredited`, so
   splitting one receipt into many receipts or requests cannot increase total
   compensation. Only authenticated vault/protocol demand creates an async exit;
   keepers advance that exit. Cancellation preserves partial receipts and the
   unretired basis.
4. **Contained-vault accounting.** The outer CuratorVault accounts for keeper
   work caused by DeploymentVault positions it owns. Under KP1, productive cost
   consumes current gross curator fee before the affiliate split and then current
   user-yield remainder. Direct user yield intents remain separate and retain
   their existing user-selected fee. Async START, locked FINALIZE, and separately
   funded REKICK stages use the optional reserve without changing this economic
   source order.

Every external venue call in this layer also needs a measured call-gas cap and
post-call reserve so a 63/64 gas consumer cannot prevent failure recording or
reward accounting. This is an implementation safety requirement rather than a
new economic choice.

The owner-confirmed risk order is:

```text
venue timing / lock         -> lender bridge fronts yield; lenders stay whole
realized venue principal loss -> curator ordinary bond absorbs first
loss beyond curator backing -> CuratorVault depositor NAV
deployed borrower principal -> zero borrower interest throughout
```

A lock is not a realized loss. Bridge capital advanced during a lock becomes a
receivable against later venue proceeds. Realized loss requires terminal receipt
evidence or the curator's explicit assumption of the unresolved venue claim.

### Fallback only: declared borrower APR

Borrower interest is a fallback only if the lender-exit guarantee above cannot
be made strong enough. Rebalancing or automatically closing negative-carry
positions is part of that same fallback lane; it is not the primary source of
lender safety.

If the fallback is selected, covered debt would accrue borrower interest equal
to the CuratorVault's declared rate. The economic flows would become:

```text
covered debt * CuratorVault declared APR -> Cdp pending interest -> protocol
uncovered debt * adaptive/avoidance APR  -> Cdp pending interest -> protocol
venue yield                              -> vault shareholders
curator compensation                     -> newly minted vault shares
```

That fallback removes the protocol APR allowance, gain-capped protocol settlement,
`owedProtocol`, paired-asset funding, observed-payment accounting, and
the protocol-first liquidity pull. Collected Cdp interest already reaches the
RevenueDistributor. It is nevertheless an economic change: interest increases
borrower debt and liquidation exposure even when the venue produces no yield;
protocol revenue becomes collectible when debt is repaid and may be cancelled
with bad debt instead of arriving as periodic venue cash flow.

The following mechanisms remain required:

- a cumulative per-vault rate index checkpointed whenever declared/effective
  rate changes, so a curator cannot reprice an already elapsed interval;
- pricing only the debt slice covered by contributed vault principal, so a
  dust deposit cannot reprice an entire position;
- either one pricing vault per position or explicit indexed weighting across
  several vaults with different rates;
- separation of recalled principal from accrued interest, because the current
  liquidation recall path settles revenue accounting and then burns the entire
  recalled CDT amount;
- an explicit rule for whether SystemDiscounts reduce the CuratorVault-declared
  borrower rate; and
- curator fee-share bookkeeping that creates no deposited principal, tracked
  AUM, or debt-rate coverage.

Curator share minting does not itself define the fee base. Two economically
different choices remain for owner confirmation:

1. A performance fee on positive realized venue gain. This preserves the prior
   user-first rule but still requires the realized-proceeds accounting in this
   memo. It removes cash funding and beneficiary claim records, not gain
   measurement.
2. A time-based management fee on vault AUM. This avoids gain measurement but
   dilutes depositors during flat-yield and loss periods and can therefore
   consume principal.

Minting shares from a marked `convertToAssets` gain is rejected: a false venue
quote could mint curator ownership that later redeems honest principal. For an
asset-valued fee `F`, pre-mint assets `A`, supply `S`, and ERC-4626 virtual share
constant `V`, the share mint must gross up for its own dilution:

```text
feeShares = floor(F * (S + V) / (A + 1 - F))
```

Computing `convertToShares(F)` before minting underpays the intended fee. Fee
shares also participate pro rata in later vault gains and losses, which changes
the previous ruling that funded curator fees never shrink. Former curators and
affiliates naturally retain shares already minted to them, but every curator,
affiliate, and fee-rate change must first crystallize the preceding interval.

The existing CuratorAllocator mirrors each depositor's share balance and will
reject a burn of directly minted fee shares. Integration therefore needs an
authenticated fee-mint callback that credits shares with zero principal and
zero AUM. Recall, redemption, deposit, mint, withdraw, and redeem paths must
also crystallize or preview pending dilution before calculating user output.

Venue reward-token claims and non-transferable point recovery remain separate
work. Transferable rewards need adapter-specific balance-delta claim and
conversion hooks. Non-transferable venue points need time-weighted attribution
to the users whose pooled shares generated them.

For one settlement window, all values are in the vault asset's smallest unit:

```text
G = max(shareholderAssetsBefore - lastSettledAssets, 0)
A = checkpointed APR allowance
P = min(A, G)
C = min(floor(G * curatorFeeWad / 1e18), G - P)
U = G - P - C
```

`P` is the newly recognized protocol obligation, `C` is the newly recognized
gross curator obligation, and `U` is the user remainder. The load-bearing
identity is exact integer subtraction:

```text
P + C + U = G
P + C <= G
U >= 0
```

This is an amount cap, not an APR ceiling. If the time-proportional APR
allowance exceeds realized gain, the protocol may recognize the entire gain but
must not reach principal. Unconsumed APR allowance continues under the existing
carry ruling.

The formula above determines the economic split from realized gain. Funding and
claimability use a separate senior waterfall:

```text
venueProtocolFunded = min(realizedVenueYield, protocolDue)

if venueProtocolFunded < protocolDue:
    curatorFeePaid = 0
    keeperPaidFromYield = 0
    bridgePaid = min(protocolDue - venueProtocolFunded, bridgeAvailable)
    newBorrowerShortfall = protocolDue - venueProtocolFunded - bridgePaid
```

A bridge advance makes lenders liquid but does not pretend that the venue funded
the protocol leg and therefore cannot fund or release a curator fee. When gross
realized yield is itself less than the protocol obligation, `P = G` leaves no
post-protocol remainder and `C = 0`. When sufficient realized gain supports `C`
but venue illiquidity prevents delivery of `P`, the beneficiary-versioned
`owedCurator` lot may be recognized but remains strictly unfunded and
unclaimable. Automatic recovery repays the bridge/protocol leg first; only then
may the supported junior lot be funded. A later loss can still shrink that
unfunded lot under the newest-fee-first cancellation rule. A productive keeper
may be paid from the separate curator-funded execution reserve; underfunded
venue yield and the lender-yield bridge cannot fund that reward. Prior bridge
receivables remain separate.

The implemented φ-debt guard is narrower than this complete waterfall. At the
entry to `recognizeGainFees`, the vault reads Registry `owedPhi(vault)` and,
while it is nonzero, returns before curator-fee multiplication, affiliate
splitting, fractional-remainder mutation, points awards, or creation of a new
funded or unfunded fee lot (`contracts/vaults/CuratorIncentiveFacet.sol:310-334`).
Clearing the debt re-enables recognition only for later gains: suppressed gain
and suppressed fractional carry do not resurrect. Fee lots funded before the
debt arose remain pull-claimable by their historical curator and affiliate.
Because the Registry read is an ordinary external call, a failed read reverts
and atomically rolls back settlement (`test/CuratorVaultIncentivesIntegration.t.sol:954-1055`).

This guard does **not** divert the would-be curator economics to `owedPhi`, and
it does **not** pause `fundFees` from funding fee lots that were already
unfunded. Those are separate Stage-5 waterfall requirements and remain pending.

An affiliate is a subdivision of `C`, never an additional charge. Any fee
sacrifice reduces the beneficiary's net curator claim and returns the sacrificed
amount to shareholder backing. The harness must distinguish gross `C`, net
beneficiary obligations, and sacrifice rather than hiding rounding in a broad
tolerance.

Carry-keeper compensation sourced from realized yield uses one cumulative cap:

```text
keeperYieldCap = floor(cumulativeRealizedYield * keeperBps / 10_000)
newFeeFundedAllowance = keeperYieldCap - feeDerivedAlreadyCharged

keeperFromCurator = min(productiveReward, currentGrossCuratorFee)
keeperRemainder = productiveReward - keeperFromCurator
keeperFromUser = min(keeperRemainder, currentUserYieldRemainder)

curatorEconomicsAfterKeeper = currentGrossCuratorFee - keeperFromCurator
affiliateClaim = floor(curatorEconomicsAfterKeeper * affiliateBps / 10_000)
curatorClaim = curatorEconomicsAfterKeeper - affiliateClaim
```

The cumulative subtraction makes the source allowance independent of receipt
count and assigns every rounding remainder at most once. Fee routing into the
reserve, direct yield-funded payment, and later reimbursement all increase the
same `feeDerivedAlreadyCharged`; one unit cannot use the allowance twice.
Compensation cannot be recognized from a venue mark, expected yield, returned
principal, protocol/lender entitlement, or depositor backing. If current curator
and user yield cannot fund the target, the reward shrinks unless the separate
reserve supplies the difference. Any reserve-funded amount above the remaining
yield allowance remains curator/sponsor operating cost. (KP1 and K2 protocol
owner decisions 2026-09-14)

## 3. Liability recognition before liquidity

Recognition and payment are separate. A lack of instant venue liquidity must
not forgive an amount already removed from the user remainder:

```text
protocolDue = oldOwedProtocol + P
curatorDue  = oldOwedCurator  + Cnet

available -> protocolDue first
          -> curatorDue only after owedProtocol == 0
          -> remaining liquidity stays shareholder backing
```

Owner ruling 2026-09-09: add `owedCurator`. It is strictly junior to the entire
protocol obligation. No historical or current curator amount may be funded or
released until all old and current protocol obligations are paid.
A partial curator payment leaves the exact remainder in `owedCurator`.

Both liabilities must be excluded from shareholder NAV as soon as they are
recognized. Otherwise an exit or redemption can distribute assets that already
belong to the protocol or curator. The horizon identities are:

```text
protocolRecognized = protocolPaid + owedProtocol
                   + protocolCancelled
curatorRecognized  = curatorFunded + owedCurator
                   + curatorSacrificed + curatorCancelled
```

adjusted only for explicitly modelled opening balances. Paying old arrears in a
zero-gain transaction is settlement of an existing liability, not a new charge.

`owedProtocol` and `owedCurator` remain contingent on the gain that supported
them at recognition. If that gain disappears before either fee is physically
funded, the unfunded obligations shrink. Cancellation order between the
protocol and curator legs is still an owner decision. Owner ruling 2026-09-09:
a cancelled protocol obligation is permanently forgiven. Its consumed APR
allowance is not restored as a catch-up claim against later yield; new periods
continue accruing new allowance normally.

Retaining the pre-loss high-water baseline through a transient mark decline
would make recovery restore user value before any new fee recognition.

The baseline must distinguish a transient mark decline from a crystallized
principal loss. Permanently retaining the old baseline after a true capital
loss could suspend protocol and curator payment for years while ordinary yield
refills the loss. Current direction: preserve the baseline through unrealized
marks, but after a venue loss is durably realized, bond compensation is applied
and unsupported unfunded fees are cancelled, reset the baseline to the
resulting shareholder NAV. That makes later yield chargeable without treating a
mere price recovery as new yield. Exact ordering and valuation remain
owner-confirmation pending.

CuratorVault's per-venue deposited-principal ledger provides a concrete event
boundary: a mark decline while shares remain held does not crystallize a loss;
burning venue shares for less than their pro-rata recorded principal does. A
generic ERC-4626 quote cannot further distinguish depeg recovery, ordinary
yield, token appreciation, or converted rewards while impaired shares remain
held. Any finer classification requires an adapter-reported principal/PnL
interface or oracle-valued venue accounting.

The current ledger is denominated in native vault-asset units. If a stablecoin
drops from $1.00 to $0.80 while the vault and venue still report the same token
units, CuratorVault sees neither a mark decline nor a realized loss. That price
move should not itself become fee-bearing yield, but it can be an economic loss
for depositors and reduce the CDT obtained when fees are converted. Keep these
lanes separate:

- fee recognition needs native-unit income or adapter-reported realized yield
  and reward proceeds; and
- solvency, bond coverage, and UX may need oracle-valued economic PnL.

Whether curator bond covers an underlying-asset depeg remains an owner policy
decision. Generic ERC-4626 accounting does not provide that protection today,
and depeg status is not the carry gate.

### 3.1 Carry capability is realized-yield measurability

Owner correction 2026-09-09: a speculative or volatile venue may use the carry
infrastructure when the protocol can accurately measure received yield,
enforce the APR-based protocol cost against that yield, and fund the protocol
leg in the Transmuter's paired asset. A stable venue that cannot do so belongs in the recall-only
lane. The gate is accounting capability, not a trusted stable/volatile label.

A carry-capable adapter must provide or permit the vault to verify:

- bounded liquidation recall and redemption service;
- principal retired in each realization;
- actual assets and reward proceeds received, measured by balance deltas rather
  than trusted return values;
- realized yield separated from returned principal and market-price movement;
- protocol-first fee reservation and funding during harvest and every exit; and
- an explicit conversion route that delivers the measured protocol amount in
  paired asset `Q` without passing through the CDT borrower-repayment lane.

For an asset-denominated venue withdrawal, the existing principal ledger gives
a candidate trustless split:

```text
realizedYield = max(receivedAssets - retiredPrincipalBasis, 0)
realizedLoss  = max(retiredPrincipalBasis - receivedAssets, 0)
```

Transferable incentive tokens add only their measured net conversion proceeds
to realized yield. Holding the same number of volatile or depegged asset units
does not create yield merely because their market price changes. If an adapter
cannot expose or support this accounting, the deployment remains normal-
interest, liquidation-recallable, and non-redeemable.

The current global high-water formula recognizes marked `convertToAssets`
growth before assets are received. It therefore is not yet sufficient evidence
that speculative venues can be charged correctly. Production integration must
test realized withdrawal/harvest accounting, reward conversion, partial
realization, and fee funding before classifying an adapter as carry-capable.

### 3.2 Principal basis and yield are separate quantities

Owner direction 2026-09-09, denomination corrected 2026-09-10: the APR base and
gain accounting are denominated in each venue's underlying accounting asset,
not CDT and not the venue receipt share. After the protocol leg is identified
and funded in that native unit, it remains in or is converted to paired asset
`Q`. The actual authenticated `Q` received is the payment and observed-rate
signal; a CDT oracle valuation does not decide whether the venue earned yield.

`principalBasis` is the amount of native accounting assets allocated to the
venue. It increases when more principal is supplied and decreases when
principal is retired. It does not increase merely because a receipt-token
balance or exchange rate increases. The APR allowance is a separate
time-weighted accumulator:

```text
allowanceNative += integral(principalBasis(t) * protocolApr * dt / YEAR)
```

The yield signal depends on the venue's receipt-token shape, but every shape
must resolve to the same native accounting asset:

- rebasing receipt token: the receipt-token balance grows;
- exchange-rate share: share count stays fixed while `convertToAssets(shares)`
  or an equivalent assets-per-share measure grows; and
- external incentives: separately claimed reward balances are converted and
  counted from actual net proceeds.

USDe and sUSDe are the concrete constant-share example. Plain USDe does not
itself accrue holder yield. sUSDe is an ERC-4626 share: USDe rewards enter its
staking contract, vest into `totalAssets`, and increase the USDe claim per
sUSDe while the holder's sUSDe balance can remain unchanged. The local sUSDe
adapter already marks the position as
`previewRedeem(sUsde.balanceOf(vault))`; a principal-balance-growth test would
therefore miss the very yield this adapter is intended to collect.

Nested share venues require recursive unwrapping to a terminal accounting
asset. If an outer vault is denominated in sUSDe, measuring only the outer
vault's sUSDe units still misses the rising USDe claim inside sUSDe. The adapter
must compose the share conversions and ultimately realize the terminal asset
(USDe in this example). If it cannot do that with bounded, balance-delta-checked
calls, the nested venue cannot support generic carry accounting.

For accounting, keep at least these venue-native quantities distinct:

```text
principalBasis         // protected deployed cost basis
receiptUnits           // shares or rebasing receipt-token units held
verifiedClaimNative    // current native-asset claim on those receipt units
actualReceivedNative   // balance delta from a withdrawal, redeem, or harvest
```

`verifiedClaimNative - principalBasis` is a marked surplus. It can support NAV
and size a realization attempt, but an arbitrary venue's `convertToAssets`
return is not by itself a funded fee. A carry-capable adapter must make the
surplus withdrawable and measure the actual native assets received. The funded
protocol amount is capped by actual received liquidity and by the remaining
gain above protected principal.

This prevents the two generic gaming cases:

- a constant share count cannot hide exchange-rate yield; and
- a fabricated exchange-rate quote cannot alone create a payable fee or permit
  principal extraction.

A separate rewards hook must measure claimed token balance deltas and actual
conversion proceeds. The shipped deployment adapters currently inherit the
empty `_claimRewards()` default, so reward-token income is not yet covered by
production accounting.

Partial realizations need one explicit attribution rule. Pro-rata cost-basis
retirement is conventional, but it recognizes only a proportional slice of
embedded yield when a small number of appreciated shares is redeemed. A
principal-floor realization can instead treat received assets as yield to the
extent the post-action verified native claim still covers the full remaining
principal basis. The protocol owner must confirm that choice before production
integration; tests must then cover both long/short APR windows and partial
share redemptions under that exact rule.

The principal-floor alternative has a larger adversarial surface because it
depends on the post-withdrawal mark. A venue that inflates the remaining claim
can make returned principal appear to be yield. The current recommendation,
pending owner confirmation, is therefore pro-rata native basis retirement with
rounding toward faster basis retirement (or an exact carried remainder):

```text
retiredBasisNative =
    fullExit ? principalBasisNative
             : ceil(principalBasisNative * receiptUnitsBurned
                    / receiptUnitsBefore)

realizedYieldNative =
    max(actualReceivedNative + netRewardProceedsNative
        - retiredBasisNative, 0)

realizedLossNative =
    max(retiredBasisNative
        - actualReceivedNative - netRewardProceedsNative, 0)
```

This realizes a proportional slice of share-price gain on a partial redemption.
It does not require share count to grow: fixed sUSDe or Yearn shares still
produce positive realized yield because each burned share returns more native
assets than its retired basis. Realizing all embedded gain without retiring
the full position may require an adapter-specific harvest primitive; a generic
ERC-4626 withdrawal cannot safely relabel the withdrawn shares as pure yield.

### 3.3 Current marked-gain settlement is unsafe for this rule

The production draft currently computes `gain` from global marked
`totalAssets`, whose venue component trusts each venue wrapper's
`convertToAssets`. It then consumes APR allowance and recognizes protocol and
curator liabilities before the withdrawal path proves what native assets were
received. Balance-delta withdrawal prevents a fictitious transfer from being
recorded as paid, but it does not undo the allowance consumption or contingent
liabilities created from the false mark.

```text
100 native principal
  -> venue quotes 200 through convertToAssets
  -> settlement recognizes 100 marked gain
  -> venue returns 10 actual principal and burns receipt units
  -> protocol can be paid 10 from principal
  -> quote falls to 90; allowance was consumed and users lost principal
```

Therefore a marked claim may size a withdrawal attempt and inform UI, but it
must not consume APR allowance, create fee liabilities, or fund a payment.
Recognition must be driven by actual native proceeds minus retired native
basis. This rule also applies when `convertToAssets` and `previewRedeem` agree;
a malicious venue can inflate both consistently or move them slowly inside an
oracle growth clamp.

The production test matrix must include:

- false and slowly inflated share quotes create no fee, arrears, allowance
  consumption, or principal loss;
- returned principal without positive realized proceeds creates no fee;
- fixed-share sUSDe/Yearn appreciation realizes the correct proportional gain;
- Aave-style rebasing receipt units realize correctly on withdrawal;
- split partial withdrawals equal one full exit, including rounding carry;
- claimed reward amounts are derived from token balance deltas, and failed
  conversion cannot create funded fees; and
- cumulative funded protocol and curator fees never exceed cumulative positive
  native proceeds after retired principal.

### 3.4 Nested fixed-share venues and realization risk

Generic one-layer accounting stops at the direct venue asset. For this stack:

```text
CuratorVault basis = sUSDe
  -> outer ERC-4626 shares
       -> sUSDe
            -> USDe
```

the direct ledger can measure outer shares burned and sUSDe received, but it
cannot recognize the changing USDe claim inside each sUSDe. Returning the same
sUSDe units produces zero direct-layer gain or loss even if the terminal USDe
claim changed materially.

A carry-grade composed adapter must instead present the terminal asset to the
CuratorVault:

```text
CuratorVault basis = USDe
  -> composed adapter shares (asset = USDe)
       -> outer shares -> sUSDe -> USDe
```

The adapter performs every inner wrap and unwrap, while CuratorVault measures
its own terminal-asset balance delta and direct adapter shares burned. Every
view or returned amount remains advisory.

Under the proposed prefunded lender-yield guarantee, risk is allocated as
follows:

- vault shareholders own embedded unrealized yield and bear cooldown, unwind,
  slippage, and residual capital-loss risk;
- protocol/Transmuter lenders receive accrued yield on exit or retain an exact
  paired-asset claim backed by the segregated curator reserve;
- the curator receives no performance fee until realization and bears the
  venue-yield timing and shortfall risk through that reserve, plus the intended
  bond slash for measured terminal-principal loss; and
- borrowers retain zero-interest treatment while principal remains deployed, so
  they do not bear venue underperformance.

Failure to realize all embedded yield on a partial exit consumes or delays
replenishment of curator reserve; it does not remove an exiting lender's claim.
Failure to exit at all remains shareholder liquidity/capital risk. The current
allocation-loss slash still incorrectly routes to RevenueDistributor instead of
restoring the impaired vault and must be corrected separately.

DeploymentVault instances are creator-owned UUPS proxies with a fixed two-day
announce delay unless upgrades were permanently renounced. CuratorVaults are
constructor-deployed and immutable. Existing unrenounced DeploymentVaults can
technically receive richer realization tooling, but existing CuratorVaults
cannot consume a new interface without a new CuratorVault template and user
migration.

The recommended tooling shape, pending owner approval, is a versioned terminal-
realization adapter with:

- immutable `terminalAccountingAsset` and unwrap-path commitment;
- synchronous `realize` returning terminal assets;
- asynchronous request/claim for cooldown venues, with basis reserved at
  request and classified only from the claim balance delta;
- a complete unwind -> measure -> fee waterfall -> redeposit fallback that can
  realize all fixed-share gain without trusting a remaining mark; and
- an optional venue-native harvest path when the venue can emit terminal yield
  without retiring principal.

Carry eligibility must not rely on a creator-upgradeable implementation whose
factory identity survives code changes. New carry-grade adapters should be
immutable or have upgrades permanently renounced, then be admitted by code
provenance and mechanically checked immutable path/capability commitments. The
factory may publish parallel implementation versions, while CuratorVault cap
lowering, unwind, timelocked cap raising, and queue replacement provide the
migration path without a permissioned venue-address registry.

### 3.5 Flex compatibility

Flex can be a carry venue through the durable generic asynchronous adapter with
a bounded Flex venue hook. Its live lender product uses ERC-4626 shares whose
value rises, but a withdrawal
that exceeds idle liquidity can burn the shares and redirect later Dutch-auction
proceeds to a fixed receiver. The ordinary same-transaction ERC-4626 balance
delta therefore sees only the immediately liquid amount. Treating that delta as
final would misclassify pending proceeds as loss and could later misclassify the
auction receipt as yield. Flex documents both the [ERC-4626 lender/curated-vault
shape](https://flexmeow.com/docs) and the asynchronous auction exit.

The required adapter flow is:

```text
burn Flex shares
  -> immediate terminal assets
  -> persistent auction receivable owned by adapter
       -> later terminal-asset receipts
            -> retire reserved basis
            -> classify final yield/loss
```

Pending auction claims are excluded from instant liquidity and synchronous
liquidation recall, but remain part of the venue position. The lender-yield
reserve above absorbs the timing risk. A direct Flex Lender adapter is cleaner
than depositing through the mutable multi-strategy Curated Vault because it
pins one market and avoids another allocation layer. The generic ERC-4626
adapter remains suitable only for Flex's immediately withdrawable portion.

### 3.6 Development task: durable generic asynchronous adapter

Build one ownerless asynchronous DeploymentVault factory template. Do not add a
second adapter-core custodian. The DeploymentVault that deposited into the venue
already owns the venue shares and is the venue-native request owner/controller.
Its immutable accounting component records principal basis, pending request
identity, terminal receipts, bridge receivables, and fee classification.
Venue-specific execution hooks may translate only a bounded set of native
operations; they may not choose custody, beneficiaries, valuations, or arbitrary
calldata.

**Settled custody and migration boundary (2026-09-14):** no production
asynchronous DeploymentVault exists yet. The synchronous
`DeploymentVault4626` already demonstrates the intended single custody boundary:
it receives the external venue shares on deposit and names itself as owner and
receiver on withdrawal. `AsyncExitLedger` is a dormant no-custody fact ledger,
and `AsyncAdapterDescriptor` is dormant no-custody conformance evidence. Neither
is constructed or called by a production asynchronous vault or venue path.

For a simple request/finalize venue, START asks the venue to lock or burn the
DeploymentVault's shares and records the venue request ID. No protocol
intermediate asset or second custodian is created. FINALIZE is permissionless:
the keeper triggers the venue claim, while the fixed beneficiary is the
DeploymentVault or, where the venue supports it and exact settlement remains
atomic, the CuratorVault. If the DeploymentVault receives the paired asset, it
measures and accounts for the balance delta in that same finalization call; this
is not a separate keeper-controlled custody stage. A venue that actually returns
an in-kind intermediate asset requires an explicitly separate capability/version
rather than making intermediates part of the base two-call path.

Migration between immutable DeploymentVault versions means drain and redeploy,
not an in-place upgrade. Stop new allocation to V1 and leave it live in exit-only mode.
Immediately liquid value may settle through the CuratorVault and then enter V2;
an unresolved asynchronous request remains in V1 until V1 receives and accounts
for its terminal assets. After settlement, the CuratorVault may allocate the
released value to V2. A generic state-only transfer of a pending claim is unsafe
because it does not move or prove custody of the venue's actual withdrawal right.
An adapter-specific transfer is admissible only if the venue exposes a
transferable claim and one atomic path proves claim custody, exact basis, external
identity, beneficiary continuity, and replay closure.

A new venue that fits a frozen generic family can use a new ownerless direct
instance of that family's immutable factory. The factory contains the audited
creation code and accepts venue configuration permissionlessly within the
family's fixed validation boundary. It has no implementation registry, proxy,
clone delegation, `delegatecall`, upgrade slot, owner, or later freeze step.
Factory provenance therefore proves the child's executable code as well as its
configuration. A genuinely new executable implementation requires a new
immutable factory/protocol generation and voluntary drain-and-redeploy
migration; an existing CuratorVault never admits unknown future code through a
privileged registry. (protocol owner decision 2026-09-14)

The current `DeploymentVaultFactory` does not satisfy that provenance rule:
`registerImplementation` is owner-only and mutable, and `createVault` deploys an
ERC-1967 proxy before freezing upgrades and renouncing instance ownership.
Freezing each instance prevents later instance upgrades, but the proxy runtime
codehash still does not identify delegated logic. Production must replace this
shape with direct immutable family factories before activating generic venue
admission. (verified code mismatch against protocol owner decision 2026-09-14)

**Implemented direct-family provenance foundation (dormant, 2026-09-15).**
`DirectVenueFamilyFactory` is one permissionless, ownerless factory for one
constructor-fixed `(familyId, familyVersion, capabilities,
finalityProfileHash)` tuple. `createBinding` embeds
`DirectVenueFamilyBinding.creationCode` directly in the factory, derives its
CREATE2 salt from the semantic configuration hash, deploys the child without a
proxy or clone, and records the configuration mapping and deployed runtime
codehash only after the constructor succeeds
(`contracts/vaults/DirectVenueFamilyFactory.sol:7-25,37-76,79-130`). The child
constructor fixes its creating factory, family facts, venue, terminal asset,
optional intermediate and bridge assets, capabilities, finality profile, and
configuration hash as immutables. Venue and terminal asset must have runtime
code; each nonzero optional asset must also have runtime code
(`contracts/vaults/DirectVenueFamilyBinding.sol:6-24,26-64,89-91`).

The semantic `configurationHash` intentionally excludes the factory address so
equal family configurations have one comparable semantic identifier across
factory deployments. That equality is not canonicality. A production consumer
must select the expected factory and require all three of: the selected
factory's `bindingFor(configHash)` mapping names the candidate, the child's
immutable `factory` names that selected factory, and the candidate's current
runtime codehash equals the codehash registered after construction. A child's
`conforms(expected)` result compares immutable facts only and is insufficient
on its own; a direct-constructor lookalike can conform to its own deployer while
remaining absent from the selected factory mapping
(`contracts/interfaces/IDirectVenueFamilyBinding.sol:4-31,35-65`;
`contracts/vaults/DirectVenueFamilyBinding.sol:66-86`;
`contracts/vaults/DirectVenueFamilyFactory.sol:122-130`;
`test/DirectVenueFamilyFactory.t.sol:176-211,248-287`).

This foundation has no custody, venue execution, fallback, receive, arbitrary
call, proxy, clone, admin, initializer, upgrade, or `delegatecall` surface. It
is not constructed by `DeployFullSystem`, selected by CuratorVault, or accepted
by any production admission path. Actual family deployment and wiring are
deferred. The concrete family IDs, capability values/selectors, finality
profiles/predicates, and custody-bearing family implementations remain later
slices; the current test value `0xa5` and test finality hash are facts for the
test fixture only (`contracts/interfaces/IDirectVenueFamilyBinding.sol:35-65`;
`contracts/vaults/DirectVenueFamilyFactory.sol:49-135`;
`test/DirectVenueFamilyFactory.t.sol:38-58,458-524`).

**Implemented synchronous terminal/ERC-4626 family (dormant, 2026-09-15).**
`SynchronousTerminal4626Factory` is an ownerless, permissionless direct-CREATE2
factory for one fixed family/version. Its child is itself the
factory-authenticated custodian: it holds the terminal asset transiently and the
venue's inner shares persistently, wraps exactly one constructor-bound terminal
ERC-4626, and reports both `intermediateAsset` and `bridgeAsset` as zero. There is
no second adapter or custody layer (`contracts/vaults/SynchronousTerminal4626Factory.sol:7-24,34-93`;
`contracts/vaults/SynchronousTerminal4626.sol:14-16,43-116`).

The child authenticates only measured custody. Deposit ignores a venue's claimed
return, requires exact caller-to-child and child-to-venue terminal-asset deltas,
sets venue allowance only for the call and clears it to zero, and mints exactly
the measured inner-share increase. Outer supply therefore remains one-for-one
with `authenticatedInnerShares`; raw terminal-asset donations and unmeasured
inner-share donations cannot raise authenticated value or user rights
(`contracts/vaults/SynchronousTerminal4626.sol:118-139,201-238,323-367`;
`test/SynchronousTerminal4626Family.t.sol:268-293,389-414,442-486`). Shares are
nontransferable and cannot be approved; only mint and burn may change ownership
(`contracts/vaults/SynchronousTerminal4626.sol:310-320`;
`test/SynchronousTerminal4626Family.t.sol:488-507`).

Because each child share is exactly one authenticated inner share, the child
forwards `convertToShares`, `previewDeposit`, and `previewWithdraw` to the
matching inner ERC-4626 selectors through bounded calls. Execution still trusts
only measured share deltas. The two-holder OZ regression proves an immediate
deposit preview never exceeds the measured mint and an immediate withdrawal
preview never understates the measured burn, including donation-driven rounding
(`contracts/interfaces/IExternalVenue4626.sol:18-35`;
`contracts/vaults/SynchronousTerminal4626.sol:125-130,174-195`;
`test/SynchronousTerminal4626Family.t.sol:442-486`).

`withdraw` is exact-or-revert: the venue must deliver the requested terminal
assets, every outbound balance delta must be exact, and any short/reverting call
rolls back asset, inner-share, authenticated-share, and outer-share state.
`redeem` instead retires exactly the requested authenticated inner rights and may
return a proven zero amount; a successful zero-value quote is therefore distinct
from a failed quote. Revert, malformed return, or gas exhaustion in a bounded
30,000-gas inner view closes issuance/liquidity or reverts the preview/exit before
rights are retired, while a successful zero `previewRedeem` permits exact
zero-value retirement (`contracts/vaults/SynchronousTerminal4626.sol:151-199,244-308,398-427`;
`test/SynchronousTerminal4626Family.t.sol:295-387`).

Production recognition must apply the same provenance conjunction as the generic
foundation: the selected factory's exact configuration mapping, the child's
immutable `factory`, and its unchanged registered runtime codehash. That proves
which child code and configuration holds custody; it does **not** authenticate
the external venue's economic or failure semantics. No production deployment,
CuratorVault admission, or call path constructs or consumes this family. A
funded/fork candidate-conformance pass for the specific venue remains an
activation prerequisite, alongside production provenance/wiring review. The
focused family suite passes 13/13 tests. After deriving the redundant
authenticated-share mirror from ERC-20 supply, cold direct measurements are
13,731 gas for `maxWithdraw` and 94,144 gas for `withdraw`, and the child
runtime is 9,350 bytes. Parent verification also passes the focused derivation
7/7, post-edit mutation 30/30, exact normalized ABI and fresh layout,
composition 11/11 at 10,000 fuzz runs, provenance 30/30, and dormancy checks;
fresh independent refutation is clean for fresh direct deployments
(`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-444`;
`test/SynchronousTerminal4626Family.t.sol:185-519`).

**Implemented scheduled one-shot/ERC-4626 family (dormant, 2026-09-15).**
`ScheduledOneShot4626Factory` is an ownerless, permissionless direct-CREATE2
factory for one fixed family/version and exact external ABI/finality profile:
`request(uint256) -> uint256`, `claim(address)`, and
`status(address) -> (uint256 unlockAt,uint256 pendingAssets)`. Each child is
immutably bound to one controller, venue, terminal asset, venue runtime codehash,
and its own newly constructed `AsyncExitLedger`; intermediate and bridge assets
are zero (`contracts/interfaces/IScheduledOneShotVenue.sol:4-10`;
`contracts/interfaces/IScheduledOneShot4626.sol:36-75`;
`contracts/vaults/ScheduledOneShot4626Factory.sol:7-99`;
`contracts/vaults/ScheduledOneShot4626.sol:76-165`). The controller boundary is
part of the custody model: deposits and requests are controller-only, while a
mature exit may be finalized permissionlessly but can pay only that immutable
controller (`contracts/vaults/ScheduledOneShot4626.sol:230-280,283-381`;
`test/ScheduledOneShot4626Family.t.sol:270-281,406-423`).

The native request profile is caller-owned: `request(uint256)` may mutate only
the caller's slot. A receiver-bearing request would let a third party poison or
reset the child's slot and is not part of this family. Request execution also
proves that neither child nor controller terminal-asset custody changed.

At request time, the child first proves the venue has no native request already
open. It then requires the exact requested inner-share decrease, opens a durable
ledger ticket with the supplied principal basis, burns the same number of
nontransferable child shares, and reserves one active request slot. A monotonically
increasing local epoch creates a unique venue-scoped external key for every
settled-and-reopened request. The ticket has no local expiry: maturity gates a
claim attempt but never erases or weakens the pending right
(`contracts/vaults/ScheduledOneShot4626.sol:283-347`;
`test/ScheduledOneShot4626Family.t.sol:293-348`).

Finalization authenticates the exact native request observed at opening, requires
its maturity timestamp, calls the venue into child custody, and then requires the
venue's native status to be fully cleared. Only after that objective post-state
does the child measure the terminal receipt, forward exactly that receipt to the
controller, and let `AsyncExitLedger` classify terminal yield or loss against the
reserved basis. A zero or short terminal receipt is therefore a terminal ledger
fact only after the venue proves no right remains. The remaining active inner
share balance must be identical before and after the claim, so finalization
cannot consume unrelated active positions. A loss of those active shares that
occurred before the claim does not block recovery of the separate pending right.
Reverting, malformed,
gas-griefed, partial, taxed, reentrant, or status-mutating execution rolls back
the venue transition, token movement, ticket state, and active slot; it cannot
expire or partially consume the claim locally
(`contracts/vaults/ScheduledOneShot4626.sol:349-381,417-511`;
`test/ScheduledOneShot4626Family.t.sol:338-445,447-522`).

This family deliberately has no reward, cancellation, re-kick, streaming,
intermediate-asset, or production-wiring surface. The focused suite passes 22/22
tests. Cold direct measurements are 462,009 gas for `requestExit` and 116,114 gas
for `finalizeExit`; child runtime is 12,400 bytes and factory runtime is 23,306
bytes (`test/ScheduledOneShot4626Family.t.sol`). These local proofs do not
authenticate a candidate venue's real lifecycle. Activation still requires
funded candidate-specific lifecycle conformance, including failure and partial
settlement behavior. A stable proxy codehash alone is insufficient because it
does not prove the implementation behind the proxy or its account-level finality
semantics. The child currently inherits the synchronous family's fail-closed,
net-realizable `IERC4626` quote behavior; it must not be described as fully
ERC-4626-compliant until the fee-exclusive conversion and limit-independent
preview semantics are resolved and tested with capped, fee-bearing venues.

**Implemented pull-only streaming/ERC-4626 family (dormant, 2026-09-15).**
`StreamingClaim4626Factory` is a separate ownerless, permissionless
direct-CREATE2 family for venues whose one request is paid by repeated pull
claims. Its exact external profile is `request(uint256) -> uint256 requestId`,
`claim(uint256,address)`, and
`status(address,uint256) -> (uint256 remainingClaim,bool terminal)`. The
factory and child fix one controller, venue, terminal asset, runtime codehash,
`REQUEST_CLAIM` capability, and finality-profile hash; each child constructs an
immutable vault-bound `AsyncExitLedger`, while intermediate and bridge assets
remain zero (`contracts/interfaces/IStreamingClaimVenue.sol:4-9`;
`contracts/interfaces/IStreamingClaim4626.sol:36-82`;
`contracts/vaults/StreamingClaim4626Factory.sol:7-99`;
`contracts/vaults/StreamingClaim4626.sol:19-140`).

The controller alone may deposit or open the single live request. START proves
an exact decrease in authenticated venue shares, no child or controller
terminal-asset movement, a positive nonterminal native remaining claim, and a
previously unused native request ID. It then opens a domain-separated permanent
ledger key with controller-supplied basis and burns the same number of
nontransferable child shares. Settling a request never makes its native ID
reusable (`contracts/vaults/StreamingClaim4626.sol:243-355`;
`test/StreamingClaim4626Family.t.sol:318-361,523-546`).

PROGRESS is permissionless but pays only the immutable controller. Before the
claim it requires native status to equal the stored remaining amount. After the
claim it requires a **strict decrease** in remaining claim, valid
`terminal == (remainingClaim == 0)` state, and exact preservation of unrelated
active venue shares. The only authenticated payment is the net terminal-token
increase measured inside that claim call; venue return values and ambient token
balances have no authority. A raw donation cannot manufacture progress, and a
token receipt with no native remaining-claim decrease reverts the venue and
local transition atomically (`contracts/vaults/StreamingClaim4626.sol:357-412`;
`test/StreamingClaim4626Family.t.sol:363-442,506-521`).

Every positive partial receipt is appended to the existing ticket, but the
ledger classifies no gain or loss until the venue proves both `terminal` and
`remainingClaim == 0`. A remaining-claim decrease with zero receipt is still
objective progress; it becomes a shortfall only if that transition is terminal.
Preexisting loss of unrelated active shares cannot block recovery of the
separate pending request, while claim-time consumption of those shares rolls
back (`contracts/vaults/StreamingClaim4626.sol:357-412`;
`test/StreamingClaim4626Family.t.sol:363-409,506-521`).

This executable profile is pull-only. It has no PUSH receipt authority,
cancellation, cooldown, re-kick, intermediate conversion, reward claim,
owner/admin/upgrade surface, or production wiring. PUSH needs a separate
immutable profile with a venue-native per-request cumulative-delivery
commitment because an unsolicited token increase is otherwise indistinguishable
from a donation. Status and action calls use fixed gas and exact return-data
shapes. Production activation remains deferred and requires a funded candidate
test with repeated partial claims, objective finality, and immutable
implementation identity; a stable proxy runtime codehash alone is insufficient
(`contracts/vaults/StreamingClaim4626.sol:460-529`;
`test/StreamingClaim4626Family.t.sol:411-608`).
The focused suite passes 15/15 tests. Cold direct measurements are 469,406 gas
for `requestExit` and 150,183 gas for a partial `progressExit`; child runtime is
12,804 bytes and factory runtime is 23,720 bytes, leaving 856 bytes below
EIP-170 (`test/StreamingClaim4626Family.t.sol`).

Production integration must also prove controller accounting during the
in-flight call. The child commits its ledger and local progress before the exact
terminal-asset transfer so a failed delivery rolls the complete transition back.
That ordering cannot make several contracts atomically observable to an
adversarial token callback: a callback before the controller credit can see the
journal ahead of cash. Activation must therefore give the controller an
in-flight/reentrancy boundary and journal that exact net venue
egress/terminal-asset ingress once. Deposits likewise need one exact net
terminal-asset egress/venue-share ingress record;
gross venue return values cannot substitute. Finally, this child inherits the
same fail-closed, net-realizable conversion and limit-aware preview choices as
the preceding families. Those views are useful safety bounds but are not an
unqualified claim of ERC-4626 fee-exclusive conversion or limit-independent
preview compliance; candidate activation must resolve that semantic choice
explicitly (`contracts/vaults/StreamingClaim4626.sol:178-281,397-412`).

**Implemented push-only auction-streaming/ERC-4626 family (dormant,
2026-09-15).** `AuctionStreaming4626Factory` constructs an immutable
controller-scoped child for a native venue profile with `start`, `rekick`,
`status`, and `attemptState`. The child treats the venue's stable work root and
native cumulative-paid counter as the sole receipt authority. Token donations,
return values, and balance growth beyond the counter delta remain inert. Each
work root is permanent; re-kicks retire the prior attempt and open a fresh
per-root attempt ID without changing the root or erasing cumulative payment
(`contracts/interfaces/IAuctionStreamingVenue.sol:4-14`;
`contracts/vaults/AuctionStreaming4626.sol:332-445,449-586`).

START retires exactly the requested inner shares, reserves the controller's
supplied basis, and opens the child-owned ledger. CHECKPOINT accepts only a
nondecreasing native cumulative-paid value and nonincreasing remaining work;
classification occurs only at the objective terminal state
`terminal && currentAttempt == 0 && remainingUnits == 0`. Active NAV is the
reserve-aware value of authenticated inner shares only, so pending auction
receipts and inert terminal-token excess cannot inflate active depositor value.
The controller may continue depositing during a live auction without changing
the pending root, receipt counter, or active attempt
(`contracts/vaults/AuctionStreaming4626.sol:214-318,332-525`;
`test/AuctionStreaming4626Family.t.sol:411-443,512-549`).

All mutating child entry points are reentrancy-guarded. Tests cover rollback of
taxed delivery, token callbacks, malformed and gas-griefed venue returns,
runtime mutation, contradictory terminal/status facts, every invalid re-kick
transition, uncheckpointed fills, and re-kick-time terminal-asset or active-share
movement. Venue calls have fixed gas and exact return-data bounds. Token calls
remain a candidate-conformance caveat, and production integration must add an
in-flight guard at the controller boundary so callbacks cannot observe or act
on journal/cash skew (`contracts/vaults/AuctionStreaming4626.sol:527-680`;
`test/AuctionStreaming4626Family.t.sol:551-704`).

The factory reconstructs the exact child creation code from two immutable,
STOP-prefixed runtime code stores, checks their lengths/codehashes and the full
template hash, then appends constructor arguments for CREATE2. Child runtime is
16,687 bytes and factory runtime is 3,496 bytes; argument-inclusive child and
factory initcode are 25,549 and 29,969 bytes. Cold direct gas is 697,221 for
`startExit`, 147,275 for `checkpointExit`, and 155,216 for `rekickExit`. The
focused suite passes 22/22 plus 256 fuzz runs. This family remains
unwired, undeployed, and dormant: only its declarations/tests and the child's
private ledger open/record/settle/re-kick calls are admitted by the dormancy
gate; no production consumer may construct the factory or call
`createTerminal`, `startExit`, `checkpointExit`, or `rekickExit`
(`contracts/vaults/AuctionStreaming4626Factory.sol:7-185`;
`test/AuctionStreaming4626Family.t.sol:293-735`;
`scripts/check-carry-dormant-boundaries.py`).

**Implemented intermediate-settlement/ERC-4626 family (dormant, 2026-09-15).**
`IntermediateSettlement4626Factory` constructs one immutable controller-scoped
child for the exact native profile `request(uint256)`, `claim(uint256,address)`,
and `status(address,uint256) -> (uint256 remainingClaim,bool terminal)`. The
child pulls intermediate tokens into its own custody; only the controller may
deposit or open the single live request, while anyone may advance the native
claim or convert after native finality. Native finality is separate from
intermediate exhaustion: conversion is forbidden until the wrapper has observed
the objective native terminal state, and autonomous venue-side status changes
fail closed because only wrapper-mediated progress may update the stored state
(`contracts/interfaces/IIntermediateSettlement4626.sol:39-98`;
`contracts/vaults/IntermediateSettlement4626.sol:355-499`).

Conversion must consume the exact entire outstanding intermediate amount in one
aggregate call. Permissionless callers therefore cannot partition conversions
to choose floor-rounding outcomes. The child rechecks converter runtime and its
input/output asset binding, proves exact input consumption, measures exact
terminal output, requires the converter return to equal that output, delivers
the exact receipt only to the controller, and records the same conversion in
the child-owned ledger. Objective terminal conversion may realize zero output;
that is an authenticated loss rather than a reason to preserve a spent claim
(`contracts/vaults/IntermediateSettlement4626.sol:485-559,586-607`;
`test/IntermediateSettlement4626Family.t.sol`).

Active NAV remains reserve-aware and values authenticated live venue shares
only, so a live request does not close deposits and pending intermediate tokens
do not inflate active depositor value. Exact deltas, fixed-gas exact-shape venue
and converter calls, runtime checks, a zeroed allowance, and reentrancy guards
make malformed returns, callbacks, taxed movement, mutation, or inconsistent
native status roll the whole transition back. Candidate activation must still
resolve proxy and token semantics and prove the selected venue lifecycle. It
must also require canonical direct-immutable, fixed-policy converter provenance:
runtime codehash alone cannot prove storage-backed policy. Mutable-rate AMM or
auction converters are outside this profile and require a separate owner-reviewed
fixed policy (`contracts/vaults/IntermediateSettlement4626.sol:237-341,423-535,617-705`;
`contracts/vaults/IntermediateSettlement4626Factory.sol:17-24,65-128`).

The unchanged `authenticatedInnerShares()` ABI now derives active rights from
`totalSupply()`. The former mirror word, paired deposit/request writes, and
redundant mirror-equality guards are removed; physical venue-share backing and
all native/intermediate pending, custody, conversion, delivery, and replay facts
remain independent (`contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`).
Slots 6–13 shift to 5–12, so this is a fresh-deployment-only layout/codehash/
initcode/factory/CREATE2 change.

The post-edit focused suite passes 26/26 with two 256-run fuzz properties; the
family passes 21/21 with two 256-run fuzz properties; native-terminal passes
9/9; Stage-5 composition passes 11/11 with four 10,000-run fuzz properties;
provenance passes 30/30; and the 279-shape dormancy self-test plus live scan are
green. The frozen campaign kills 92/92 compile-valid mutants with zero
survivors/errors. Two redundant zero-clear mutations are excluded equivalents,
not counted kills
(`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`;
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md`).
Selected-address cold gas is 221,788/529,413/212,910/220,185 for
deposit/request/claim/conversion. Child creation/runtime is 26,181/16,955 bytes;
factory creation/runtime is 30,746/3,545 bytes. Gas is diagnostic and never
overrides correctness. Fresh independent refutation found no remaining finding.
Arbitrary
storage corruption and future off-invariant supply writers remain outside this
bounded proof, and the storage/codehash/initcode/factory/CREATE2 change remains
fresh-deployment-only.
The family remains unwired and undeployed. The dormancy gate permits only
declarations/tests, factory-local child construction, and the child's private
ledger `open`/`recordIntermediateReceipt`/`recordIntermediateConversion`/`settle`
calls; no production consumer exists (`scripts/check-carry-dormant-boundaries.py`;
`test/IntermediateSettlement4626Family.t.sol`). No economic activation decision
is selected.

**Dormant cancellable pull-streaming family (implemented 2026-09-15).**
`CancellableStreaming4626Factory` permissionlessly constructs an ownerless,
immutable controller-scoped child for capability `0x05`
(`REQUEST_CLAIM | CANCELLABLE`). The configuration and finality profile bind
one venue, terminal asset, exact request/claim/cancel/status ABI, remaining-unit
meaning, family/version, creation template, and deployed runtime. Activation
still requires a direct immutable venue policy: a mutable implementation or
proxy cannot be authenticated by runtime codehash alone
(`contracts/vaults/CancellableStreaming4626Factory.sol:18-162`;
`contracts/interfaces/ICancellableStreaming4626.sol:6-84`).

Only the controller may deposit, request, or cancel; progress is permissionless.
A request retires the exact active shares, permanently consumes its native
request ID, and opens one ledger ticket. Each progress call must strictly reduce
the exact stored native remaining amount, preserve unrelated active shares, and
records only the terminal asset received by that call. Prior partial terminal
receipts remain on the ticket when cancellation occurs and are classified only
against their fulfilled basis
(`contracts/vaults/CancellableStreaming4626.sol:299-416`;
`test/CancellableStreaming4626Family.t.sol:412-492`).

Cancellation is the narrow active-share-return profile: the native request must
move from exact `ACTIVE` pre-state to `CANCELLED` with zero remaining, return
exactly all still-pending venue shares, and move no terminal asset. The child
restores those authenticated shares and mints the same nontransferable child
shares to the controller. Admission assumes returned venue shares remain
par-valued within the venue; haircut, penalty, terminal-asset, partial-return,
or mixed-return cancellation needs a distinct profile. No timeout authorizes or
terminalizes cancellation
(`contracts/vaults/CancellableStreaming4626.sol:418-479`;
`test/CancellableStreaming4626Family.t.sol:430-606`).

This family has no intermediate asset, pushed receipt, reward claim/conversion,
re-kick, cooldown, owner/admin/upgrade path, or production wiring. The dormant
gate permits only declarations/tests, factory-local construction, and the
child-private ledger `open`/`recordTerminalReceipt`/`settle`/`cancel` paths. The
24/24 focused tests plus 256 fuzz runs pass; the shared ledger passes 17/17 plus
10,000 fuzz runs. Cold request/progress/cancel gas is
507,041/140,439/122,323. Child/factory runtime is 14,160/3,496 bytes; creation
code is 22,728/27,244 bytes and argument-inclusive initcode is 22,952/27,372
bytes (`scripts/check-carry-dormant-boundaries.py`;
`test/CancellableStreaming4626Family.t.sol:338-850`).

**Dormant direct push-streaming family (implemented 2026-09-15).**
`PushStreaming4626Factory` permissionlessly constructs an ownerless,
controller-scoped child with capability `0x11` (`REQUEST_CLAIM | PUSH`). The
factory and child bind the exact venue, terminal asset, immutable family/profile,
configuration, creation template, and runtime code. Only the controller may
deposit or call `requestExit`; `checkpointExit` is permissionless. Native
request IDs are permanently consumed (`contracts/vaults/PushStreaming4626Factory.sol:18-157`;
`contracts/vaults/PushStreaming4626.sol:120-188,309-400`).

The venue's monotone `cumulativePaid(account, requestId)` status field is the
sole receipt authority. This supports terminal assets pushed during `request`
and between any number of checkpoints without requiring a venue claim call.
Each checkpoint forwards only the new counter delta, permits objective progress
with zero payment, and settles only when native status is terminal with zero
remaining units. Ambient terminal tokens and counter-excess custody are inert;
they never create progress or depositor NAV. Authenticated active venue shares
remain the only live NAV, and controller deposits stay available while a request
is outstanding (`contracts/interfaces/IPushStreamingVenue.sol:4-14`;
`contracts/vaults/PushStreaming4626.sol:191-295,400-461`).

Activation requires a direct immutable venue whose request-payment transition
atomically transfers the exact terminal amount and increments only the matching
request's `cumulativePaid`; donations and unrelated transfers must be ignored,
and terminal state plus the counter must freeze permanently. ERC-20 custody
cannot authenticate a transfer's sender, so a balance-derived counter is
incompatible. Runtime codehash alone cannot authenticate proxy or mutable
storage policy. Candidate lifecycle, token, callback, and rollback conformance
therefore remain mandatory activation prerequisites.

The profile has no timeout, venue claim call, cancellation, re-kick, deadline,
intermediate asset, reward path, owner/admin/upgrade path, or production wiring.
The dormancy gate pins factory `createTerminal` and child `requestExit` /
`checkpointExit`, allowing only factory-local construction and child-private
ledger `open`/`recordTerminalReceipt`/`settle`. The focused suite passes 21/21
tests plus 256 fuzz runs; the shared ledger passes 17/17 plus 10,000 fuzz runs.
Cold request/checkpoint gas is 512,576/130,982. Child/factory runtime is
13,659/3,497 bytes; creation code is 22,280/26,796 bytes and argument-inclusive
initcode is 22,504/26,924 bytes (`scripts/check-carry-dormant-boundaries.py`;
`test/PushStreaming4626Family.t.sol`).

**Dormant E1 position-carry exposure ledger and read lens (implemented
2026-09-15).** `PositionCarryExposureLedger` is a no-custody exact-fact
satellite for Transmuter exposure keyed by borrower position, source
CuratorVault, and permanent increment ID. A recovery retires only the named
increment. Original, retired, and live exposure therefore conserve at the
increment, position-vault, position, vault, and global levels without allowing
one borrower or vault to erase another's exposure. Identical retries are
idempotent, conflicting ID reuse reverts, and values remain opaque native units
with no decimal assumption (`contracts/interfaces/IPositionCarryExposureLedger.sol:4-59`;
`contracts/vaults/PositionCarryExposureLedger.sol:6-193`;
`test/PositionCarryExposureLedger.t.sol:90-269,289-388`).

Only the immutable coordinator may record an increment or recovery. That fact
is an authorization boundary, not proof that the coordinator is canonical or
that its facts are authentic. E1 remains dormant until an atomic Stage-5
coordinator integration authenticates each Transmuter draw and recovery against
the originating CDP position and CuratorVault, derives collision-free
deterministic increment/recovery IDs from canonical lifecycle facts, and proves
exactly-once rollback with the value-moving transaction. No production factory,
deployment script, Cdp, allocator, Transmuter, Registry, or vault constructs or
mutates the ledger. The dormancy gate rejects production construction and typed,
selector, signature, alias, or inherited-interface calls to either mutator
(`scripts/check-carry-dormant-boundaries.py`).

`CarryLens` is a separate stateless, fail-contained read aggregator. It does not
store or mutate accounting and treats a false availability flag as unknown
rather than economic zero. It reads current canonical Registry, rate-index,
carry-ledger, escrow, CDP, allocator, and vault facts with bounded position and
redemption pages. Stage-5 keeper-floor data is explicitly unavailable
(`keeperFloorAvailable == false`). Historical position-carry exposure is also
unavailable: `BorrowerCarry.currentPositionCoverage` is the current CDP scalar
and the destination array is current allocator/CDP state; the lens exposes no
E1 history authority or history-available claim. It is not constructed or wired
by a production deployment path (`contracts/lens/CarryLens.sol:147-298,300-637`;
`test/CarryLens.t.sol:411-701`).

Stage 7 must include a deliberate simplification review after the complete Carry
path is visible. It must look for removable custody hops, duplicate ledgers or
settlement identities, unused async capabilities, redundant storage mirrors,
and state that can be derived safely instead of stored. Any simplification must
preserve authenticated accounting, claim continuity, exact conservation,
permissionless progress, and failure isolation. Re-run focused correctness,
size, gas, formal/spec, and independent-review gates after consolidation; the
gas harness is evidence and cannot overrule correctness. (protocol owner
direction 2026-09-14)

**Settled asynchronous-finality rule (2026-09-14):** settlement requires an
objective venue-native proof that the request is exhausted. The immutable
template binds either a venue status/claim-balance predicate that proves the
request is closed or verified one-shot semantics under which one successful
claim consumes the complete request. A positive asset delta may be partial, and
a zero delta may be temporary or a complete loss, so neither amount alone proves
finality. Every associated venue share or claim right must be burned, returned,
or otherwise fully accounted for before terminal basis/yield/loss
classification. A timeout only marks the request stale, stops new allocation,
and enables its bounded recovery action; it never erases the request or realizes
a terminal loss. Curators and keepers cannot attest finality. A venue without an
objective terminal predicate requires a dedicated immutable template with
provable one-shot semantics or is ineligible for the Carry asynchronous path.
(protocol owner decision 2026-09-14)

**Settled asynchronous bridge-recovery binding (2026-09-14):** the per-ticket
bridge-advance remainder is source-linkage and analytics, not a second aggregate
liability beside vault-level `bridgeDeficit`. After objective terminal receipt,
classify returned basis first. Only the actual realized-yield amount belonging
to lenders and already advanced for that ticket may enter `CLAIM_REPAYMENT`,
capped by the ticket's unpaid bridge-advance remainder and the vault's remaining
`bridgeDeficit`. Atomically reduce both records, restore BO1 owners and physical
bridge backing pro rata without minting shares, and prevent a second lender
payment for the same entitlement. Any lender-yield portion not previously
advanced follows the ordinary lender-funding path. An unrecovered ticket amount
remains part of the vault-level deficit after terminal settlement and may be
restored only through the already settled curator-economics or explicit
contribution routes; it never becomes user debt or consumes principal. (derived
application of settled BO1, VC1, BD1, and vault-level-liability owner rulings)

The core state machine must cover:

```text
LIQUID -> INVESTED -> EXIT_REQUESTED -> PARTIALLY_CLAIMED -> SETTLED
                              |                    |
                              +-> STALE/REKICKABLE-+
```

Each pending exit request preserves the receipt units retired, pro-rata
terminal-asset basis, immediate receipt, request or auction identifiers, intermediate assets,
cumulative terminal receipts, bridge advance, and current beneficiary. Burning
venue shares moves basis from invested to pending; it does not itself create a
loss. Actual terminal-asset balance deltas settle basis first. Curator
performance fees become available only after the complete request's cumulative
receipts exceed its retired basis.

The prelaunch family set must be derived from venue mechanics rather than named
protocols and should cover essentially all foreseeable Carry venues. At minimum
it must cover synchronous deposit/withdraw, request/finalize, cooldown or fixed
maturity, queue or epoch settlement, partial and pushed proceeds, cancellable
requests, bounded auction re-kicks, optional in-kind intermediate conversion,
and reward claim/conversion. Flex is a concrete async-auction test case, not a
special accounting core. Each family fixes only the capabilities it needs and
rejects unsupported combinations at construction. A soft staleness state stops
new allocation and prioritizes recovery without erasing the claim. New venues
inside these fixed families are instantiated permissionlessly after launch. A
venue whose custody, finality, or settlement mechanics cannot be expressed by
the audited families requires a new immutable factory/protocol generation and
voluntary migration. (protocol owner decision 2026-09-14)

The minimal execution taxonomy is five direct-immutable families. They may
share compile-time accounting libraries, but they may not share runtime hooks,
delegate targets, arbitrary calldata, or mutable implementation addresses.

| Family | Fixed mechanics | Expected venue shapes |
|---|---|---|
| Synchronous terminal | Deposit and terminal-asset withdrawal complete in one call; receipt and terminal deltas are measured atomically. | ERC-4626 shares, rebasing lending receipts, legacy price-per-share vaults |
| Scheduled one-shot | One request and one objectively terminal claim after a timestamp, maturity, or complete epoch. | Cooldowns, unstaking, fixed maturity, full-batch epoch settlement |
| Streaming claim | One request with partial pull claims or pushed proceeds; finality requires objective remaining-claim or terminal-status proof. | Withdrawal queues, partially served epochs, no-deadline claims, optional receipt-unit cancellation |
| Auction streaming | Streaming settlement plus immutable auction-cycle identity and bounded re-kick transitions. | Flex-like exits and other permissionless partial auction proceeds |
| Intermediate settlement | An asynchronous claim returns one fixed intermediate asset and a fixed conversion path produces the paired terminal asset. | In-kind exits whose claim and conversion cannot be atomic |

Reward handling is an orthogonal compile-time profile with a fixed bounded token
set and fixed receiver. A runtime target/selector/bytes hook would recreate
arbitrary execution and is outside every family. PUSH is a delivery mode rather
than finality proof. A positive asset delta never proves that a partial request
has ended. Production constructors must accept only enumerated, audited
capability combinations rather than arbitrary bit combinations. (derived
implementation taxonomy from the settled owner constraints, 2026-09-14)

#### 3.6.1 Implemented accounting core (dormant)

`AsyncExitLedger` now implements the policy-neutral ticket-accounting core as an
immutable satellite bound to exactly one vault. It has no token imports, custody,
owner, upgrade path, or outgoing external-call path; only the bound vault may attest
facts (`contracts/vaults/AsyncExitLedger.sol:7-10,81-115,381-383`). This is not a
production adapter: no CuratorVault, DeploymentVault, factory, or venue calls it,
and it neither moves tokens nor selects fee, bridge-recovery, or keeper economics.

Capabilities are composable flags fixed when a ticket opens: request/claim,
cooldown, cancellation, auction re-kick, and push receipt. Each ticket retains
venue and terminal/intermediate/bridge assets, retired receipt units, reserved
principal basis, immediate and cumulative receipts, cumulative intermediate
conversion, bridge advance, beneficiary, timestamps, and attempts in each asset's
native `uint256` units (`contracts/interfaces/IAsyncExitLedger.sol:8-57`;
`contracts/vaults/AsyncExitLedger.sol:155-209`). Positive reserved basis is valid
only with nonzero retired receipt units, so a ticket cannot create principal basis
without identifying the venue claim units that carried it
(`contracts/vaults/AsyncExitLedger.sol:166-168`). The venue-scoped external key is
consumed permanently at open or re-kick, so neither settlement nor cancellation
permits replay; another venue may independently use the same native identifier
(`contracts/vaults/AsyncExitLedger.sol:268-287,376-379`). `STALE` and
`REKICKABLE` are soft views over a live claim: value facts and claim rights remain
intact, and re-kick preserves the ticket while consuming a new key
(`contracts/vaults/AsyncExitLedger.sol:117-127,268-287`).

Terminal and intermediate receipts and bridge advances remain raw attested facts.
Adding a bridge advance deliberately leaves `lastProgressAt` unchanged: curator
funding is not evidence that the venue claim recovered or progressed
(`contracts/vaults/AsyncExitLedger.sol:259-266`).
Intermediate units must be fully consumed before a terminal transition. Settlement
classifies final cumulative terminal receipts against the complete reserved basis
only when the bound vault attests venue finality; therefore a production adapter
must first prove that no venue or intermediate claim remains
(`contracts/vaults/AsyncExitLedger.sol:212-266,337-358,385-388`). Cancellation
uses the actual receipt units returned: a partial return restores
`floor(reservedBasis * returnedUnits / retiredUnits)`, while a full return restores
the exact complete basis so the last return absorbs all rounding residue. Only the
unrestored basis is classified against terminal receipts
(`contracts/vaults/AsyncExitLedger.sol:298-335`).

| Verification obligation | Required property | Current evidence |
|---|---|---|
| `AEL-AUTH-1` | Every mutation rejects callers other than the immutable bound vault; the ledger never custodies or moves assets. | `test/AsyncExitLedger.t.sol:54-80` and absence of token/external-call code in `contracts/vaults/AsyncExitLedger.sol` |
| `AEL-KEY-1` | External keys are permanent replay guards scoped by venue, including every re-kick key. | `test/AsyncExitLedger.t.sol:163-190` |
| `AEL-BASIS-1` | Positive basis requires retired units; pending receipts do not recognize yield/loss; terminal settlement and cancellation preserve the exact basis/receipt conservation identities, with floor-pro-rata partial cancellation and exact final residue. | `test/AsyncExitLedger.t.sol:122-160,191-331,517-581` |
| `AEL-PROGRESS-1` | Bridge funding and beneficiary succession do not advance the venue-progress timestamp. | `test/AsyncExitLedger.t.sol:432-473` |
| `AEL-FINAL-1` | Outstanding intermediate units forbid settlement/cancellation; final classification happens only after a bound-vault finality attestation, and terminal tickets reject every later mutation. | `test/AsyncExitLedger.t.sol:393-431,474-516` |

Flex remains a potential future venue-specific use of this generic core, as
described in §3.5. A Flex hook still must authenticate auction state and prove
complete settlement without becoming a Flex-only accounting authority. Production
wiring, asset custody, venue hooks, bridge recovery, fee allocation, and keeper
compensation remain separate implementation work; this subsection does not resolve
their open economic choices.

When more than one unfunded curator-fee accrual record exists, cancellation
consumes the newest fee first. The exact cancellation order between simultaneous unfunded
protocol and curator legs remains owner-confirmation pending. Available
liquidity always funds the complete protocol obligation before any curator fee;
this protects the protocol-payment signal used by redemption ranking.

Once a curator or affiliate fee is physically funded, it never absorbs venue
loss and is immediately claimable by its snapshotted beneficiary. Realized
venue loss is covered by curator bond, not earned fees (protocol owner decision
2026-09-09). Optional routing of a funded fee into bond is a separate future
toggle and is not implied by fee recognition.

Bond proceeds for a realized venue loss must restore backing to the impaired
vault. Sending that slash to general protocol revenue leaves users with the
loss and does not count as coverage. The bond is held in paired asset `Q`; when
the impaired vault's accounting asset differs from `Q`, the compensation path
must state how `Q` is valued or converted before the vault reports restored
shareholder assets. This memo does not invent that conversion rule.

## 4. Beneficiary continuity

An aggregate `owedCurator` view is useful, but every fee accrual record must
retain the curator and affiliate beneficiaries and affiliate split fixed at recognition.
The former curator and affiliate keep fees earned before succession; the
successor receives only fees recognized after succession (protocol owner
decision 2026-09-09). Succession must remain available while venue principal or
curator arrears exist. It must not redirect historical fees, and an illiquid
venue must not freeze curator replacement.

A production design must provide bounded retrieval and newest-first loss
absorption across any number of successors. Settlement and loss processing may
not iterate an unbounded beneficiary history.

Funded curator and affiliate fees are immediately available as pull-based claims
(protocol owner decision 2026-09-09). Settlement records and funds fee accrual
records but does not transfer historical payouts. Each beneficiary claims its own funded
balance and pays that claim's gas. Borrower deposits, lender redemptions, and
routine settlement must not inherit gas proportional to beneficiary history.

The implementation may use beneficiary-keyed claims or another bounded claim
structure, but it must preserve:

- protocol-global seniority before any curator claim;
- exact-once recognition and payment;
- historical beneficiary identity;
- newest-first cancellation of unfunded fee accrual records;
- immediate claimability of funded fees without loss forfeiture;
- withdrawal and redemption liveness; and
- exact-once beneficiary claims with no automatic payout in unrelated calls.

This bounded beneficiary mechanism remains an implementation seam until the
production diff demonstrates it. A single scalar paid to the current curator,
or freezing succession until the scalar is paid, is rejected.

## 5. Rounding standard

All externally payable amounts use integer division and round down. The APR
allowance retains the discarded fractional numerator across checkpoints, then
still exposes only the floored whole-asset amount. This is the standard
fixed-point accumulator shape: it cannot overpay, and many short checkpoints
produce the same floor as one long checkpoint over the same constant-rate,
constant-AUM horizon.

The curator percentage currently floors each settlement independently and does
not retain its fractional numerator. For `N` windows, that conservative policy
can undershoot the fee calculated on aggregate gain by as much as `N - 1`
smallest asset units, but it cannot overcharge.

The simulator must compare:

1. per-window floor with an explicit `< 1 unit per charged window` bound; and
2. a carried WAD remainder with `< 1 unit over the full simulated horizon`.

No rounding path may overcharge. Run the same cases with an 18-decimal asset and
a true 6-decimal asset. Asset conversion and fee splitting are separate
accounting stages: the vault-asset obligation and the paired asset `Q` received
for lenders must both be measured, and conversion slippage must not be
mislabeled as split error.

## 6. Funding triggers, conversion, and observed payment

Fee recognition and funding must execute during every shareholder withdrawal
and redemption path. A user may not withdraw ahead of already accrued protocol
or curator obligations or avoid funding them by never calling the standalone
settlement entry point. Recognition must occur before exit limits and share or
asset quotes are calculated. The hook must stay bounded and must preserve
withdrawal liveness when a venue or conversion route cannot supply liquidity.

A vault denominated in the Transmuter's paired asset can deliver the
protocol/lender leg directly in `Q`. An arbitrary non-`Q` accounting asset needs
either a vault-specific conversion route or a shared permissionless converter
or auction that produces `Q` before lender-claim accounting. The protocol leg
must not be converted to CDT or routed through the borrower-repayment buffer.
The choice between per-vault conversion and a shared auction remains open, as
does the paired-asset replacement for the current CDT-only RevenueDistributor
and `Transmuter.addRevenue` seams.

Protocol-payment ranking must use the observed funded payment rate over its
defined measurement window and AUM basis. A curator's declared rate is an input
to its obligation, not evidence that the obligation was paid, and cannot by
itself determine the redemption rung. Exact observed-rate windowing and
depth-weighting are defined below.

### 6.1 Registry/CV partition and live observed-rate index

Owner direction on 2026-09-10 rejects epoch resets and lazy versioned rate
movement. A vault's observed rate changes when a permissionless settlement
checkpoints actual protocol revenue, including a zero-payment settlement that
exposes an unfunded interval. There is no simultaneous epoch transition.

The CuratorVault owns facts and assets that belong to one vault: curator and
affiliate succession, funded-fee beneficiaries, venue queues and caps, venue
principal and realized loss, ordinary bond, lender bridge, optional keeper
reserve, reimbursement claims, and their 14-day withdrawal state. Bond, bridge,
keeper reserve, funded fees, shareholder idle, and CDT buffer are disjoint
ledgers. They may not rely on one physical token balance twice. Because the CuratorVault
runtime is already at the EIP-170 edge, bond custody belongs in an immutable
per-CV escrow exposed through the vault's incentive facet rather than in the
vault's ordinary token balance. Contributor or beneficiary identity survives
curator succession; a successor may benefit from capital that remains posted
but cannot withdraw a predecessor's capital.

The Registry remains the authority for facts that compare or constrain vaults:
canonical CV identity, allocator-authenticated tracked AUM, live Transmuter
exposure, declared protocol rate and phi state, payment authentication, slashing and phi incident replay
protection, and the cached avoidance rate required by Cdp. Inner deployment
venue provenance, caps, queues, and per-venue 12-hour failure state stay local
to the CuratorVault. A failed inner venue must not exclude healthy venues in the
same CV. Cdp retains its separate address-global recall failure timer for the
outer CuratorVault binding.

Lifetime `trackedInflow`, `trackedOutflow`, and `totalPayments` are telemetry,
not economic authorities. Remove their production storage writes and emit the
measured deltas instead. The rate index retains only the open-cycle funded
amount it needs for ranking. Tests use ghost counters to preserve the
`inflow - outflow == trackedAum` conservation check, and indexers reconstruct
lifetime totals from events. This removes one extra permanent SSTORE from every
AUM mutation and one from every payment without weakening an on-chain gate.

The bond is CV-reported but not self-certified. Capacity, phi, slash, and
unbond paths use one gas-capped, strict-ABI read of the canonical per-CV escrow
and fail closed on revert, short return, malformed data, or insufficient
segregated assets. The Registry does not cache the balance: a second stored
authority could be stale during the exact slash or unbond transaction where the
value matters. The escrow accepts debits only from the canonical adjudication
path and uses incident identifiers to make every charge exact-once.

Global realized-rate storage and ordering belong in a Registry-only
`CuratorRateIndex` satellite. This preserves the Registry as authority while
keeping both Registry bytecode growth and CuratorVault bytecode growth bounded.
Only the Registry may mutate the satellite, and every mutation is driven by an
authenticated exposure change or protocol settlement. Exact-AUM changes still
checkpoint obligations but do not add lender-facing index weight. The
satellite accepts live redemption exposure and the already-determined
avoidance-eligible exposure as separate inputs; it does not compute maturation.
It stores the observation accumulator, band membership, aggregate tree,
and avoidance-rate result; the Registry exposes the canonical read surface.
Exact `trackedAum` remains authoritative in the Registry. The satellite's
indexed-AUM copy is derived state and must update in the same transaction or
make the Registry mutation revert.

The `observedFundedRate` measurement window is **14 days** (protocol owner
decision 2026-09-12). Authenticated funded receipts are attributed to their
earning intervals by historical Transmuter-exposure-seconds before entering
that trailing window; receipt-time annualization is forbidden. The separate
inclusive seven-day staleness boundary determines when zero-funded exposure
starts entering the window. This paragraph settles the parameter only:
`contracts/CuratorRateIndex.sol` still accepts a precomputed rate and the
Registry integration, accumulator, window history, and tests remain pending
(`contracts/CuratorRateIndex.sol:11-76`; `specs/SPEC_MAP.md`,
`CV.port.declared_apr_depth_allowance`).

**Stage 4 implemented boundary — raw observations only.** Each primary-factory
CuratorVault receives a deterministic carry-ledger clone initialized with the
vault's configured Registry before the vault itself is deployed. The ledger
accepts exposure writes only from that immutable Registry
(`contracts/CuratorVaultFactory.sol:168-185`;
`contracts/vaults/CuratorCarryLedger.sol:153-174`). When the canonical
Transmuter changes a primary-factory vault's live exposure, Registry first
hard-checkpoints `(previous, next)` into that ledger and only then mutates
redemption membership and `redemptionExposure`; any ledger failure reverts the
whole exposure transition (`contracts/CuratorRegistry.sol:1161-1176`).

The exposure history is append-only across timestamps and stores exact
`liveExposure × elapsedSeconds` cumulatives. A same-timestamp change coalesces
into the existing checkpoint, a true no-op appends nothing, and multiplication
or cumulative-addition overflow reverts before mutation
(`contracts/vaults/CuratorCarryLedger.sol:385-432`). Every positive
`realizedYield` entry in an authenticated withdrawal batch creates exactly one
raw lot containing its native amount, original
`[observationFrom, observedAt]` interval, batch ID, batch-entry index, venue,
and receipt hash. Zero-yield entries create no lot
(`contracts/vaults/CuratorCarryLedger.sol:634-673`). Frozen-upper pagination
serves at most 32 lots per read, so later appends cannot move a reader's chosen
upper boundary (`contracts/vaults/CuratorCarryLedger.sol:435-472`). Converted
rewards, donations, principal recovery, and realized loss do not enter this raw
lot stream.

This slice performs no temporal proration, rounding allocation, maturity,
grace, or observed-rate publication. In particular, source-level or vault-level
grace remains blocked until an authenticated Transmuter draw can be attributed
to its canonical earning source. The 14-day window and seven-day staleness rule
above remain policy requirements for a later consumer of these raw facts, not
active ledger behavior. Every exposure and withdrawal-journal mutation uses
hard rollback; the measured gas ceilings remain acceptance guardrails rather
than permission to skip or soften an observation.

For each vault and open funding cycle, checkpoint:

```text
exposure           += liveTransmuterExposure * elapsedSeconds
rateExposure       += declaredProtocolRate * liveTransmuterExposure * elapsedSeconds
funded              = cumulative authenticated paired asset credited to this cycle

rawObservedRate      = floor(funded * YEAR * 1e18 / exposure)
obligationRateCap    = floor(rateExposure / exposure)
observedFundedRate   = min(rawObservedRate, obligationRateCap)
redemptionRankRate   = max(observedFundedRate, phiRankRate)
```

The same carried-remainder rule as the APR allowance applies to exposure and
rate exposure, so one long checkpoint and any partition of that interval have
the same result. Payments in the same timestamp accumulate before division.
Protocol credit is capped to the unfunded obligation for the cycle; donations,
late bridge reimbursements, and duplicate callbacks cannot improve rank. A
partially funded cycle remains open. Once its obligation is fully funded, its
final observation is published and the next interval starts a new cycle.
`phiRankRate` changes only in the same atomic action that successfully debits a
φ incident. A normal declaration increase affects future obligation but not
the incident correction. An accepted post-lock decrease clears the prior
incident's correction and creates a new trip-eligible declaration version.

The market index uses fixed 0.1 percentage-point bands (`1e15` WAD) and always
rounds down:

```text
band = min(floor(realizedRate / 1e15), 10_000)
bandRate = band * 1e15
```

Band 10,000 is the existing 1000% clamp. The aggregate index is a fixed
16,384-leaf packed segment tree. Each node stores aggregate eligible avoidance
exposure and `band * exposure` in one word. A point mutation or cheapest-9%
prefix query touches
at most 15 tree nodes; a move between bands touches at most 29 distinct nodes.
The avoidance result includes an exact partial amount from the boundary band
and floors the final weighted mean. Per-band redemption membership uses O(1)
swap-pop storage plus the existing bounded cursor. Exact ordering inside one
rounded band has no economic meaning and must not reintroduce linear shifts.
Snapshot pagination is for UI and indexers only. A mutating redemption fetches
one candidate, processes it, and advances only if that candidate remains at the
same band and index; removal retries the same index so the swap-pop replacement
cannot be skipped.

The `$5` rule applies only to avoidance-discovery weight. Exact tracked AUM
still controls principal, bond and bridge capacity, protocol obligation, loss,
and withdrawal. Live Transmuter exposure controls redemption assignment even
below the discovery floor. A vault with less than `5e18` eligible avoidance
exposure contributes zero to the cheapest-9% aggregate but remains redeemable
for its exact live exposure in its actual rounded 0.1 percentage-point rate
band. On a crossing, checkpoint
the old interval first and then atomically add or remove the vault's eligible
avoidance exposure.

The standalone Solidity satellite measures 479,144 gas for a direct first
insertion into cold zero-state, 245,275 for a warm band move, 5,415 for a warm
same-band update, 180,955/25,328 for warm upward/downward `$5` crossings,
7,101 for an all-band avoidance query, 8,511 for removal from a 1,000-member
band, and 81,295 for a 64-member snapshot page. Registry authentication,
checkpoint accounting, external-call coldness, and an end-to-end redemption
remain outside those numbers. The Registry integration must add cold
end-to-end pins before acceptance.

Standalone settlement is permissionless today but provides no caller reward.
The production carry layer pays a bounded productive-action reward from current
gross curator economics before the affiliate split, then from the current
user-yield remainder. It never consumes lender entitlement, protocol-priority
lender funding, principal, historical funded fees, phi/loss bond, or lender
bridge. Fee-derived payment is cumulatively capped at 500 bps per source yield
lot and by the precommitted paired-asset maximum for its authenticated stage.
Async START, FINALIZE, bounded progress, and REKICK work use separately locked
budgets; voluntary supplements add executable funding without resetting the
work identity or fee-derived ceiling. A separate automation contract may still
serve as curator or self-keeper, but it does not replace the permissionless
recovery path. The protocol owner accepted this policy and the junior capped
curator-keeper-reserve recovery claim on 2026-09-14. Partial funding is pro rata
among source-eligible claims through a cumulative recovery index and pull
claims; neutral native-atom residue is never reassigned.

Underlying venues may also accrue incentive tokens or external points outside
their ERC-4626 share price. The vault needs a claim path that preserves those
benefits for its users. Transferable reward tokens should enter fee accounting
only as realized yield, after an explicit conversion or valuation step; they
must not be confused with returned principal. Non-transferable points may need
a separate user-attribution ledger. The current DeploymentVault reward hook is
inert because no production adapter implements `_claimRewards`, and CuratorVault
has no generic reward hook. The leading boundary is adapter-owned claiming and
conversion for transferable rewards so every adapter shareholder benefits
through NAV; non-transferable points require adapter-specific pro-rata
attribution. Exact supported interfaces and conversion remain open.

## 7. Redemption safety

A redemption after fee recognition must not spend assets backing
`owedProtocol`, `owedCurator`, or funded beneficiary claims. The harness must
interleave settlement and redemption in each liquidity state and prove:

- only a Transmuter-authenticated internal tranche-share claim can enter the
  redemption walk; direct wallet CDT and a direct EOA engine call both revert;
- redemption serves only unreserved paired-asset vault liquidity and cannot
  exceed the selected vault's live Transmuter exposure;
- Transmuter fronts the CDT and receives every unserved unit back;
- Transmuter burns shares, stake, and cost basis for exactly the paired-asset
  value actually served; a partial or zero fill preserves the remainder;
- lender paired-asset gain, vault paired-asset loss, vault CDT-buffer gain,
  Transmuter free-CDT loss, and authenticated exposure closure are equal after
  normalization;
- φ is funded from the paired-asset curator bond, never from vault NAV, lender
  output, share value, or the CDT delivered to the recall buffer;
- protocol and curator liability identities survive partial service and retry;
- a reverted outer transaction rolls recognition and payment back together.

## 8. Required deterministic matrix

Cover gains `{0, 1, WAD-1, WAD, WAD+1, large}`, protocol rates including values
whose allowance is below, equal to, and above gain, and curator fees
`{0, 1 wei, 5 bp, 50%, 100%}`. For each case vary instant liquidity across:

```text
0
protocolDue - 1
protocolDue
protocolDue + 1
protocolDue + curatorDue - 1
protocolDue + curatorDue
```

Then restore liquidity and settle to quiescence. Every recognized unit must end
as protocol-paid, beneficiary-funded, sacrificed, cancelled, or still owed;
none may disappear.

Additional sequences:

- time-partition equivalence: one-second checkpoints, many one-second
  checkpoints, and one checkpoint after the same total elapsed time;
- irregular elapsed partitions and exact boundaries at 7d, 14d, 30d, 365d,
  and 10 years;
- the largest representable elapsed interval and the exact transition into
  intentional `uint256.max` saturation;
- rate and tracked-AUM changes mid-horizon, proving each old segment is
  checkpointed before its basis changes;
- many micro-gain settlements versus one aggregate settlement;
- zero-gain arrears repayment;
- loss, high-water recovery, then new gain;
- curator arrears, intervening loss, partial/full recovery, then new gain;
- curator equals the sole user and curator is one of several users;
- affiliate changes and curator succession while old arrears exist;
- matured former-curator and former-affiliate pull claims;
- immediate former-curator and former-affiliate funded claims;
- φ floor activation, APR checkpoint, immediate upward declaration during the
  twelve-hour downward-rate lock, rejected in-lock decrease, accepted decrease
  at the exact twelve-hour boundary, and a later distinct breach that rolls the
  deadline without allowing same-incident retries to extend it;
- withdrawal-triggered funding under full and partial liquidity;
- arbitrary non-paired asset conversion failure and configured `Q`-route success;
- direct paired-asset protocol funding without conversion to CDT;
- observed payment-rate ranking diverging from declared rate;
- settlement immediately followed by redemption under partial liquidity;
- no-draw capital has zero lender-facing weight; draw gives full redemption
  weight and zero initial avoidance weight; exact `7d-1`, `7d`, and `7d+1`
  boundaries for the selected maturation rule; staggered and split draws;
  partial closure under every candidate removal order; draw-retire-redraw and
  draw-redeem-redraw reset age; venue/idle/buffer moves conserve exposure;
  successful redemption and liquidation recall close exposure once; repeated
  turnover and a full exit leave no ghost exposure; and pending-period yield is
  included from draw time when avoidance weight matures.

The APR-partition tests must use Foundry `skip()` for elapsed-time steps rather
than repeated `vm.warp()` calls. This repository's via-IR build can common-
subexpression-eliminate `block.timestamp` across repeated warps and make a
correct-looking time test exercise a stale timestamp.

## 9. Acceptance gates

The work is complete only when:

1. an instance regression reproduces the current partial-liquidity curator-fee
   forgiveness and passes with `owedCurator`;
2. a class-level invariant proves gain conservation and protocol seniority;
3. the ordinary Foundry target runs the deterministic, fuzz, 6-decimal, and
   redemption-interleaving cases;
4. the analytical simulator reports maximum overpayment and underpayment for
   both rounding policies;
5. mutation or negative-control evidence shows the tests fail if the gain cap,
   protocol priority, liability carry, loss absorption, or NAV reservation is
   removed; and
6. the time-partition properties execute against production `CuratorRegistry`,
   not only against an isolated arithmetic model;
7. event-driven lifecycle invariants prove redemption exposure equals live
   authenticated Transmuter exposure and avoidance never exceeds its matured
   subset through draw, retirement, redemption, redraw, loss, and full exit;
8. only Transmuter shares can enter redemption, and partial service burns exactly
   the inverse share value served while preserving every unserved tranche claim
   and exit gate; and
9. paired-asset lender liquidity, paired-asset bond/bridge/protocol funds, and
   the CDT liquidation-recall buffer conserve independently with no shared
   balance counted twice; and
10. every primary-factory exposure mutation either checkpoints the exact prior
    exposure and commits Registry state atomically or rolls both back, while
    each positive authenticated-withdrawal yield entry maps one-to-one to an
    immutable raw lot with the original interval and batch identity; no other
    receipt component or source enters that lot stream.
