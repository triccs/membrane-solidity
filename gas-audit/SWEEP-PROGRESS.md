# Slot-level sweep — progress log

Task: slot-level map of the S2 steady (and S1r) liquidation + a ranked list of NEW
(post-R1..R11) semantics-preserving gas reductions.
Branch `feat/liqqueue-tier-bitmap`, worktree `.claude/worktrees/gas-audit-liquidation`.
**No contract change is implemented here. Nothing under `contracts/` is edited.**

## Done

- [x] `gas-audit/lib/GasAttribution.sol` — added `slotsStart()` / `slotsStop(scenario, accounts, labels)`.
      Writes `gas-audit/results/slots-<scenario><ATTR_SUFFIX>.jsonl`, one row per non-reverted
      `StorageAccess` in execution order:
      `{seq, depth, ctx, label, account, slot, isWrite, prev, new, cold}`.
      `cold` uses the same first-touch semantics as `attrStop` (write-before-read counts as touched).
      Unlabelled accounts are still dumped (label = address).
- [x] `test/gas-audit/MembraneLiquidateGas.t.sol` — `test_slots_S2_bandBreach_steady`
      (twin of `test_attr_S2_bandBreach_steady`, same `_setupS2steady()`),
      `test_slots_S1r_bandBreach_registryWired_steady` (twin of the S1r attr test).
- [x] `gas-audit/results/layouts/*.json` — `forge inspect <C> storageLayout --json` for
      Cdp, LiquidationEngine, LiqQueue, LiquidationEscrow, Debt, Collateral, LtvDisco,
      SystemDiscounts. (`MembraneToken` is NOT at `contracts/MembraneToken.sol` — re-run with the
      real path.)
- [x] `gas-audit/tools/slot_map.py` — candidate-slot generator + matcher.
      plain slot -> label; mapping -> `keccak(key32 || slot32)` over a scenario key universe
      (actor addresses 0x1111/0x2222/0x4444/0x5555/0x6666/0x7777/0xA11CE/0xB0B/0xF04D + every
      labelled contract address; uint keys 0..63; `bytes32("WETH"/"CDT"/...)`); dyn array ->
      `keccak(slot32) + i*elemSlots`; struct -> base + memberSlot; depth 4.
      Emits `slots-<scen>.mapped.jsonl` and `slots-<scen>.rollup.tsv`
      (label, var, slot, coldR, warmR, w0x, wxy, wx0, noop).

## Commands

```
# slot dump (NON-isolate — isolate reframes the call)
forge test --skip CuratorAprRate.t.sol --match-path 'test/gas-audit/*' --match-test 'test_slots_' -vv
# layouts
forge inspect contracts/Cdp.sol:Cdp storageLayout --json --skip CuratorAprRate.t.sol
# map
python3 gas-audit/tools/slot_map.py S2_bandBreach_steady S1r_bandBreach_registryWired_steady
```

- [x] ran `test_slots_*` (2 passed, non-isolate): S2 = 467 accesses / 71 writes,
      S1r = 499 / 81.
- [x] attribution: S2 **456/467 auto + 1 by hand**, 11 unattributed = the fixture's
      `RW_Oracle` price stub (no layout exists — it is a test contract, not production).
      S1r **488/499 + 1**, 13 unattributed (11 stub + 2 Transmuter nested-mapping).
      The one hand-attributed slot is
      `epochScaleSum[_epochScaleKey(asset, premium, epoch, scale)]` (`LiqQueue.sol:2036`,
      key builder `:2403`) — a 4-tuple keccak key outside the generator's universe.
- [x] added the full EIP-2929/2200/3529 gas model to `slot_map.py`.
      **Validated: modelled refund = 104,800 = the harness's measured `gasRefunded`.**
      Storage = 644,300 gross / 539,500 net of the 775,517-gas transaction (~70% net).
- [x] `gas-audit/results/SLOT-MAP-S2-steady.md` — per-contract variable groups with
      code sites and a needed?/not-needed verdict, S1r delta, 15 ranked NEW candidates,
      full 137/149-row machine-generated per-slot tables.
- [x] `gas-audit/tools/slot_report.py` — renders the per-slot markdown tables.

## Headline findings

1. `LiquidationEngine._stats` ring append = **96,000 gas** (4 × `0→x`), and stays there for
   the **first 500 liquidations** of a deployment (`LIQUIDATION_STATS_CAP = 500`).
   No on-chain reader. GAS_AUDIT R6 estimated −30k; that figure is only the post-wrap regime.
2. R6's OTHER item, `lastLiquidationTimestampForAsset`, **is** read on-chain by
   `LtvDisco.completeUnstake()` (`LtvDisco.sol:967-972`) — do not drop it.
3. `Cdp.repayPropagation` (5 slots, 16,800 net/call) has **no reader anywhere in
   `contracts/`** — write-only state, 2 of its 5 writes are no-ops.
4. R5(a) transient guards is worth **−8,000 net, not −30k** (measured 23,500 gross /
   9,500 net after the restore-to-original refunds).
5. `queues[asset].maxPremium` is re-SLOADed as a loop bound: 1 cold + **38 warm** (5,900).
6. In-line invariant config snapshots cost **41,500** across Debt/Cdp/LiqQueue (18 cold slots).
7. `LqProfileRegistry`'s intra-call draw session costs **38,300** on the production shape,
   with 9 no-op SSTOREs — a textbook EIP-1153 candidate.
8. `MembraneToken` has **no** transfer hook / blacklist / pause storage at all
   (`contracts/lib/Tokenfactory.sol:38-56`): stock OZ ERC20 + AccessControl, one cold role
   SLOAD per `burn`. The 6 reverted blacklist probes are `AssetFreezeList`, not the token.

## Notes / traps

- ONE forge process at a time (laptop crashes under concurrent via-IR builds).
- Every default-profile forge command needs `--skip CuratorAprRate.t.sol`.
- `fs_permissions` already covers `./gas-audit/results`.
