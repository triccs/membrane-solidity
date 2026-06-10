# Membrane Solidity port — internal audit (2026-05-10)

10 contracts, 5 parallel audit agents, 109 Cyfrin/Solodit lending-CDP patterns + 21 distilled debug-finds. Reports under this directory, one per contract.

## Aggregate counts

| Contract | Critical | Major | Minor | Info | Report |
|---|---:|---:|---:|---:|---|
| Cdp | 7 | 8 | 6 | 5 | [Cdp-findings.md](Cdp-findings.md) |
| LtvDisco | 2 | 4 | 3 | 4 | [LtvDisco-findings.md](LtvDisco-findings.md) |
| Auction | 2 | 3 | 3 | 3 | [Auction-findings.md](Auction-findings.md) |
| Transmuter | 2 | 3 | 4 | 4 | [Transmuter-findings.md](Transmuter-findings.md) |
| RevenueDistributor | 1 | 4 | 4 | 3 | [RevenueDistributor-findings.md](RevenueDistributor-findings.md) |
| LiquidationEngine | 3 | 3 | 3 | 3 | [LiquidationEngine-findings.md](LiquidationEngine-findings.md) |
| LiqQueue | 3 | 5 | 6 | 3 | [LiqQueue-findings.md](LiqQueue-findings.md) |
| Oracle | 0 | 4 | 5 | 5 | [Oracle-findings.md](Oracle-findings.md) |
| TwalOracle | 0 | 2 | 5 | 4 | [TwalOracle-findings.md](TwalOracle-findings.md) |
| PointsSystem | 0 | 5 | 6 | 4 | [PointsSystem-findings.md](PointsSystem-findings.md) |
| **Total** | **20** | **41** | **45** | **38** | 144 findings |

## Root-cause clustering — three systemic bug classes

The 20 critical + many major findings cluster into three systemic port-time issues. Fixing each pattern remediates 8–12 individual findings.

### Class A — "Compute but no transfer" (5 critical, multiple major)

Quint abstracts asset movement as `Msg_BankSend` / `Msg_Tokenfactory_*` on the message queue. Port agents implemented the accounting state mutations but elided the corresponding `safeTransfer*` / `mint` / `burn` calls.

Affected sites:
- `Cdp.repay` — accounting only, no CDT pull.
- `Cdp.deposit` — accounting only, no collateral pull.
- `Cdp.closePosition` — accounting only, no transfers.
- `Auction.swapForFee` — decrements `auctionAssetAmount` but never pulls `paid` or transfers `payout`.
- `Auction.startAuction` — registers a fee auction without pulling the auctioneer's `amount`.
- `LiqQueue._drainSlot` — deletes `bidIndex` entries without crediting bidders' `pendingLiquidatedCollateral`. `epochScaleSum` is write-only.
- `LiquidationEngine._step4_lqQueue → q.liquidate` — burns bidder CDT but never delivers collateral to the queue.
- `LiquidationEngine._step9_feeTransfer` — computes `callerFee` / `protoFee` onto the propagation struct, never transferred.

**Remediation**: per Translation Rule 1 in the updated `specs/SOLIDITY_PORT_GUIDE.md`, every Quint `Msg_BankSend` must have a matching `Tokenfactory.send/pull/mint/burn` inline.

### Class B — "Caller-supplied oracle inputs" (3 critical)

Quint actions accept `(denoms, prices)` as state-machine inputs. The Rust source queries the oracle inline via `deps.querier`. Port agents copied the Quint signature verbatim.

Affected sites:
- `Cdp.withdraw(positionId, funds, priceDenoms, prices)`
- `Cdp.increaseDebt(positionId, borrowAsset, amount, priceDenoms, prices)`
- `Cdp.liquidate(positionId, owner, priceDenoms, prices)`
- `Cdp.positionCollateralValue(positionId, denoms, prices)` (view)
- `LiquidationEngine` internal price ingestion via the same struct.
- `Cdp.accrue(elapsed)` — same class but for time: caller-supplied `elapsed` is attacker-controlled.

**Remediation**: per Translation Rule 2, replace external `(denoms, prices)` with an internal `_resolvePrices()` that calls `Oracle.getPrice(asset)` for each `collateral_asset`. Remove the external params entirely. `accrue` reads `elapsed = block.timestamp - last_accrued` internally.

### Class C — "Advisory / write-only state" (multiple major)

Storage written but never read; the protocol-documented mitigation does not actually apply on-chain.

Affected sites:
- `Transmuter.switchingIntents` / `userIntentIndex` — `requestSwitch` writes; `exitVault` never reads. The 14d+2d senior-exit delay is unenforced.
- `RevenueDistributor.seniorHaircutHeld` — incremented in `distribute()`; no withdraw path. Senior haircut refill escrow can't be claimed by snapshotted depositors.
- `LiqQueue.epochScaleSum` — written on `_drainSlot`; no reader path.
- Multiple "for-tests-only" setters present in production code (`setLentIntoTrancheView`, `setLentIntoTrancheValue`) acting as ungated state writes.

**Remediation**: wire the read side OR remove the write surface. Add a Foundry invariant test for "every storage var has at least one reader" as a CI gate.

## Additional critical findings (not in the three clusters)

- **Oracle.tripCircuitBreaker** — permissionless with caller-fabricated `observedPrice`; any caller can freeze every consumer for any asset.
- **Oracle fallback self-lock** — `setFallbackPrice` enforces ≤ `maxDeviationPct` against the cached prior; after a real >10% market move, governance cannot publish a corrected price in one step.
- **LtvDisco loss-index never resets** — fresh deposits to a previously-slashed asset get instantly haircut by historical `depositLossIndex[asset]`. Needs ERC4626-style entry-time share scaling.
- **Disco freeze stuck on MBRN-exhausted termination** — `Auction._buy` only lifts freeze on `cdtCovered` branch; `mbrnExhausted && !cdtCovered` and admin `removeAuction` paths leave Disco permanently locked.
- **Transmuter.claimRefill / _materializeSeniorSnapshots gas DoS** — both loop epoch 1 → `latest`; no per-user cursor.
- **Transmuter.requestTrancheUpdate exploit** — per-tranche `vault_token_supply` mutation with rate-assurance bypass (empty pre-state passes vacuously).
- **PointsSystem.redeem with tokenAmount==0** — silently burns points when `mulDiv` floors to zero.

## What's NOT broken

- Phase A/B contracts (Math, Constants, AccessControl, Tokenfactory, Debt, Collateral) audit clean — no critical/major findings.
- Rate-assurance hooks are correctly wired on all 4 producer organs (32 call sites, all matching the plan).
- The bad-debt waterfall ORDERING (reserve → disco → junior → senior → haircut) is correctly implemented; only the per-step TRANSFER wiring fails.
- The `IPhaseD.sol` interface contract is faithfully implemented by every Phase D contract.
- Test coverage is 97%+ across the production tree.

## Skills updated this session

- `.claude/skills/evm-defi-audit/SKILL.md` — added 11 new debug-finds (entries 11–21).
- `.claude/skills/evm-defi-audit/references/solodit-checklist.md` — 109 Cyfrin/Solodit lending/CDP/stablecoin patterns.
- `.claude/skills/evm-defi-audit/references/cyfrin-full-checklist.json` — full 268KB Cyfrin checklist (15 categories, 7000+ items) for jq-search on demand.
- `specs/SOLIDITY_PORT_GUIDE.md` — 4 Quint → Solidity translation rules (msg-queue, oracle, querier, reply-chain) prepended to the workflow section.

## Recommended remediation order

1. **Class A** (compute-but-no-transfer) — touch ~12 functions. Highest impact. After fix, run full test suite + invariant suite; some Foundry tests will fail because they bypass the absent transfers.
2. **Class B** (oracle/time inputs) — touch 5 CDP+LE functions + remove calldata params. Build a `MockOracle` for tests.
3. **Single critical findings** — Oracle CB permissionlessness, LtvDisco loss-index reset, Disco freeze symmetry, Transmuter epoch-cursor.
4. **Class C** (advisory state) — decide per-site whether to wire the read or remove the write.
5. **Reentrancy guards** — add `nonReentrant` to entry points that touch arbitrary ERC20s (LiqQueue collateral paths, PointsSystem.redeem, Auction buy paths).
6. Re-run full audit after each cluster lands.

## Files generated this session

- 10 per-contract findings reports (this directory).
- 21-entry "Debug finds" log in `.claude/skills/evm-defi-audit/SKILL.md`.
- 4 translation rules in `specs/SOLIDITY_PORT_GUIDE.md`.
- 109-pattern Cyfrin lending/CDP checklist in `.claude/skills/evm-defi-audit/references/`.
