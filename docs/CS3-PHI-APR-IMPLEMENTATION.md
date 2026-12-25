# CS-3 φ and curator APR implementation

Work proceeds sequentially: φ, then APR payment and depth-weighted discovery.
Integration base: containment commit `3f6dc4a9`. The original φ and rate
worktrees are preserved. This record covers implementation verification, not a
whole-system audit.

## Post-checkpoint owner rulings — curator-funded φ

The completed checkpoint below records the old lender-funded implementation.
It is retained as verification history, but it is superseded by these owner
rulings for the next implementation:

- The **Transmuter is the lender pool**. Curator-funded φ is debited from the
  bond in the Transmuter's paired asset `Q` and benefits lenders in that asset.
  For the current lane `Q = USDC`. It is not CDT protocol revenue and cannot be
  withheld from the CDT delivered to a CuratorVault's liquidation-recall buffer.
- The CDT buffer serves only LiquidationEngine/Cdp borrower-debt repayment.
  Lender redemption and lender yield use paired-asset liquidity. Ordinary bond,
  lender bridge, protocol-yield funds, shareholder `Q`, keeper reserve, and CDT
  buffer are disjoint ledgers even when several share custody.
- Every carry vault must continuously maintain a curator-funded paired-asset φ
  reserve of at least
  `ceil(MAX_PHI_WAD * exact tracked AUM / 1e18)`. This backing
  requirement is independent of declared protocol rate, observed funded rate,
  avoidance rate, and current yield. A temporary yield increase must never unlock the reserve,
  because yields can fall again before the next redemption.
- The reserve requirement itself limits Transmuter-eligible AUM. There is no
  separate bond-derived AUM expansion allowance for this purpose. Equivalently,
  the maximum AUM that may use the Transmuter is
  `floor(bond * 1e18 / MAX_PHI_WAD)`.
- A permissionless deposit must not be able to push the vault above its funded
  phi reserve or lender-bridge capacity. Deposit admission therefore rechecks
  both live floors and accepts only capital that also fits immediate venue
  headroom or the curator's pre-authorized buffer headroom. The accepted amount
  is one atomic basis for tracked AUM, protocol APR, bond/bridge floors, and
  0%-interest carry. Redemption and avoidance exposure begin only when the vault
  consumes Transmuter liquidity. Idle CDT above the buffer is
  rejected rather than accepted and omitted from selected obligations.
- The curator may immediately disable new deposits or lower a local total-
  deposit ceiling. These controls do not pause withdrawal, redemption service,
  recall, settlement, or claims. Direct CDT transfers mint no shares and do not
  enter any AUM, rate, rank, carry, or bonded-minimum ledger.
- A curator may withdraw only paired-asset bond above that always-on reserve.
  Fee redirection
  into the bond may replenish backing, but enabling the redirect does not
  satisfy the reserve when the resulting bond balance is insufficient.
- Every bond withdrawal has a fourteen-day wind-down. The requested amount
  remains bonded and slashable during the delay. At completion the registry
  recomputes the live reserve from current exact tracked AUM and releases
  only the excess; a stale request cannot withdraw through the reserve floor.
  The matured request is executable for two days. Missing that window relocks
  the amount automatically and requires a new fourteen-day cooldown.
- φ is a **tripwire, not a recurring redemption toll**. The first positive
  redemption assignment that a vault actually under-serves while its
  `declaredProtocolRate` is below the current
  avoidance rate debits one curator-funded charge and overwrites that
  declaration with the avoidance-rate snapshot. The qualifying incident sets
  `phiRankRate` to that snapshot, moving the vault up the redemption ladder
  immediately even if the ordinary bond can fund only part of the charge. The
  exact shortfall becomes `owedPhi`; it blocks new Transmuter draws and ordinary
  bond withdrawals until permissionlessly repaid in the paired asset. There is
  no general `effectiveRate`: `phiRankRate` is an
  incident-authenticated ladder correction, not a purchased rank privilege.
  An ordinary declaration cannot self-assign that correction.
  Later attempts at that same declaration do not charge φ again. If the
  discovered avoidance rate later rises above the declaration, that is a new
  underpayment breach and may trip again.
- A trip opens a timed φ **downward-rate** lock window. Until
  `phiLockUntil[vault]`, neither the active curator nor a successor may lower
  the protocol rate. A φ-forced increase to the avoidance snapshot is immediate.
  An ordinary strict increase instead opens a seven-day user-notice period while
  the old declaration remains active. A later strict increase replaces the
  pending value and restarts all seven days; a declaration at or below the active
  rate clears the pending value. Equality changes no active rate, while a
  decrease applies immediately only when the φ downward lock permits it. Pending
  notice state is vault-keyed and survives curator succession. The φ lock is also
  vault-keyed, survives curator succession, and lasts
  exactly twelve hours from the trip. A genuinely new breach may roll the
  deadline to twelve hours from that later trip; retries of the same charged
  breach do not. Calendar buckets are forbidden because they could allow two
  charges seconds apart across a bucket boundary.
- A failed underlying venue receives the same twelve-hour retry timeout.
  Failure must not make repeated redemption attempts charge the curator for the
  same incident. The tripwire prices the curator's underpaying/illiquid
  configuration once; it is not a toll on every failed retry.
- The rate remains the trigger for the actual debit. The always-on rule applies
  to the reserve that guarantees the debit, not to charging above-avoidance
  redemptions.
- An AUM-only mutation is not a new φ incident. It leaves the bond balance,
  `declaredProtocolRate`, `phiRankRate`, `phiLockUntil`, and charged-version
  latch unchanged. Newly admitted AUM starts the current declared-rate
  obligation prospectively and enters the then-current full-AUM reserve. A
  later genuine breach charges the full AUM present at that later trigger.

Both lender-facing weights use authenticated live Transmuter exposure (protocol
owner decision 2026-09-10):

```text
liveExposure = drawnOf - retiredOf - redeemedOf
redemptionWeight = liveExposure
0 <= avoidanceWeight <= liveExposure, matured in no more than 7 days
```

Redemption uses the live amount immediately. Avoidance starts new exposure at
zero weight and matures it under the final bounded rule. Exact `trackedAum`
remains the separate principal/share/solvency/backing/obligation authority. No-
draw deposits have zero lender-facing weight; successful lender service reduces
live exposure immediately; redraw of the received CDT buffer is new exposure
with age zero.

`RedemptionEngine` is exclusively an authenticated Transmuter-share exit router.
Wallet CDT grants no authority. The public call belongs on Transmuter, which
validates the lender's internal `(asset, junior)` `userTranches` balance and
existing exit gates, fronts escrow-free CDT, and calls an `onlyTransmuter`
engine route. Unused CDT returns to Transmuter. Only after actual paired-asset
service is known does Transmuter burn the inverse share value; partial fill burns
only served value and preserves the unserved lender claim.

### Implementation status, 2026-09-11

The paired-asset bond and lender-bridge custody foundations are implemented.
The owner-ratified `MAX_PHI_WAD` is `5e14` (0.05%, 5 bp). Each primary
paired-asset CuratorVault has
a factory-created `CuratorBondEscrow` that holds native paired units and exposes
the required reserve using two conservative ceilings: canonical AUM times
`MAX_PHI_WAD`, then canonical units into paired-token atoms. The same escrow
holds `bridgeAvailable` under a separate nontransferable share ledger. Bridge
contributions credit the curator active when funded, so curator succession does
not transfer the prior curator's bridge claim. Its backing reads fail closed
unless the physical token balance covers both ledgers, and `enforceCoverage`
also requires that the Registry still names that exact escrow as canonical
(`contracts/vaults/CuratorBondEscrow.sol:45-66,86-165,339-361`).

The Registry enforces the escrow's live coverage before crediting AUM to an
incentive-enabled, redemption-exposed vault. The Transmuter repeats the same
canonical escrow check before a redemption-capable paired vault can draw. A
zero or code-less escrow, or a malformed Registry/escrow read, fails closed
before AUM admission or token movement
(`contracts/CuratorRegistry.sol:821-838,1500-1516`;
`contracts/Transmuter.sol:2421-2436`). Bond and bridge withdrawals use
independent fourteen-day cooldown and half-open two-day execution windows, are
capped again by their own live excess at execution, and cannot withdraw capital
credited after the request (`contracts/vaults/CuratorBondEscrow.sol:168-287`).

For canonical AUM `A`, declared annual rate `r`, and paired scale `s`, the
bridge floor is `ceil(ceil(A × r × 14 / (1e18 × 365)) / s)` native units. The
escrow computes the canonical numerator without truncating the fractional year,
then rounds the native conversion upward. A zero declared rate produces a zero
bridge floor. `enforceCoverage(A)` requires both this floor and the independent
five-basis-point bond floor (`contracts/vaults/CuratorBondEscrow.sol:290-361`).

The share-only redemption route is also implemented: the Transmuter authenticates
the lender's internal share claim, the Engine serves only through its bound
Transmuter, and the inverse share burn follows actual paired service. After a
positive under-avoidance assignment is actually under-served, the Engine invokes
the Registry's φ state machine. Full service never trips φ. The lender receives
the actual paired amount served and the vault receives exactly the matching
normalized CDT; φ is a separate ordinary-bond debit.

The paired-revenue custody foundation is implemented separately. An explicitly
authorized source can call `RevenueDistributor.recordPairedRevenue` with exact
native paired units; the route bypasses the CDT founder/Disco/tranche/reserve
split and usage fees. The Transmuter records the receipt in
`unallocatedPairedRevenue`, excludes that reserve from every free-paired balance
used for outflow, and checks physical backing
(`contracts/RevenueDistributor.sol:511-535`;
`contracts/Transmuter.sol:2861-2877,4028-4040`).

The escrow now exposes a custody-only `debitPhi` primitive. It is Registry-only;
rejects a zero incident ID, amount, or recipient; and uses a φ-specific
exact-once latch separate from the realized-loss latch. A successful call debits
only `totalBonded`, leaves `bridgeAvailable` untouched, lowers every historical
owner's ordinary-bond claim pro rata through the unchanged share supply, and
requires exact escrow and recipient balance deltas plus continued physical
backing of `totalBonded + bridgeAvailable`. It deliberately does not invoke the
vault recapitalization callback
(`contracts/vaults/CuratorBondEscrow.sol:496-531`;
`test/CuratorBondEscrow.t.sol:396-534,687-703`).

**Changed 2026-12-23 and 2026-12-24 (owner, board Q288 and Q295):** EVERY under-served assignment is charged, whatever the vault's rate. The charge is the dollars missed, at most one full φ for each incident. An incident lasts 12 hours or until its unpaid part is repaid, whichever is later. A larger miss inside it pays the difference, and restarts the 12 hours when it at least doubles the incident. Money in venues that the call had no gas to reach is not a miss. The rank, the declaration write and the lock still need a rate below avoidance.
Where the text that follows says "under-avoidance" for the charge, this note
replaces it.

The production φ tripwire is now operating. Primary paired CuratorVaults are
classified through the ownerless canonical factory and escrow. A positive
under-avoidance redemption assignment calls `recordPhiBreach` only when actual
service is smaller than the assignment, charges exactly
0.05% of current full tracked AUM from the ordinary paired bond, writes the
declaration and redemption-only rank to the avoidance snapshot, and opens the
exact twelve-hour downward-rate lock. Partial or zero bond funding records the
exact `owedPhi` remainder without blocking lender service; the liability blocks
new Transmuter draws and ordinary bond withdrawals, and `repayPhi` lets any
payer settle it without minting bond or bridge shares. Paid value routes through
the explicitly authorized RevenueDistributor paired-only path into
`unallocatedPairedRevenue`. Pull, debit, and route balance mismatches revert the
whole redemption. DeployFullSystem wires and asserts the paired-only source.

After the twelve-hour lock, releasing the incident-only override clears
`phiRankRate`; lender redemption ranking then falls back to the vault's ordinary
rate instead of treating the cleared sentinel as a zero-rate bucket. The
`testFuzz_PhiTriggerIffPositiveAssignmentIsUnderServed` property detects the
whole trigger class across full, partial, and zero service, while
`test_AfterPhiReleaseRedemptionRankFallsBackToOrdinaryRate` pins the release
transition. Both run in the ordinary Foundry suite.

Bridge advances, receivables, automatic recovery, and downstream junior/senior
lender allocation remain unimplemented. No allocation yet consumes
`unallocatedPairedRevenue`; those are later carry tasks, not part of this φ
checkpoint.

Other open downstream parameters remain explicit: exact avoidance-weight
maturation duration and curve within seven days, and partial-exposure removal
order. The
implemented accounting boundary accepts paired assets with 0 through 18
decimals, records AUM and principal in canonical 18-decimal units, and keeps
token transfers in native units. Existing onboarding, junior-switch intent,
senior haircut/refill, sacrifice-debt, cost-basis, and rate-assurance rules must
survive the remaining implementation.

**Owner ruling 2026-09-09, corrected 2026-09-10 and 2026-09-15 — the twelve-hour
φ window blocks decreases only; every ordinary primary-vault increase has a
seven-day user notice.** A φ trip overwrites `declaredProtocolRate` with the
avoidance snapshot immediately; time never restores the previous declaration.
An ordinary increase is only pending until its fixed `validAt`, cannot reset the
charged breach, and follows the replacement/cancellation rules above. Window
expiry restores the curator's ability to lower the declaration. An accepted
post-lock decrease checkpoints the old segment and creates a new trip-eligible
rate version (`contracts/CuratorRegistry.sol:816-860`;
`contracts/CuratorPhiFacet.sol:58-90`;
`contracts/lib/CuratorPhiStorage.sol:20-28`).

## Historical φ redemption-fee checkpoint — superseded

The following describes the completed 2026-09-08 checkpoint, not the target
design. At that checkpoint the full φ charge was 0.05% (5 bp), not 0.5% or 5%.
The engine therefore uses one fixed code constant and no Transmuter utilization
quote: `5 bp × max(0, 1 − declaredRate / avoidanceRate)`. There is no fee
setter. A zero-paying vault pays the full 5 bp; the charge reaches zero at the
avoidance rate.

The historical vault receives less CDT for the USDC actually delivered. Partial
fills
prorate the withheld amount and round the fee down. The lender receives the
full served amount; unserved CDT remains reserved for its claim. A single
aggregated CDT transfer replenishes the Transmuter reserve, as required by T17.
It does not increase `undistributedFees` or tranche claims, and is not credited
to the curator's rate or discovery weight.

The production path removes this withholding. A qualifying φ incident is a
separate USDC bond debit; the lender still receives the full served USDC and the
vault receives one normalized CDT per USDC served. An underfunded debit consumes
the available ordinary bond, records the exact remainder as `owedPhi`, applies
the rate and rank correction, and leaves lender service live. Custody or routing
failure remains atomic and rolls the entire redemption back.

This paragraph records the completed φ checkpoint. The APR/depth stage below
subsequently changed `queueRate`, queue ordering, and φ to the same canonical
`declaredRate` key.

### Verification, 2026-09-08

The parent independently ran the focused suites: **91 passed, 0 failed,
0 skipped**. The final engine suite also passed with **10,000 fee-fuzz cases**.
Selector conformance, spec drift, and the local full-system deployment
simulation passed. A separate Sol reviewer checked the actual implementation.
The production-only size build compiled successfully and exited 1 solely for
the existing Cdp/LtvDisco/Transmuter EIP-170 failures. CuratorVault is 20,475
runtime bytes; RedemptionEngine is 7,198 bytes. No size override was added.

```sh
forge test --match-contract '^(RedemptionEngineTest|RedemptionEngineIntegrationTest|CuratorVaultTest|RealCuratorRevenueWiringTest)$' --threads 1 -vv
forge test --match-contract RedemptionEngineTest --fuzz-runs 10000 --threads 1 -vv
python3 scripts/check-selector-conformance.py --advisory
DRIFT_BASE=3f6dc4a9 bash specs/scripts/check_drift.sh
forge script script/DeployFullSystem.s.sol --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
```

The negative control copied the worktree to a disposable directory and restored
only the old `CuratorVault.serveRedemption` receipt rule:

```diff
- cdtKeep = served - floor(requestedFee * served / requested)
+ cdtKeep = min(served, cdtIn)
```

`test_Phi_PartialFillProratesWithholdingOnActualService` then failed with
300 CDT retained instead of the required 285 CDT (500 requested, 300 served,
5% fee). The negative run exited 1 with one failed test. Canonical source was
not mutated. The detector runs in ordinary `forge test`.

The integration test checks the actual Transmuter reserve balance change and
unchanged fee ledger. This work does not claim full formal verification or
close unrelated redemption gas defects.

Tracked-AUM routing increased `CuratorVault` creation bytecode enough for the
inheriting `RuleVaultFactory` runtime to reach 25,954 bytes. The factory now
creates one immutable init-code store in its constructor and copies the exact
stored bytes when deploying a vault. CREATE2 still executes from the factory,
so existing prediction, event, recognition, and deployed-code semantics remain
unchanged. Tests pin the store length and hash to
`type(CuratorVault).creationCode`, both factory runtimes below 24,576 bytes,
and factory initcode below 49,152 bytes. The measured production sizes are:
store 23,906 bytes; base factory 1,495-byte runtime / 25,600-byte initcode;
Rule factory 2,194-byte runtime / 26,393-byte initcode.

## APR/depth stage

The paragraph below records the current checkpoint rather than the target
weighting. The registry now orders each bounded bucket exactly by
`(declaredRate,address)`; both the redemption queue and φ read that declared APR
key. Its avoidance rate is the floor-rounded, tracked-AUM-weighted average over
the cheapest 9% of redemption-exposed AUM, including a partial final vault.
Divmod accumulation retains multiplication remainders, and an inconsistent or
zero fill holds the last valid avoidance rate.

The target rate index bands by `redemptionRankRate`, assigns redemption capacity
from exact live Transmuter exposure immediately, and computes cheapest-9%
avoidance from only the matured subset of that exposure. No-draw tracked AUM has
zero tree and redemption weight. The observed-payment numerator must use
authenticated paired-asset venue yield aligned with that exposure denominator;
USDC protocol yield is not converted to CDT for ranking.

Each vault has a time-segmented APR allowance. The registry checkpoints before
declared-rate and tracked-AUM changes with denominator `1e18 * 365 days`, carries
the exact division remainder, and saturates at `uint256.max` without evaluating
an overflowing intermediate. A permissionless settlement checkpoints before
testing gain or arrears, so zero-gain and arrears-only calls preserve the elapsed
allowance horizon. `VaultLens.pendingProtocolPayment` displays arrears plus the
lesser of current gain and the live accrued allowance.

For every primary CuratorVault, staging, replacing, cancelling, or attempting to
apply an immature increase leaves the APR checkpoint, accrued allowance, and
division remainder unchanged. Once the notice matures, any caller may activate
it directly; the ordinary settlement, rate-refresh, APR-checkpoint, and
redemption-candidate checkpoint paths also materialize it. A late crank accounts
at the promised boundary rather than the crank time: old rate through `validAt`,
new rate afterward, with one carried remainder and the same exact saturation
rule. This accounting transition is separate from observed-funded discovery and
does not make the declaration evidence of lender payment
(`contracts/CuratorRegistry.sol:821-860,1094-1122,1150-1170,1374-1420`;
`contracts/CuratorPhiFacet.sol:93-118`).

Owner ruling 2026-09-08: unused allowance carries forward after a positive-gain
settlement. Settlement consumes exactly `min(checkpointed allowance, gain)` when
that gain is recognized, before gathering liquidity. Any unfunded part becomes
`owedProtocol`, so the same allowance cannot be charged twice. The exact
division remainder is unchanged. Zero-gain and arrears-only calls consume no
allowance, and an outer transaction revert rolls consumption back atomically.
The lens uses the same arrears-plus-capped-gain expression as execution.

### CuratorVault yield split and retrieval accuracy

Owner ruling 2026-09-09: for each realized-gain window, the economic split is

`user remainder = total realized gain - protocol obligation - curator fee`.

The protocol leg is senior. The curator fee is computed from the same total
gain and capped to the amount left after the protocol leg; the affiliate is a
subdivision of the curator leg, never an additional charge. The remaining gain
stays in vault NAV for users. This ordering is identity-independent: a curator
who is also a depositor cannot avoid the protocol subtraction by collecting a
curator fee from their own vault position.

Owner ruling 2026-09-10: normal operation follows `gross venue yield - protocol
- curator - keeper = user yield`. If venue-funded value does not fully satisfy
the protocol leg, no curator fee may be funded or claimed. A lender-bridge
advance satisfies lender liquidity but is not venue performance and cannot
release curator compensation. If gross yield is below the protocol obligation,
the curator fee is zero because no residual exists. If gain supports a junior
`owedCurator` lot but venue illiquidity blocks the senior leg, that lot remains
unfunded until automatic recovery refills the bridge and completes the protocol
leg. Yield-funded keeper compensation is also blocked in that branch; only the
separate curator-funded keeper execution reserve may reward a productive keeper.

The present implementation satisfies the exact identity under full liquidity
and carries the curator's sub-atom percentage remainder across settlements.
Unpaid protocol amounts enter `owedProtocol`; recognized curator amounts enter
historical-beneficiary `owedCurator` lots and remain junior to the full protocol
obligation. Decimal-generic regressions cover paired assets with 0, 1, 6, 8,
12, 17, and 18 decimals, plus rejection above 18. Fee retrieval under partial
liquidity still requires the stateful simulation covering repeated settlements,
fee-buffer release, realized loss and recovery, affiliates and sacrifice, and
curator-equals-user. Public paired-to-CDT swap fees also retain a separate
sub-native rounding question: routing the canonical remainder as CDT would
change the fee return unit and remains an owner decision.

Owner ruling 2026-09-09: add `owedCurator`. It is strictly junior to the entire
protocol obligation. No current curator amount and no curator arrears may be
buffered or released while `owedProtocol != 0`; restored liquidity clears the
protocol in full first, then pays old curator arrears, then the current curator
leg. A partial curator payment leaves the exact remainder in `owedCurator`
instead of forgiving it or reallocating it to users. Beneficiary attribution
must be fixed when the curator obligation is recognized so later succession
cannot redirect historical arrears.

Owner correction 2026-09-10: use three explicit values. The
`declaredProtocolRate` is the canonical annual protocol obligation; a φ trip
checkpoints and writes it up to the avoidance-rate snapshot. The
`observedFundedRate` measures only authenticated venue yield delivered in the
  paired asset and remains an honest performance measurement. A qualifying φ
  incident separately authenticates `phiRankRate` at the avoidance snapshot,
  with any unpaid ordinary-bond portion carried as `owedPhi`, and redemption ranking
plus avoidance discovery use `max(observedFundedRate, phiRankRate)`. Bridge
capital, borrower payments, donations, and late reimbursements are source-tagged
and cannot improve either component. A plain declared-rate increase changes the
obligation but cannot raise `phiRankRate`.

If venue yield cannot satisfy the declared obligation, the curator-funded
lender bridge covers the claim first. This must use the single claim-owner
waterfall specified in `CS3-GAIN-CAP-ACCOUNTING-DESIGN.md`, rather than a second
receivable system. When bridge coverage closes, borrower debt is the fallback
funding source for new declared-versus-funded shortfalls only. Earlier bridge
advances remain curator reimbursement claims against later venue proceeds and
are never retroactively moved onto borrowers. Undeployed debt continues to
follow the ordinary Cdp interest formula, whose base input is the avoidance
rate.
