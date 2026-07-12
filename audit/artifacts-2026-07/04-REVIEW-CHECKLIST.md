# Reusable Security Review Checklist — membrane-solidity

Work through this on every pass. Ordered by where this codebase actually broke (see the 2026-07
findings). Complements the repo's `evm-defi-audit` skill — this is the membrane-specific overlay.

## 0. THE top blind spot: omission detection (do this first, mechanically)

The `evm-defi-audit` debug log (#22) and this pass both confirm: **the bugs an LLM auditor misses
are absences** — an accounting mutation with no matching, correctly-bounded token movement. Half the
2026-07 criticals are this class (C1 Staking pays nothing; C5/C4 mint without a bound; C3/C6 transfer
more than they should). Build the parity table explicitly:

> For **every** state-mutating function, list each accounting mutation (`p.amount ±`, `creditMinted ±`,
> `debt_total ±`, `shares ±`, `*Escrow ±`, watermark advances) and confirm each has a **matching**
> `Tokenfactory.mint/burn/send` or `safeTransfer*` — and that the transfer amount is **bounded** by
> the mutation, not caller-supplied.

- [ ] A watermark/index advances but no transfer follows? → **C1 class** (reward computed, never paid).
- [ ] A mint/send amount is caller-supplied with only a `> 0` check? → **C5 class** (unbounded mint).
- [ ] An increment and its paired decrement use **different bases** (principal vs principal+interest)?
      → **H1 class** (ledger drift → cap bypass).
- [ ] A value is capped for one argument but the sibling argument passes the raw amount?
      → **C3 class** (over-seizure). Grep every multi-arg cross-organ call for cap-consistency.
- [ ] A reserve/escrow is netted in one branch but not its siblings? → **C6 class**.

## 1. Access control & mint authority

- [ ] Every `Tokenfactory.mint`/`burn` site: caller-gated AND amount-bounded? (C4, C5)
- [ ] Owner-check nested inside a conditional that an attacker controls? (C4: `if (vp_provided)`)
- [ ] Keeper/crank functions gated? (H13: `accruePool` was not)
- [ ] `initialize` on cloned contracts caller-restricted, or deploy+init provably atomic? (L10)
- [ ] Per-asset wiring (`setAssetToken` etc.) timelocked like cross-organ wiring? (M5)

## 2. Reward / share / index accounting

- [ ] New depositor's reward-debt / watermark initialized at deposit time? (C2: it wasn't → snipe)
- [ ] Index-keyed state survives array reshuffles (swap-and-pop)? (H9: `lastIdx` desynced)
- [ ] Partial-action amount actually used to select what's affected? (H10: `unstake` ignored it)
- [ ] First-depositor / share-inflation defended (virtual shares + dead shares)? (vaults: yes ✔)
- [ ] Post-slash/wipeout share mint can't resurrect stale supply against a new depositor? (H15)

## 3. Withdrawal / payout correctness

- [ ] `withdraw`/`redeem` enforce `maxWithdraw`/`maxRedeem`, revert on shortfall? (H11: silent partial)
- [ ] Escrow/reserved balance netted from **every** payout branch, not just one? (C6)
- [ ] Payout amount bounded by the caller's own position, not a pooled total? (H6)
- [ ] Rounding favors protocol over exiting user? (vaults: yes ✔)

## 4. Liquidation cascade

- [ ] Collateral offered to the queue capped to the partial-repay target on **all** args? (C3)
- [ ] Bad debt routed to exactly one sink (mutual exclusion across sinks)? (M2)
- [ ] Cascade external calls `try/catch`-isolated so one absorber can't brick all liquidations? (H5)
- [ ] Per-position unbounded growth (segments, venues, bids) can't push `liquidate()` past block gas?
      (H2 segments, H8 bids)
- [ ] Auction/premium tier actually affects payout (not dead code)? (H7: `liqPremium` inert)

## 5. Oracle & price safety

- [ ] Circuit breaker / `isPriceSafe` consulted on **every** price-read path, not just legacy? (M1)
- [ ] Route ranking uses manipulation-resistant TWAP depth, not spot `liquidity()`? (H12)
- [ ] Deviation anchor decays / can't be ratcheted by permissionless commits? (H14)
- [ ] Chainlink: `answer > 0`, `updatedAt` fresh, `answeredInRound >= roundId`, L2 sequencer-uptime? (L13)
- [ ] Depeg handling: quote-asset par-fallback can't mask a real depeg? (L12)

## 6. Arithmetic

- [ ] `unchecked` blocks contain **only** provably-safe ops (no user-influenced mul/add)? (L9)
- [ ] Wrapping accumulators subtracted in the same modulus, not widened-then-checked? (M4)
- [ ] Division-by-zero guarded on every ratio? (Math.sol/V3PoolSelector: yes ✔)
- [ ] Precision helper (`mulRatio`) used consistently, not raw `a*b/c` in solvency/cap math? (L2, Info)

## 7. Bootstrap / genesis / edge states

- [ ] Zero-state (`cdt_minted==0`, empty basket, `totalVt==0`) can't permanently brick the system? (L1)
- [ ] Dead/removed protections (freezeTimer, clawback burn) — is the surrounding logic assuming they
      still fire? (L4, C5)

## 8. CEI & reentrancy

- [ ] State fully updated before external calls / token pushes in a loop? (L3)
- [ ] Entry points `nonReentrant`; un-guarded internals single-trusted-caller only? (mostly ✔)
- [ ] Push-vs-pull direction pinned once at each cross-organ hand-off (never transfer+pull)?
      (evm-defi-audit debug #27)

---

### How to run the next pass (cheap + thorough)

1. Read **03-KNOWN-BY-DESIGN.md** first — suppress design-intent false positives.
2. Fan out one read-only Sonnet agent per cluster (see 02 for the 7 clusters); pass each the
   known-by-design register and this checklist.
3. Require `file:line` + failure scenario + load-bearing lines; **no file dumps**.
4. Re-verify every Critical + top High against source directly before recording (that's the
   expensive-model step — everything upstream is Sonnet).
5. Diff against this folder's 01-FINDINGS to see what's newly introduced vs already known.
