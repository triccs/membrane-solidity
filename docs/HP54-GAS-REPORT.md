# HP-54 — LiquidationQueue Cross-Asset PROFILE Gas Report

**PORT-ONLY** (no Rust analogue, N4). Gate: HP-54 (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md).
Spec of record: `specs/quint/solidity_lift/lq_profiles.qnt`.
Rulings benchmarked: HP-50 / HP-51 / HP-52 / HP-52b / HP-53; §A11 pin **C = 32 provisional**.

Harness: `contracts/test-harness/LqProfileRegistryHarness.sol` (2,491 B runtime, well under EIP-170; test-only).
Bench:   `test/LqProfile/LqProfileGas.t.sol`.
Toolchain: forge 1.5.1, solc 0.8.28, `via_ir=true`, `optimizer_runs=200`. Measured via `gasleft()` deltas.

---

## Storage layout benchmarked — Layout A (eager cross-tier total updates)

Rationale (HP-50 hard core): shared principal across legs does **not** reduce to a per-tier
lazy product/sum index, so a pure lazy-product scheme is impossible; HP-52 mandates **eager**
cross-tier updates. A slot is `(asset, tier)`.

```
struct NativePool { uint256 productSnapshot; uint256 sumSnapshot; uint256 totalBidAmount; }
struct Profile    { uint256 principal; uint8 escrow; uint256[] legSlots; bool[] legPaused; bool exists; }

mapping(uint256 => NativePool) native;            // slot -> native single-leg pool  (HP-53, uncapped)
mapping(uint256 => uint256)    slotProfileTotal;  // slot -> Σ active profile principals ("belief" seam)
mapping(uint256 => uint256[])  slotRegistry;      // slot -> profile ids, bounded ≤ C  (HP-52b)
Profile[] profiles;
```

**Event on `(asset,tier)` consuming `d`** — the SSTORE budget:
1. **one** native-pool product/sum update (HP-53) — `sumSnapshot` / `productSnapshot` / `totalBidAmount` (3 SSTOREs), mirroring `LiqQueue._partialDraw` (LiqQueue.sol:1061-1069).
2. for each of the ≤C registered profiles: pro-rata `principal -= share` (1 SSTORE).
3. **eager cross-update (HP-52):** for each profile, for each of its OTHER active legs, `slotProfileTotal[otherSlot] -= share` (≈ `legs-1` SSTOREs).

Worst-case event cost ≈ **C × legs** SSTOREs. All measured against **non-zero-seeded** storage (prior tx), so numbers are the steady-state `SSTORE_RESET` cost of a live liquidation — not zero-init, not refund-to-zero.

---

## Benchmark 1 — single-tier liquidation event (gas per event)

| C \ legs | 1 | 2 | 4 |
|---|---|---|---|
| 8  | 21,455 | 30,199 | 47,711 |
| 16 | 40,151 | 57,639 | 92,639 |
| **32** | **77,543** | **112,519** | **182,495** |
| 48 | 114,935 | 167,399 | 272,351 |
| 64 | 152,327 | 222,279 | 362,207 |

Linear in C×legs as predicted. Marginal ≈ **1,093 gas per (incumbent × extra leg)** — one warm cross-leg SSTORE. At the §A11 pin C=32, max legs=4: **182 k gas** for a single-tier event — negligible.

## Benchmark 2 — HP-6 withdraw walk × 5 tiers (the governing worst case)

HP-52b/HP-54 name the true worst case as **multi-tier walk × C profile updates**. 5 tiers, each a full registry of C `legs`-legged profiles:

| C \ legs | 1 | 2 | 4 |
|---|---|---|---|
| 8  | 103,626 | 147,346 | 234,813 |
| 16 | 197,106 | 284,546 | 459,453 |
| **32** | **384,066** | **558,946** | **908,733** |
| 48 | 571,026 | 833,346 | 1,358,013 |
| 64 | 757,986 | 1,107,746 | 1,807,293 |

Clean 5× of Benchmark 1 (the walk is 5 independent per-tier events; 908,733/5 = 181,747 ≈ the C=32/legs=4 single-event 182,495).

## Benchmark 3 — HP-52b register-with-displacement (eviction), legs=4

| C | gas |
|---|---|
| 8  | 163,159 |
| 16 | 168,879 |
| **32** | **180,319** |
| 48 | 191,759 |
| 64 | 203,199 |

Dominated (~157 k) by newcomer-profile creation (cold array pushes) — the same on any register. The C-dependent part is only the smallest-incumbent scan: **≈ 715 gas per unit C** (one SLOAD+compare). Eviction is NOT the constraint on C.

---

## VERDICT — is C = 32 safe?

**Assumed budget:** profile-system overhead **≤ 2,000,000 gas** per liquidation. This is a deliberately
conservative slice of a 30M block: it reserves **> 28M** for the base LiqQueue P/S slot walk, the CDP
position update, oracle reads, fee extraction, and ERC20 transfers — everything a liquidation does
*outside* the profile system. (At a stricter 3M ceiling the conclusion only strengthens.)

**Governing metric:** Benchmark 2, worst realistic case = 5-tier withdraw walk × max legs (4).

| C | overhead (5-tier, legs=4) | % of 2M budget | headroom |
|---|---|---|---|
| **32** | **908,733** | **45%** | **1,091,267 (55%)** |
| 48 | 1,358,013 | 68% | 641,987 |
| 64 | 1,807,293 | 90% | 192,707 |

**C = 32 is SAFE** — it consumes under half the 2M profile budget at the worst legs=4 / 5-tier walk, with 1.09M gas of headroom.

**Headroom arithmetic (the empirical ceiling):**
- Per-tier marginal at C=32, legs=4 = 182,495 gas/tier ⇒ **2,000,000 / 182,495 ≈ 10.9 tiers** fit under budget at C=32. Realistic single-liquidation walks touch a handful of premium tiers (lowest-first, stop when debt covered); a 5-tier walk is representative, 11 tiers is a generous ceiling.
- Break-even cap at legs=4 / 5-tier walk (linear fit of Benchmark 2: `gas ≈ 10,173 + 28,080·C`): `2,000,000 = 10,173 + 28,080·C ⇒ C ≈ 71`. So the *hard* ceiling under the stated budget is **~70**; drop to **~50** if you also want to absorb a 7-tier walk at legs=4.

**Recommendation:** keep the §A11 pin at **C = 32**. It runs at 909 k gas worst case (45% of a 2M budget),
leaving generous margin for deeper walks and future base-cost drift. **C ≥ 64 is not safe** at legs=4 —
a 5-tier walk already sits at 90% of budget and any deeper walk breaches it.

---

## Divergences from `lq_profiles.qnt` (and why they don't distort gas)

1. **Batched event vs single-target.** The spec's `LiquidateProfile` (qnt:312-344) consumes ONE profile per action; the harness batches ALL C profiles registered on the touched slot in one event — the HP-52 design ("one event multiplies a depletion factor per registered profile"). Same total SSTOREs; measured as the real per-event aggregate.
2. **No escrow/pot arithmetic.** HP-51 virtual `min(cWant, pot·usableFraction)` clamp, dedupe checks, and all invariant predicates are omitted — each is O(1) and not gas-dominating; excluding them isolates the C×legs term cleanly.
3. **Steady-state guard.** Shares are clamped so no principal/`slotProfileTotal` is driven to 0 (spec permits reaching 0). This measures `SSTORE_RESET` (warm-nonzero) cost — the recurring liquidation cost — rather than a one-off refund-to-zero, which would *understate* it.
4. **Representative P/S write, not exact Liquity math.** The exact `calculate_remaining_bid` / product-decay arithmetic (LiqQueue.sol:977-1046) is replaced by one representative `product/sum/total` write triple. The storage-write *count* matches the native pool; the arithmetic *values* do not (irrelevant to gas).
5. **Unconstrained asset universe.** The spec pins `ASSETS={BTC,ETH}`, `C=2` for model tractability; the harness uses synthetic distinct other-leg slot keys so every cross-leg write hits a UNIQUE slot — the true worst case (no cross-profile aggregation savings).

---

## Green status
- `forge test --match-path 'test/LqProfile/LqProfileGas*'` → **4 passed, 0 failed**.
- Harness compiles; runtime 2,491 B (« EIP-170). No new `--sizes` red; the known Cdp / LtvDisco / Transmuter EIP-170 trio is pre-existing and unrelated.
- No production contract modified; `contracts/LiqQueue.sol` untouched. Nothing committed.
