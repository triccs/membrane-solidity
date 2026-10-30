# Carry production cutover requirement review — PARTIAL

**Date:** 2026-10-30. **Source revision:** `ab82ca2f38c8584b1620364f9c7c93bad65be248`.
**Scope:** source-pinned defensive review of production E1, bridge recovery, staged activation, and one keeper-binding epoch witness. This is a requirement review, not a universal completion audit or deployment approval.

## Evidence boundary

This pass performed document/source inspection only. It ran no compiler, solver, Foundry suite, deployment, archive, or live-chain experiment. The adjacent `docs/experiments/carry-production-cutover-review-20261030/SOURCE_MANIFEST.json` pins actual repository inputs by SHA-256 and byte count; it is not runtime evidence. Source reasoning, assertions found in test source, retained historical Board claims, and unrun acceptance work are separated below.

Board references name dated stable tags and local line windows for retrieval; those windows are not portable proof. No Board copy is included, and this pass does not independently renew historical test counts or Stage 0–4 closure claims.

## Requirements and current evidence

| Requirement | Status and evidence class | Evidence and remaining obligation |
|---|---|---|
| E1 draw provenance and same-position recovery | **UNWIRED — source reasoning; existing gap.** | Owner E1 assigns every draw to its originating position, applies authenticated recovered value to that position's bad debt before ordinary debt, and preserves partial/zero/delayed rights (`docs/CS3-CARRY-STAGE4-DECISION-PACKET.md:768-786,815-820`). Production `Cdp.increaseDebtAndCarry` passes vault/amount to `Transmuter.drawCarryForVault`, whose exposure accounting is vault-scoped (`contracts/Cdp.sol:1958-1969`; `contracts/Transmuter.sol:2299-2314`). Acceptance requires authenticated position assignment, retirement, debt application, and aggregate position/vault conservation together. |
| Ordinary exit preserves E1 obligations | **GAP CHARACTERIZED — source plus test-source assertions.** | `CuratorVault._withdraw` calls allocator accounting, burns shares, and pays assets; `CuratorAllocator.onSharesBurned` reduces principal/AUM and deletes the final binding (`contracts/vaults/CuratorVault.sol:708-725`; `contracts/CuratorAllocator.sol:335-358`). `Cdp.syncCuratorPrincipal` updates pointers, not repayment (`contracts/Cdp.sol:3139-3170`). The full-exit test explicitly asserts payout/cleared books with unchanged debt/exposure (`test/CarryE1RealCdpExitGap.t.sol:129-156`). This is the documented E1 gap, not a newly discovered defect. |
| E1 failure, partial, repeated, dust, and multi-position cases | **CHARACTERIZATION ONLY — test-source assertions.** | Existing cases describe illiquid preflight/restored service, repeated exits, residual dust, and two borrowers (`test/CarryE1RealCdpExitGap.t.sol:162-256,262-303,310-396,403-463`). They do not establish repaired E1, same-position bad-debt-first application, or production position-exposure isolation. The fixture uses production organs with mock oracle/LTV (`test/RealWiringFixture.sol:36-66`), owner faucets (`test/RealWiringFixture.sol:289-296`), and allow-all venue provenance (`test/mocks/MockDeploymentVaultProvenance.sol:60-72`). Delayed-service cases use `MockVenue` (`test/CarryE1RealCdpExitGap.t.sol:207-216`), so they establish no production venue recovery. This is not live-deployment evidence. |
| E1 fee boundary and historical restitution | **SETTLED EXCLUSION; DESTINATION PARKED.** | E1 fees carry no borrower principal/exposure (`docs/CS3-CARRY-STAGE4-DECISION-PACKET.md:784-786`). Current funded underlying claims differ from hypothetical minted fee shares (`contracts/vaults/CuratorIncentiveFacet.sol:835-855`; `docs/CS3-CARRY-STAGE4-DECISION-PACKET.md:813`). Historical restitution destination remains owner-sensitive (`docs/CS3-CARRY-STAGE4-DECISION-PACKET.md:810`); this review chooses none. |
| Bridge refill versus recovery | **DISTINCT TODAY — source reasoning.** | `CuratorBondEscrow` refill mints active-curator shares and does not repay old deficit; debit records actual loss/history before epoch reset (`contracts/vaults/CuratorBondEscrow.sol:157-184,215-223`). `BridgeRecoveryLedger` snapshots current ownership, journals source/FIFO funding, and updates counters without custody (`contracts/vaults/BridgeRecoveryLedger.sol:139-162,166-235,309-311`). Factory authorization of escrow is not a physical funding caller (`contracts/CuratorVaultFactory.sol:231`). |
| R45 receipt, ownership separation, and deficit reconciliation | **IMPLEMENTATION GATE — historical policy plus source reasoning.** | Adding recovered assets to undifferentiated availability while also backing historical claims permits a successor double claim. Accept at most the remaining deficit and refund only excess. Receipt/refund, exact deficit decrement, and source/FIFO journal must be atomic. Retained Board WARNING R45 (2026-10-15), `~/membrane-board/AGENT_BOARD.md:17762-17770`; settled recovery rules `docs/CS3-BRIDGE-RECOVERY-LEDGER.md:61-115`; current counter-only funding `contracts/vaults/BridgeRecoveryLedger.sol:224-235`. No physical recovery activation is demonstrated. |
| R46 later advances debit restored historical owners | **IMPLEMENTATION GATE; BOUNDED REPRESENTATION UNPROVEN.** | Restored historical physical ownership must participate in later advances; current-shares-only snapshots do not establish composite ownership. Cumulative funded targets are not current physical balances (`contracts/vaults/BridgeRecoveryLedger.sol:139-162,224-235,309-311`). Retained Board WARNING R46 (2026-10-15), `~/membrane-board/AGENT_BOARD.md:17748-17760`. This is not a universal impossibility result. |
| T40 neutral native residue | **EXPLICITLY PARKED BOUNDARY.** | Indivisible residue stays in its historical loss lot (`docs/CS3-BRIDGE-RECOVERY-LEDGER.md:67-69`). Whether it counts toward the live floor or can fund a later advance is not settled by T40 or R46; no allocation to current shares or spending rule is inferred. Retained R46, `~/membrane-board/AGENT_BOARD.md:17754-17758`. |
| T41 notice and physical historical payout | **NOTICE POLICY SETTLED; EXECUTION MISSING.** | Notice may start unfunded; execution needs recovered assets, matured notice, current physical claim, and live aggregate floor after the fourteen-day cooldown, within the half-open two-day execution window (`docs/CS3-BRIDGE-RECOVERY-LEDGER.md:71-80`; `contracts/lib/CarryWithdrawalWindow.sol:30-75`). Retained RULING T41 (2026-10-15), `~/membrane-board/AGENT_BOARD.md:17740-17746`. Single-owner lot/timing assertions cannot establish physical historical payout, multiple claims, or aggregate-floor conservation. |
| Stage ordering and one production cutover | **HISTORICAL ORDER; CURRENT ACTIVATION INCOMPLETE.** | Retained O11 (2026-09-23), `~/membrane-board/AGENT_BOARD.md:31549-31565`, calls Stages 0–4 historically closed, Stage 5 atomic-cutover-only, and Stage 6 inactive; initial ordering is historical ASTRA ORDERING (2026-09-12), `~/membrane-board/AGENT_BOARD.md:32125-32130`. This pass does not rerun those gates. Production must jointly bind pending-yield custody, source credits, canonical liability/allocation, and L1/LF1/AR1/RU1/BD1/BO1/VC1/E1/PA1/OP1. No-custody satellites/test coordinators do not demonstrate that wiring. |
| Parked Stage-5 owner choices | **OPEN; NO ECONOMIC CHOICE MADE.** | Historical origin-vault→market attribution, bounded installment aggregation/fragmentation, and lifetime totals/reset remain open. T41 closes notice only; T28/T33 do not settle historical mapping. Retained NOTE O10/RULING T41 (2026-10-15), `~/membrane-board/AGENT_BOARD.md:17734-17746`; retained O11, `~/membrane-board/AGENT_BOARD.md:31549-31565`. R45/R46 implementation gates and the explicit neutral-residue boundary above remain separate. |
| STARTED binding after a second ticket settles | **UNEXECUTED WITNESS; NOT A REACHABILITY RESULT.** | Prior witness leaves binding D STARTED and its original ticket SETTLED, then authorizes unbound request ticket 2, matures/direct-finalizes it, and attempts D reconciliation after child idle/epoch advance (`docs/experiments/carry-binding-predicate-review-20261030/REVIEW.md:128-145`). Exact epoch rejection is at `contracts/lib/KeeperScheduledWorkBinding.sol:277-281`. Current test leaves ticket 2 active, so it does not isolate that epoch predicate (`test/KeeperScheduledWorkBinding.t.sol:272-283`). |
| Already-TERMINAL binding replay | **DISTINCT SOURCE PATH — not the STARTED witness.** | Reconciliation enters/revalidates the pin, then returns stored terminal evidence without current ticket/epoch/active-state checks (`contracts/lib/KeeperScheduledWorkBinding.sol:249-252,333-359`). Test source covers terminal replay during later activity (`test/KeeperScheduledWorkBinding.t.sol:286-298`; `test/KeeperScheduledWorkBindingMultiDemand.t.sol:98-120,193-202,257-265`). No fresh runtime execution was performed. |

## Missing production edges

```text
E1 today: draw(vault, amount) → vault exposure
          exit → principal/share reduction → borrower payout
E1 needed: authenticated position draw → same-position recovered value
           → exposure retirement → bad debt → ordinary debt → allowed surplus

Bridge today: debit → historical facts; refill → active shares
              funding journal → counters (no physical recovery payout)
Bridge needed: exact receipt/refund + deficit/source journal + separate ownership
               → historical physical claims + composite later-debit ownership
               → matured notice + aggregate floor → payout
```

The target edges above express accepted requirements, not an implementation design. No exit-blocking guard is proposed; no historical restitution, market attribution, fragmentation, lifetime-reset, or neutral-residue policy is selected.

## Next review priorities — all unrun

1. Establish actual E1 production guarantees with same-position full/partial/zero/delayed recovery, bad-debt-first application, multi-borrower conservation, and final closure; replace gap-characterization assertions only alongside the atomic implementation.
2. Review physical bridge receipt/refund and deficit reconciliation, successor separation, composite historical/current ownership over repeated advances, and multiple historical payouts against the live aggregate floor. Resolve the parked residue boundary before any dependent behavior is selected.
3. Trace one atomic cutover across custody, exact source credits, canonical liability/allocation, and every settled rule listed above; do not treat a satellite harness as production integration.
4. Execute the isolated epoch witness through the second settlement; require exact `InvalidTransition` and preservation of the old demand/evidence and global active state. Keep terminal replay as a separate case.

These checks test actual guarantees before adding more review tooling. Completion, safety, gas, deployment, and universal precision claims remain outside this partial result.

## Parent static validation

Three independent Sol reviews checked the E1, bridge, and keeper sections. The parent applied their fixture-boundary, deficit-cap/refund and exact execution-window clarifications, inspected the primary source windows, and verified all eighteen input pins. No native execution or proof gate was run. The following source-integrity check is reproducible from this checkout:

```sh
python3 - <<'PY_CHECK'
import hashlib, json
from pathlib import Path
m = json.loads(Path("docs/experiments/carry-production-cutover-review-20261030/SOURCE_MANIFEST.json").read_text())
for x in m["files"]:
    b = Path(x["path"]).read_bytes()
    assert len(b) == x["bytes"] and hashlib.sha256(b).hexdigest() == x["sha256"]
print(len(m["files"]), "source pins match")
PY_CHECK
```

This check establishes file identity only. It does not validate contract behavior or close any cutover requirement.
