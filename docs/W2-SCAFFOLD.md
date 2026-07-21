# W2 Scaffold — Curator-Layer Module Map

**Date:** 2026-07-21 · **Branch:** `feat/remove-redemption-pricing`
**Status:** Interfaces committed; module implementation fan-out follows.
Sources of truth: docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md (HP-N rulings +
§A11 pins), docs/CURATOR-LAYER-MAPPING.md (reimplement-don't-fork; adopted
shapes). All W2 surface is PORT-ONLY (N4); no .qnt edits; N2 rows HP-A1..A10
pre-cover the admin surfaces.

## Modules and ownership

| Module | File (new) | Interface (committed) | Implements | Depends on |
|---|---|---|---|---|
| M1 Curator registry | `contracts/CuratorRegistry.sol` | `ICuratorRegistry` | Listing, bond ($100k base cap; 20%→5%/3mo linear curve, slash-resets), payment ledger (trailing realized %, 7d declared gate), 0.5% buckets, slash (10%/incident → RevenueDistributor via recordRevenue allowlist) | RevenueDistributor (existing rail), factory registry (existing) |
| M2 Curator vault | `contracts/vaults/CuratorVault.sol` (+ factory ext.) | `ICuratorVault` | 4626 over venue wrappers keyed by address; role square + pending-value timelocks; two queues + caps; net-zero reallocate; standardized profit tracker (zeroFloorSub realized-gain snapshot); permissionless `settleProtocolPayment`; CDT buffer; `serveRedemption` in-place swap hook | M1 (recordPayment, listing), venue wrappers (existing DeploymentVaults), ITransmuterDrawTracker (seam) |
| M3 Draw tracker | inside `contracts/Transmuter.sol` (W4) | `ITransmuterDrawTracker` | drawn/retired budget (gross, no profit netting, no external-deposit budget), vault-exempt accumulator path, HP-13 utilization fee | M1 (isListed) |
| M4 Redemption engine | W3 (not scaffolded beyond hooks) | uses `ICuratorRegistry.bucketMembers` + `ICuratorVault.serveRedemption` | Inline walk in lender withdraw, pro-rata per bucket, seniority queue, slash adjudication | M1, M2 |

## Decisions embedded in the interfaces (flag-level, within rulings)

1. **Registry and ledger are ONE contract (M1)** — bond, cap, rank, buckets,
   slash share state tightly; splitting them would force cross-contract
   reads on every ranking update. Single organ, SET-ONCE wired to
   RevenueDistributor + factory.
2. **Slash auth = redemption engine only**; the conjunctive condition (HP-8)
   is structural — the engine only reaches vaults via the ascending bucket
   walk, so "below-market" is established by position, not adjudication.
3. **`serveRedemption` under-serving is safe** (partial fills, HP-51
   never-overstate direction); repeated failure while low-ranked is the
   slash trigger, decided by the engine, not the vault.
4. **Caps denominated in CDT-value WAD** (base cap $100k ≙ 100_000e18).
5. **Buffer rebalance budgeted by the draw tracker** — the HP-3 re-conversion
   path and the HP-23 budget are the same pipe by construction.
   (Correction 2026-07-21, caught by M2: buffer CDT → venue USDC is the
   `drawForVault` direction — it increments `drawn`, capacity-checked at
   flow time. `retireForVault` is the opposite, debt-retirement direction.
   An earlier note here named the wrong function.)
6. Ranking reads **settled only** (HP-38c); `pendingProtocolPayment` exists
   for UIs and is documented never-ranking (HP-38b withdrawn).

## Implementation fan-out (opus, one agent per module)

- **Agent M1**: CuratorRegistry.sol + CuratorRegistry.t.sol. Money paths
  (bond custody, slash routing, ramp math) get mutation-targeted tests.
- **Agent M2**: CuratorVault.sol + tests, template-registered in the existing
  DeploymentVaultFactory pattern. Reuses the factory conformance probe.
- M3/M4 follow as W4/W3 per the §A8 ordering.

Verification ladder per module: unit + invariant handlers (rate-monotonicity
for M2's tracker; bond/cap conservation for M1) + deploy-sim wiring requires
+ verbose-spec sections + KNOWN-BY-DESIGN PORT-ONLY entries + HP-54 gas
benchmarks before the W3 engine consumes the buckets.
