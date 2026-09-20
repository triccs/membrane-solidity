# FIX — `LiqQueue.updateQueue` grow-after-shrink re-initialises a LIVE tier

Branch `fix/liqqueue-updatequeue-grow-reinit` (worktree `gas-audit-liquidation`),
cut from `1bc4d5f4`. Behaviour change — isolated for the protocol owner's ruling.

Repo rule N1 (`.claude/skills/membrane-change-control/SKILL.md`): three artifacts
— instance regression, class detector, wiring — with the pre-fix RED pasted.

---

## 1. The defect

`contracts/LiqQueue.sol` `updateQueue(...)` (owner-only, `nonReentrant`), grow branch:

```solidity
if (maxPremium_ > q.maxPremium) {
    for (uint256 p = q.maxPremium + 1; p <= maxPremium_; ++p) {
        PremiumSlot storage s = slots[bidFor][p];
        s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;   // <-- unconditional
        s.liqPremium = p * 1e16;
        s.lastTotal = uint64(block.timestamp);
    }
}
```

The comment assumed those tiers are virgin. They are not virgin after a SHRINK:
`updateQueue` never touches the slot arrays, so tiers above a shrunk `maxPremium`
keep their `bids[]`, their `totalBidAmount` AND their drawn-down
`productSnapshot` (only `_rangeMask` excludes them from the walk and from
`escrowedBidSupply`). A later grow walks straight back over them.

Consequence: the tier's `P` is reset to `1e18` while its bids keep an older
`b.productSnapshot`, so `_calculateRemainingBid` — `mulDiv(b.amount, s.P, b.P)`
(`LiqQueue.sol:1957`) — materialises MORE principal than the tier escrows.
Σ live bids > `s.totalBidAmount`, i.e. the bidder can retract more CDT than the
tier holds, and on the tier's LAST bid `retractBid`'s `s.totalBidAmount -=
retracted` (`LiqQueue.sol:1343`) underflow-BRICKS the exit.

### `liqPremium` / `lastTotal` / epoch-scale-sum answers

- **`s.liqPremium`** — WRITE-ONLY in the whole contract. Written at
  `LiqQueue.sol:1141` (`addQueue`) and `:1178` (`updateQueue`); zero reads
  (`grep "liqPremium"` over `contracts/` returns only the two struct
  declarations at `:296`/`:319` and those two writes). It is also a pure
  function of `p` (`p * 1e16`), so re-writing it on a live tier writes the SAME
  value. **Harmless either way**; after the fix it is simply not re-written.
- **`s.lastTotal`** — likewise WRITE-ONLY: `:1142` and `:1179`, zero reads. It
  is a port-parity field (Rust `set_slot_total`'s staleness stamp); this port
  reimplements promotion in `_processWaitingBids` without consulting it.
  Resetting it on a live tier was therefore **harmless**, and after the fix it
  keeps whatever value `addQueue` stamped. That is the right outcome: nothing
  reads it, and "initialise" should mean "first initialisation".
- **`currentEpoch` / `currentScale` / `sumSnapshot`** — the grow loop NEVER
  touched these, before or after the fix. That asymmetry is exactly what made
  the bug destructive: resetting `P` alone desynchronises it from the
  `(epoch, scale, S)` triple the bids are snapshotted against.
- **Is `productSnapshot == 0` the right virginity test?** Yes, and it is exact.
  `s.productSnapshot` is written in four places and none can leave a live tier
  at zero: `addQueue` `:1139` and the grow loop `:1177` set
  `DECIMAL_FRACTIONAL`; `_drainSlot` `:2077` RESETS to `DECIMAL_FRACTIONAL`
  (never 0) after popping every bid; `_partialDraw` sets `DECIMAL_FRACTIONAL`
  on the pool-emptied branch `:2166` and otherwise `:2191` writes a product
  that is explicitly clamped at 1 (`if (newProduct == 0) newProduct = 1;`)
  rather than allowed to floor to 0. So `P == 0` ⟺ the slot has never been
  initialised. A tier legitimately reset to `DECIMAL_FRACTIONAL` by
  `_drainSlot` with a nonzero epoch is correctly treated as NON-virgin and
  skipped — which is also correct, because its `bids[]` are empty so there is
  nothing to re-init.

---

## 2. Pre-fix RED (verbatim)

### 2a. Instance regression — snapshot assertion

`forge test --match-path 'test/LiqQueue.t.sol' --match-test 'test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier' --skip CuratorAprRate.t.sol -vv`

```
Ran 1 test for test/LiqQueue.t.sol:LiqQueueTest
[FAIL: grow must NOT re-init a live tier's productSnapshot: 1000000000000000000 != 999997000000000000] test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier() (gas: 1051530)
Suite result: FAILED. 0 passed; 1 failed; 0 skipped; finished in 3.28ms (1.19ms CPU time)
```

Trace evidence from the same run (`getSlot(ATOM, 5)` before vs after the
shrink→grow round-trip; only `productSnapshot` moves):

```
before: 999997, 999997000000000000, 1000000000000000000000000000000, 0, 0, 1, 0
after:  999997, 1000000000000000000, 1000000000000000000000000000000, 0, 0, 1, 0
```

### 2b. Same test, snapshot assertions temporarily disabled — the VALUE harm

```
Ran 1 test for test/LiqQueue.t.sol:LiqQueueTest
[FAIL: sum of live bid principals exceeds the tier's totalBidAmount: 999997 < 1000000] test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier() (gas: 1055878)
Suite result: FAILED. 0 passed; 1 failed; 0 skipped; finished in 2.17ms (563.38µs CPU time)
```

The tier holds 999,997 CDT; the single bid materialises 1,000,000.

### 2c. Same test, value assertions also disabled — the bidder's exit BRICKS

```
Ran 1 test for test/LiqQueue.t.sol:LiqQueueTest
[FAIL: panic: arithmetic underflow or overflow (0x11)] test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier() (gas: 1111431)
Suite result: FAILED. 0 passed; 1 failed; 0 skipped; finished in 2.26ms (669.50µs CPU time)
```

`retractBid` → `s.totalBidAmount -= retracted` → `999_997 - 1_000_000`.

### 2d. Class detector — the fuzzer finds it on its own (pre-fix)

`forge test --match-path 'test/invariants/LiqQueueInvariants.t.sol' --match-test 'invariant_total_bid_amount_matches_active_sum' --skip CuratorAprRate.t.sol -vv`

```
[FAIL: assertion failed: 4891931 < 4891940]
	[Sequence] (original: 41, shrunk: 5)
		calldata=resizeQueue(uint256)  args=[127355542615715302449]
		calldata=submitBid(uint256,uint256,uint256) args=[…, …, 7794940343750970452467348884104891940]
		calldata=liquidate(uint256,uint256) args=[9, 1400000]
		calldata=resizeQueue(uint256) args=[8523540369841410347018885007559551]
		calldata=resizeQueue(uint256) args=[60723566600408185559219886560070735057542]
 invariant_total_bid_amount_matches_active_sum() (runs: 0, calls: 0, reverts: 0)
```

Five calls: grow → bid at a high tier → partial draw → shrink below it → grow
back over it. The tier holds 4,891,931 and materialises 4,891,940.

And the deterministic non-vacuity test, pre-fix:

```
[FAIL: the regrow must not re-init the LIVE tier 5: 1000000000000000000 != 600000000000000000] test_handler_actions_land() (gas: 1378443)
```

---

## 3. The fix

`contracts/LiqQueue.sol`, `updateQueue` grow branch — one guarded `continue`
(plus the block comment that explains the virginity test):

```diff
             if (maxPremium_ > q.maxPremium) {
                 for (uint256 p = q.maxPremium + 1; p <= maxPremium_; ++p) {
                     PremiumSlot storage s = slots[bidFor][p];
+                    if (s.productSnapshot != 0) continue; // live tier — leave it alone
                     s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
                     s.liqPremium = p * 1e16;
                     s.lastTotal = uint64(block.timestamp);
                 }
             }
```

`LQ.inv_product_snapshot_positive` still holds for every genuinely new tier
(they enter the loop at `P == 0` and are initialised exactly as before).

---

## 4. The wiring fix — and what it exposed

`test/invariants/LiqQueueInvariants.t.sol` `setUp()` never called
`q.initialize(POSITIONS)`. The LiqQueue **constructor explicitly zeroes**
`cfg.positionsContract` (`LiqQueue.sol:812-814`, "cross-organ wiring goes
through `initialize`"), so `config.positionsContract == address(0)` and **every
`liquidate` the handler attempted reverted `NotPositionsContract` into its own
`try/catch` for the entire campaign.**

Measured, pre-wiring: a diagnostic sweep of all 51 tiers after every call over
25,600 calls found **zero** tiers ever in the drawn-but-occupied state
(`bids.length > 0 && productSnapshot < 1e18`). No partial draw ever happened.
Every draw-dependent invariant in that file was vacuous, and the
grow-after-shrink class was unreachable by construction.

Wiring landed:
- `setUp()` now calls `vm.prank(OWNER); q.initialize(POSITIONS);`.
- `liquidate` handler gained a `liquidations` ghost; `test_handler_actions_land`
  asserts it lands AND that it actually leaves a tier with `P < 1e18`.
- `liquidate`'s `maxAmount` is bounded against the LIVE book
  (`max(10_000_000, escrowedBidSupply + 1)`) instead of a fixed 10M ceiling.
  The consume walk fills ASCENDING, so a budget that is always small next to
  the low tiers' escrow parks every partial draw on tier 0/1 — and a tier can
  only be shrunk out of the window if it sits above `MIN_PREMIUM = 1`. The old
  range stays a subrange, so nothing is lost.
- `shrinkQueue` → `resizeQueue`, bounded `[MIN_PREMIUM, MAX_PREMIUM]` in both
  directions, with separate `shrinks` / `grows` ghosts.
- `submitBid`'s premium bound widened `[0,5]` → `[0, MAX_PREMIUM]`. `setUp`
  creates the queue at `maxPremium = 5`, but `resizeQueue` now moves that
  window up to 50, so bids above the live window are legitimate swallowed
  `PremiumAboveMax` reverts and bids at re-exposed tiers are the state the
  detector needs.
- `test_handler_actions_land` now lands, in order: submit@1, submit@5,
  liquidate (drains tier 1, partially draws tier 5), shrink to 3, **grow to 9**,
  retractFull — asserting tier 5's `P` survives the regrow and virgin tier 9 is
  initialised.

### 4a. SEPARATE, PRE-EXISTING issue #1 — the dust-only tier (RESOLVED here)

With `liquidate` finally landing, `invariant_total_bid_amount_matches_active_sum`
immediately failed `assertLe(total - sumLive, nb)` with `1 > 0`: a DUST-ONLY
tier (`nb == 0`, `totalBidAmount == 1`). That state is BY DESIGN — `retractBid`
debits the FLOORED live principal, so the last full retract after a partial draw
strands the floor residue with no bid left to attribute it to. It is pinned by
`test/LiqQueue.t.sol::test_TierMask_DustAfterLastRetract_KeepsBitAndSupply` and
documented on `invariant_active_mask_matches_bids`. The `gap <= nb` clause
demands `gap == 0` when `nb == 0`, which that state cannot satisfy.

Resolution applied: the SAFETY direction `assertGe(total, sumLive)` — the one
that catches this bug — stays UNCONDITIONAL; the tightness clause is gated on
`nb > 0`. Documented inline.

### 4b. SEPARATE, PRE-EXISTING issue #2 — tightness bound at depth (OPEN, needs a ruling)

At the repo's configured invariant settings (`foundry.toml`: `runs = 256`,
`depth = 50`) the suite is **green, 30/30, three consecutive runs**.

At `FOUNDRY_INVARIANT_DEPTH=400` it fails `assertLe(total - sumLive, nb)` with
`2 > 1` on a 16-call sequence of submits / retracts / liquidates with **no
shrink-then-grow-over-a-live-tier at all**. Floor residue from `retractBid`
accumulates across a tier's whole history, so the "each bid can lose at most 1
wei" bound (`gap <= nb`) is not a true invariant once `liquidate` actually
lands. This is NOT caused by this fix — the fix only SKIPS storage writes on
non-virgin tiers and cannot create residue — and it is not the clobber (the
clobber fails `assertGe`, not `assertLe`).

**Left as-is deliberately: relaxing a value-bearing accounting bound on my own
judgment is exactly the call that belongs to the protocol owner.** Repro:
`FOUNDRY_INVARIANT_RUNS=64 FOUNDRY_INVARIANT_DEPTH=400 forge test --match-path
'test/invariants/LiqQueueInvariants.t.sol' --skip CuratorAprRate.t.sol`

---

## 5. Post-fix verification (all run in this worktree)

| Suite | Result |
| --- | --- |
| `test/LiqQueue.t.sol` | ok. **93 passed** (92 on HEAD + the new regression) |
| `test/invariants/LiqQueueInvariants.t.sol` | ok. **30 passed** (×3 consecutive runs) |
| `test/invariants/LqVirtualBidInvariants.t.sol` | ok. 8 passed |
| `test/LqProfile/*` | ok. 15 + 4 + 4 + 16 = **39 passed** |
| `test/Hp50SharedPrincipal.t.sol` | ok. 17 passed |
| `test/W6Stage3LqVirtualBid.t.sol` | ok. 13 passed |
| `test/LiquidationQueueWiring.t.sol` | ok. 3 passed |
| `test/LiquidationEngine.t.sol` | ok. 57 passed |
| `test/gas-audit/*` (`--isolate`) | ok. 30 passed |
| `DeployLiquidationCore.s.sol` | Script ran successfully. Gas used: 40,846,004 |
| `DeployFullSystem.s.sol` | Script ran successfully. Gas used: 162,902,790 |

**Gas: IDENTICAL.** `snapshots/membrane.json` (isolate) diffed key-by-key
against `gas-audit/results/membrane-isolate-N2.json`: 34 keys on each side,
**zero differences**. `updateQueue` is not on the liquidation path.

**Size: LiqQueue 21,881 → 21,899 B (+18).** Under the 21,976 ceiling with 77 B
spare. `audit/size-baseline.txt:46` updated. (`scripts/check-sizes.sh` is
broadly stale on this branch — 11 other contracts, incl. Cdp / Transmuter /
LiquidationEngine / Oracle, already exceed their baselines from unrelated
drift. LiqQueue is not among them after the update. Not touched here.)

## 6. Files changed

- `contracts/LiqQueue.sol` — the virgin-tier guard (+ its comment).
- `test/LiqQueue.t.sol` — `test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier`,
  plus a `SlotSnap` struct + `_slotSnap` helper (unpacking two `getSlot` reads
  into locals in one function blows the via_ir stack).
- `test/invariants/LiqQueueInvariants.t.sol` — `initialize` wiring,
  `resizeQueue`, `grows` / `liquidations` ghosts, supply-relative liquidate
  budget, widened premium bound, extended `test_handler_actions_land`, dust
  carve-out on the tightness clause.
- `specs/verbose/01-credit-core.md` — §2.D.2 virgin-tier-guard paragraph, new
  V-LQ-20 invariant row. (`specs/SPEC_MAP.md` carries no `V-LQ` rows — no
  change needed.)
- `audit/size-baseline.txt` — LiqQueue 21881 → 21899.
