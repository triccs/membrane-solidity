---
name: evm-defi-audit
description: Systematic security auditing of Solidity/EVM DeFi contracts. Use when the user asks to audit Solidity contracts, review EVM contract security, or check for vulnerabilities specific to Ethereum-style smart contracts. Mirrors the CosmWasm contract-audit skill's methodology but targets EVM-specific findings (reentrancy, ERC20 quirks, signature replay, CEI violations, MEV, donation attacks). Updates itself with "debug finds" from each audit session — the bottom of this file accumulates real findings to inform future scans.
---

# EVM DeFi Audit Skill

Solidity-specific audit methodology. Patterns synthesized from common public DeFi audit findings (Sherlock, Code4rena, Spearbit, Trail of Bits, OpenZeppelin, Consensys Diligence) and from real findings on the Membrane port.

> **Related:** `contract-audit` (membrane-core) is the CosmWasm analogue. A security audit is orthogonal to a *parity* audit — run the global `port-parity-audit` skill to catch coverage gaps a security pass misses. Chain-agnostic quick checklist: `~/claude-knowledge/defi-audit/defi-lending-audit-checklist.md`.

**Token-efficiency rule**: Read ONLY the reference file relevant to the current investigation. Each reference is self-contained.

## Reference files (read on-demand)

| File | Read when | Size |
|---|---|---|
| `references/solodit-checklist.md` | Primary reference — 109 distilled checks from Cyfrin Solodit for Lending/CDP/Stablecoin protocols. Read this BEFORE any contract-specific scan. Grouped by category: Donation, Front-running, Price Manipulation, Reentrancy, Replay, Sandwich, Access Control, Array/Loop, Math, AMM/Swap, FlashLoan, Lending, Oracle, AAVE/Compound, ERC20 | 139 lines |
| `references/cyfrin-full-checklist.json` | Full Cyfrin audit checklist (15 categories, 268KB). Search via `jq` when you need patterns OUTSIDE the distilled 109. | 7000+ items |
| `../../../audit/seed-corpus/README.md` | **The self-hardening loop.** How this skill is measured: real historical findings re-injected as labeled mutants, scored on recall (do we catch them?) + precision (do we cry wolf on clean code?) + calibration. Read before any spec/skill-hardening pass. This is the L8 analogue of the formal-verification skill's L7 mutation gate. |

## Self-hardening (how this skill stays honest)

This skill is **measured, not assumed**. Every finding it has ever produced lives in
`audit/seed-corpus/` as an injectable mutant with a known answer. The loop:

1. Re-inject each historical finding into the (now-fixed) source — one mutation at a time.
2. Audit the mutated code **blind** (the auditor never sees the corpus, the rubric, or the
   `## Debug finds` log — that would leak answers) across decorrelated context framings.
3. A judge scores caught/missed against the seed's rubric → **recall** (gate: Critical 100%,
   Major ≥ 90%), plus **precision** on clean controls and **calibration** (Brier).
4. **Every miss becomes a new entry below in `## Debug finds`** (a concrete grep + property),
   so the next scan has a hook. That feedback edge is the self-hardening.

Run it via the `audit-recall` workflow (`.claude/workflows/audit-recall.js`) — it's expensive
(per-seed worktree + build), so it runs on explicit opt-in, typically before a launch gate.

> **Independence caveat:** spec, implementation, and these auditors are all Claude. Decorrelation
> is reconstructed by context-framing only (see corpus README §3), not by model diversity. Treat
> L8 recall as a competence floor, not a safety proof.

---

## Audit Pipeline

### Step 1: Classify (1 minute)

| If the contract... | It's a... | Top scan priorities |
|---|---|---|
| Manages collateral + debt positions | **Lending/CDP** | Liquidation, oracle, access control, bad-debt accounting |
| Pools liquidity for token swaps | **DEX/AMM** | Refund/donation, swap math, K-invariant manipulation |
| Offers leveraged trading | **Perpetuals** | Funding-rate skew, position tracking, oracle latency, bad debt |
| Tokenizes staked assets | **Liquid Staking** | Slashing accounting, rewards, unbounded validator iteration |
| Distributes rewards / vaults | **Staking/Vault** | Reward-share math (donation attacks), CEI, unbounded loops |
| Bridges/escrows cross-chain | **Bridge** | Signature replay, message ordering, finality assumptions |

### Step 2: Rapid scan (10 minutes, parallelizable)

Run all scans below. Don't skip any — missing a critical is worse than a few extra tokens.

**Scan A — Access control surface**

```
grep -nE "function [a-zA-Z_]+.*external|function [a-zA-Z_]+.*public" <contract>.sol
```

For each external function, check:
- Is there a modifier (`onlyOwner`, `onlyRole`, etc.) OR an inline `msg.sender ==` check?
- If neither, this is a finding (unless the function is intentionally permissionless, e.g., `liquidate`, `distribute`, `harvest`).

Also check `setX` functions — if they configure trusted addresses or pricing parameters, they MUST be admin-gated.

**Scan B — Reentrancy / CEI**

```
grep -nE "\.call\(|\.transfer\(|\.send\(|safeTransfer|safeTransferFrom|\.mint\(|\.burn\(" <contract>.sol
```

For each external call:
1. Identify whether state is mutated BEFORE or AFTER the call.
2. State mutations AFTER → potential reentrancy.
3. Check whether the contract uses `ReentrancyGuard` / `nonReentrant`.

Reentrancy ALWAYS matters when the called token is:
- Untrusted (any ERC20 that the protocol accepts).
- Hook-enabled (ERC777, ERC1363, ERC4626 with custom logic).
- The CALLER itself (any external contract you `.call(data)` with no length restriction).

Reentrancy is OK when:
- The token is protocol-owned and known-pure ERC20.
- State is fully committed before the call (true CEI).

**Scan C — ERC20 third-party quirks**

```
grep -nE "IERC20|safeTransfer|approve\(" <contract>.sol
```

Pitfalls to check for each ERC20 integration:
- **Fee-on-transfer**: `safeTransferFrom(user, vault, 100)` → vault receives < 100. Vault accounting drift. Mitigation: read pre/post balance.
- **Non-standard return**: USDT-style `transfer()` returns no bool. `safeTransfer` handles this; raw `.transfer` does not.
- **Approve race**: `approve(spender, X)` → must zero first if non-zero allowance exists. OZ `safeApprove` is deprecated for this reason. Use `forceApprove` or `approve(0)` then `approve(X)`.
- **Approve revert vs return-false**: Some tokens revert, some return false. Always check the return path.
- **Decimals mismatch**: Don't assume 18 decimals. Read `token.decimals()` if scaling.

**Scan D — Unbounded iteration / DoS**

```
grep -nE "for *\(|while *\(" <contract>.sol
```

For each loop:
- Is the iteration bound user-controlled (array length, mapping size)?
- Is the bound capped by a constant or governance-set limit?
- Worst case: how many iterations? If > 10K, gas-DoS risk.
- Pay attention to loops that scale with HISTORY (epoch count, transaction count) — these grow forever.

**Scan E — Math + precision**

```
grep -nE "mulDiv|mulRatio|/|\.div\(" <contract>.sol
```

For each division/ratio:
- Is the divisor checked for zero before use?
- Is rounding direction correct for the protocol's safety bias?
  - Round DOWN when computing user OUTPUTS (don't over-pay).
  - Round UP when computing user OBLIGATIONS (don't under-charge).
- For percentages, is the result clamped to a sane range (e.g., ≤ 100%)?

**Scan F — Oracle integration**

```
grep -nE "getPrice|latestAnswer|latestRoundData|observe\(|slot0\(|twap" <contract>.sol
```

For each price read:
- **Staleness check**: `block.timestamp - updatedAt ≤ window`?
- **Sequencer-down protection (L2)**: on Optimism/Arbitrum, check the sequencer uptime feed.
- **Negative price guard**: Chainlink's `answer` is int256 — reject `answer <= 0`.
- **Decimals scaling**: Chainlink USD feeds are 8 decimals; protocol typically wants 18. Scale via `*10^(18-decimals)`.
- **Single-source risk**: If only one oracle, that's a SPOF. Prefer multi-source with deviation cap.
- **Spot price**: NEVER use `getReserves()` or `slot0()` directly — flash-loan manipulable. Use TWAP or external oracle.

**Scan G — Donation / first-depositor / share-inflation attack**

ERC4626 vaults, share-minting AMMs, and any "deposit-to-shares" pattern are vulnerable:
- First depositor deposits 1 wei, gets 1 share.
- Attacker donates 1 ETH via direct transfer to the vault.
- Second depositor's shares are computed as `amount * totalShares / totalAssets` → rounds to 0 → attacker gets victim's deposit.

Mitigation: mint dead shares on first deposit, or read total-assets via internal accounting (not balance).

```
grep -nE "totalSupply\(|balanceOf\(this|totalAssets|mintShares|_mintShares" <contract>.sol
```

**Scan H — Signature replay**

For any `recover`, `ecrecover`, `permit`, `verifySignature`:
- Does the signed payload include a nonce or deadline?
- Does the payload include `block.chainid`?
- Is the signer recovered with `ecrecover` (vulnerable to malleability) or `OZ ECDSA.recover` (rejects high-s)?
- Is there replay-protection across forks (chainid in domain separator)?

**Scan I — Formula direction & boundary fire**

```
grep -nE "feeRate|premium|bonus|Fee\b|repay.*mulDiv|targetLtv|delta" <contract>.sol
```

For every fee/premium/rate/sizing formula:
- Re-derive it from its one-line defining identity or target condition ("post-liq LTV ≤ borrow LTV", "f = L/M − 1") before sign-off — a plausible ratio of the right two variables passes monotonicity tests with the direction inverted (find #42).
- If a post-condition guards the action, an under-sized formula converts to a liveness DoS (revert loop), not a wrong balance (find #40).
- Verify every cap/clamp in the formula is REACHABLE at the boundary — a cap that cannot fire is untested by construction (find #46).

**Scan J — Zero-default & never-wired sweep**

```
grep -nE "function set[A-Z][a-zA-Z]*\(" <contract>.sol
```

- For every settable address/denom/param: trace each read site with the value still unset/zero. Revert-or-explicit-flag is fine; a *plausible economic default* (peg price, silent skip, 0 fee) is a finding (finds #43, #41).
- For every `onlyX`-gated setter: grep X's code for the call. A permission with zero production callers is a liveness bug wearing an access-control costume (find #41).
- For every struct construction/merge site: a literal `0`/default where a registry or config governs that field is a dead-subsystem candidate (find #39).

**Scan K — No-op invariant stubs**

```
grep -nrE "return true;.*(STRUCTURAL|structural|enforced at)" test/ contracts/
```

- Each stubbed invariant is an audit TARGET, not an assurance: enumerate every writer of the protected state — user actions AND liquidation/keeper/admin paths — and demand a post-condition on each; any writer without one is the gap the stub is hiding (find #38).

### Step 3: Read and trace

For each Step-2 hit:
1. Read the full function body (50+ lines surrounding).
2. Trace the flow end-to-end across function boundaries.
3. Check for mitigations elsewhere (modifiers on callers, off-chain validation, etc.).
4. Verify exploitability — what's the actual attack? What's the smallest input that triggers it?

Only read a reference file when you need detailed pattern comparison.

### Step 3.5: Cross-contract / system-level pass (do NOT skip — Steps 1–3 are per-contract and structurally miss this)

A per-contract scan finds "an accounting mutation without a matching transfer." It **cannot** find a bug that lives in the *seam* between two contracts — a feedback loop, a cross-tx race, a shared-inventory collision, or two organs that disagree about the same ledger. Those are the highest-severity, lowest-detection-rate findings (protocol insolvency / death-spiral class), so run this pass explicitly on any multi-contract system.

Method: **map the seams, then interrogate each for the four blindspot classes.** Fan out one reader per seam (cheap model, returns conclusions + `file:line`, never dumps), then synthesize the loop yourself.

**Seams to map (adapt to the system):**
1. **Price reflexivity** — does a liquidation/swap sell into the *same* pool the oracle reads? Same oracle *instance* for the actor that moves price and the check that consumes it? Trace the TWAP window: it delays but does not break a loop.
2. **Control loops** — every controller (credit-price, supply-cap, rate/peg bump). For each: is its output an *input* to something that changes its own input? Classify **stabilizing (negative fb)** vs **amplifying (positive fb)**. Note the permissionless/cadence lever (who can `poke`/`accrue`/`crank`, how often).
3. **Bad-debt / reserve ordering** — the absorption cascade across organs. Can a depositor front-run the cascade (exit before the loss reaches their tranche)? Do multiple sinks double-count one shortfall? Do refill epochs collide / invert seniority? Is the reserve a *shared balance* three flows draw on?
4. **Reward / vote reflexivity** — is stake-for-voting the *same* weight as stake-for-revenue? Does a distribution revert-strand all sinks or isolate each? Can the same revenue be claimed through two front doors?
5. **Shared-inventory contention** — enumerate every balance/bound with ≥2 authorized callers (swap inventory, sell-wall router, mint quota, conversion cap). Under stress, do housekeeping flows starve the critical flow (peg defense, liquidation)?
6. **Single-target / multi-source sizing** — one budget/target/quota consumed by several flows (a repay target fed by venue recall + collateral sale + sell wall; a mint quota drawn by several minters). Check the target's cap formula against EACH source's own capacity bound — a cap derived from one source's economics (collateral value) silently strands the others (recallable venue capital, find #46). Porting note: parity with a source-of-truth is not safety if the port unified plumbing the source kept separate.

**The four blindspot classes to test each seam against:**
- **Reflexive loop** — output feeds an input that amplifies it. Ask: does it close on the *same address/block*, or is it only delayed by a TWAP/window? A delay is not a fix.
- **Timing race** — N permissionless levers that feed one computation and can be **bundled in one tx** (e.g. `accrue` + `poke` + `liquidate` all hitting the same LTV eval). Enumerate what's independently callable back-to-back.
- **Shared-inventory collision** — two legitimately-authorized flows exceed one balance; with try/catch now common, the failure mode is a *silent drop*, not a revert.
- **Cross-organ accounting desync** — two contracts track "the same" quantity (outstanding debt, minted supply) but update on different events. Grep every increment AND decrement site of the shared ledger in *both* contracts; a ledger that only one organ decrements is monotonic drift.

**Output discipline:** for each loop state explicitly (a) does it close or merely delay, (b) can one actor trigger and profit within a bounded block count, (c) what breaks it if anything. Verify the 2–3 load-bearing claims by reading the cited lines yourself before rating — cheap explorations mis-cite.

### Step 4: Classify severity

| Severity | Trigger |
|---|---|
| **Critical** | Direct loss of funds, protocol insolvency, permanent DoS |
| **Major** | Incorrect state for non-trivial inputs, temporary DoS, broken invariant |
| **Minor** | Best-practice violation, gas waste, suboptimal pattern |
| **Informational** | Code quality, naming, NatSpec gaps |

### Step 5: Report

Use the exact format from the CosmWasm `contract-audit` skill (executive summary + summary table + detailed findings + positive observations).

---

## Debug finds (lessons learned, updated per audit session)

This section is a living log. After each audit, append non-obvious findings here so the next audit benefits.

> **Governing rule:** every bug — from here or anywhere — must follow the **bug-to-hardening protocol** in `formal-verification/SKILL.md`: an instance regression, a *class detector* wired into `forge test` (an entry here with a concrete grep + property counts), and a negative-control proving the detector fails on the bug. A `Debug finds` entry with no enforceable hook is half a fix.

### 2026-05-10 — Membrane port audit (this session)

1. **`recordRevenue` missing access control** (RevenueDistributor):
   - Pattern: a function that increments an accounting accumulator with no actual asset transfer. Anyone can inflate the accumulator with `amount = type(uint128).max`. Down the line, `distribute()` operates on the inflated number.
   - Lesson: scan ALL functions that mutate state (not just those that transfer assets) for access control. Permissionless state-mutating functions need `onlyRevDist` / `onlyCdp` / equivalent role gate.

2. **`swapForFee` declared but doesn't pull or transfer** (Auction):
   - Pattern: function takes a `paid` argument but never `.safeTransferFrom`s it from the caller, and computes a `payout` that never gets transferred either. State (`feeAuctions[denom].auctionAssetAmount`) decrements as if the swap happened.
   - Lesson: every "swap" or "exchange" function MUST have BOTH a `safeTransferFrom(caller, ...)` for the input AND a `safeTransfer(caller, ...)` for the output. Anything less is accounting drift waiting to ship.
   - In this case the port agent flagged it as a Phase D wiring gap. Confirm wiring before mainnet.

3. **`claimRefill` iterates unbounded epoch history** (Transmuter):
   - Pattern: claim function walks from `epoch = 1` to `latest = epochId[asset]`. As haircut events accumulate over the contract's lifetime, gas cost grows linearly.
   - Lesson: any per-user claim that loops over a global counter (epochs, rounds, ticks) needs a `lastClaimedEpoch[user][asset]` cursor so each call walks ONLY new history. Without it, claims become gas-prohibitive at scale.

4. **Zero `ReentrancyGuard` across 8 production contracts** (Membrane port):
   - Pattern: the port uses internal libraries (Tokenfactory) for transfers, follows CEI in most paths, but doesn't use OZ's `ReentrancyGuard`.
   - Lesson: for any contract accepting arbitrary ERC20 collateral (LiqQueue, CDP withdrawal paths), add `nonReentrant` defensively. CEI is a best-practice fallback, not a guarantee — gas-heavy paths can drift over time.

5. **via_ir loop-invariant hoisting of `block.timestamp`** (Foundry test pattern):
   - Pattern: `vm.warp(block.timestamp + N)` inside a loop, OR a captured `t0 = block.timestamp` reused across iterations, gets hoisted by the IR optimizer. Subsequent warps land at stale values.
   - Lesson: in test loops with timelock advancement, use `skip(N)` from forge-std (which is a function call the optimizer can't hoist), NOT inline `vm.warp(block.timestamp + N)`.
   - Same pattern hits when computing `expectRevert` arguments from `block.timestamp` — capture into a uniquely-named local FIRST.

6. **`vm.prank` consumed by inline view-call** (Foundry test pattern):
   - Pattern: `vm.prank(OWNER); cdt.grantRole(cdt.MINTER_ROLE(), x)` — the inner `cdt.MINTER_ROLE()` view-call consumes the prank, so the actual `grantRole` runs as the test contract, not OWNER.
   - Lesson: cache the role into a local FIRST: `bytes32 r = cdt.MINTER_ROLE(); vm.prank(OWNER); cdt.grantRole(r, x);`.
   - Symptom when missed: tests silently produce wrong behavior (role doesn't get granted), and downstream assertions fail with confusing messages ("role not granted") rather than "prank wrong." High debug cost.
   - Resurfaced in `audit/CL4-LIQQUEUE-TESTS.md` (2026-05-15) — recurring pattern when wiring token roles in test setUp.

7. **Internal-pure-library reverts can't be caught by `vm.expectRevert`** (Foundry test pattern):
   - Pattern: a `library Foo { function bar() internal pure { revert(...); } }` call gets inlined at the test-contract callsite; `vm.expectRevert()` can't catch reverts that occur in the test contract itself.
   - Lesson: wrap library calls in an external method on the test contract: `function _callBar() external pure { Foo.bar(); }` then `vm.expectRevert(); this._callBar();`.

8. **Wide public structs hit Yul stack-too-deep under coverage** (Solidity 0.8.x):
   - Pattern: `StructWith16Fields public x;` generates a multi-return auto-getter; under `forge coverage --ir-minimum`, the extra source-map slots push the codegen past the EVM stack limit.
   - Lesson: for storage structs with >10 fields, declare as `internal _x` and expose via a single `function x() external view returns (StructName memory)` — single memory-pointer return bypasses the stack pressure.

9. **Auto-CB-trip branch unreachable when `cbTripThreshold >= maxDeviation`** (Oracle deviation logic):
   - Pattern: a flow like `if (dev > maxDeviation) revert; if (dev > cbTripThreshold) trip();` — the second branch only fires when `cbTripThreshold < maxDeviation`, but the constructor enforces `cbTripThreshold >= maxDeviation`, making the trip-on-set branch dead code.
   - Lesson: when a contract has multiple coupled thresholds, document the ordering and mark structurally-unreachable branches in NatSpec. Reviewer expectation: each branch is reachable OR explicitly justified.

10. **`block.timestamp` inside a TWAP read produces a "fresh-by-construction" timestamp** (Oracle TWAP):
    - Pattern: `_readUniswap` sets `out.updatedAt = block.timestamp` after a successful `observe()`. Any staleness check against `block.timestamp - out.updatedAt` is trivially zero — dead check.
    - Lesson: don't apply a generic "staleness window" to TWAP reads. The TWAP is the time-weighted average UP TO NOW; if `observe()` succeeded, it IS fresh by definition. Staleness windows apply ONLY to push-style oracles (Chainlink) and operator-fallback caches.

### 2026-05-10 — full Phase D+E audit (5 parallel agents)

11. **"Compute-but-no-transfer" — a SYSTEMIC port-time bug class** (CDP, Auction, LiqQueue, LiquidationEngine):
    - Pattern: when porting a Quint state-machine to Solidity, contracts mutate accounting state (`p.amount += X`, `pendingRevenue -= Y`) but the corresponding asset transfer (`safeTransferFrom`, `safeTransfer`, `mint`, `burn`) is omitted. Five separate occurrences in this port — `Cdp.repay/deposit/closePosition`, `Auction.swapForFee`, `LiqQueue._drainSlot`, `LiquidationEngine._step9_feeTransfer`, `LiquidationEngine._step4_lqQueue → q.liquidate` (burns bidder CDT, never delivers collateral).
    - Root cause: Quint abstracts transfers as `Msg_BankSend({to, denom, amount})` queued onto `msg_queue`. Port agents implemented the state mutations but forgot to wire the corresponding `Tokenfactory.*` call on the EVM side.
    - Lesson: for every Quint action emitting a `Msg_BankSend`/`Msg_Tokenfactory_*`, the EVM port MUST have a matching `Tokenfactory.send/pull/mint/burn` call inline. Audit scan: grep `Msg_BankSend\|Msg_Tokenfactory` in the corresponding `.qnt`, then grep `safeTransfer\|safeTransferFrom\|Tokenfactory\.\|mint\|burn` in the `.sol`. Count parity per action.

12. **"Caller-supplied oracle inputs" — same class** (CDP, LiquidationEngine):
    - Pattern: external function takes `(bytes32[] denoms, uint256[] prices)` as calldata and passes them straight into `insolvent()` / `avgMaxLTV()`. Attacker quotes price=0 to free-liquidate any position; price=max to mint unbounded debt.
    - Root cause: Quint actions accept `prices` as parameters (state-machine modeling shortcut for "assume the oracle gave us these"). The Rust source queries the oracle inline via `deps.querier.query_wasm_smart(...)`. The port agent took the Quint signature verbatim and exposed prices externally.
    - Lesson: when a Quint action signature includes `prices: List[(Denom, Price)]` or `denoms`, replace it with an INTERNAL oracle query (`oracle.getPrice(asset)` for each collateral). External function must not accept prices as user input.

13. **Permissionless `accrueInterest(elapsed)` with caller-supplied elapsed** (Cdp.accrue):
    - Pattern: `function accrue(uint256 elapsed) external { debt.accrueInterest(elapsed); }` — anyone can call with any `elapsed`. Inflates `pending_revenue` linearly or, when called with `elapsed=1`, freezes the accrual window by setting `last_accrued = block.timestamp`.
    - Lesson: time-based accumulator inputs must be derived inside the contract (`block.timestamp - last_accrued`), not accepted from the caller. Cross-organ delegations that pass `elapsed` through inherit the attack surface.

14. **Permissionless `recordRevenue(asset, amount)` inflates downstream `burn(this, X)` revert chains** (RevenueDistributor):
    - Pattern: an accounting-only function with no asset transfer increments a counter. Downstream actions assume the counter is bounded by the contract's actual CDT balance and call `burn(address(this), amount)`. Attacker inflates the counter → downstream burn reverts → DoS of the bad-debt cascade.
    - Lesson: any accumulator-only function needs caller auth gates. Specifically: if `counterX` is later used as input to `burn(address(this), counterX)` or similar, the function that writes `counterX` must be gated.

15. **Advisory intent flow — request stored, never read** (Transmuter switching intents):
    - Pattern: contract has `requestSwitch` / `executeSwitch` / `cancelSwitch` storing entries in `switchingIntents`. But the exit path (`exitVault`) never reads `switchingIntents` or `userIntentIndex` — the 14d+2d delay is advertised but not enforced.
    - Lesson: grep for the READ side of every state mapping. A storage-write surface with no read is a dead feature; in security contexts it's worse — protocol-described mitigations that don't actually apply.

16. **Permissionless trip-circuit-breaker with caller-fabricated `observedPrice`** (Oracle.tripCircuitBreaker):
    - Pattern: function accepts `observedPrice` from any caller, compares against cached fallback, and trips the CB if deviation exceeds the threshold. No on-chain attestation of the observed price — attacker provides any value > trip-threshold % off and freezes every `whenPriceSafe` consumer.
    - Lesson: any "tripCircuitBreaker(externalPrice)" pattern must re-read the on-chain primary (UV3/Chainlink) inside the function, not trust the caller's number. Otherwise restrict to `onlyOwnerOrGovernance`.

17. **Loss-index NEVER resets across auction events** (LtvDisco.depositLossIndex):
    - Pattern: a slashing accumulator (`deposit_loss_index[asset]`) increments per auction fill, then stays elevated forever. Fresh deposits via a 1:1 raw-to-VT mint get instantly haircut by the historical index. New entrants effectively pay for past slashes.
    - Lesson: ERC4626-style share-mint on entry: `vtMinted = amount * 1e18 / (1e18 - loss_index)`. Then `effectiveBalance = raw * (1 - loss_index)` lands correctly for new and old entrants. Without the entry-time scaling, the contract drifts harder with each haircut.

18. **Asymmetric freeze-lift across termination paths** (Disco + Auction):
    - Pattern: a per-asset freeze flag (`assetAuction[asset].active = true`) is set on auction start, lifted on the "happy path" termination (`cdtCovered`), but not on alternative terminations (`mbrnExhausted && !cdtCovered`, admin force-close). Asset becomes permanently locked.
    - Lesson: when an admin/operator path can clear state, audit EVERY termination path for the matching state-lift. Pair the flag-set with a "flag-lift in any termination" invariant; symmetry-test in invariant suite.

19. **Liquity-port omission — `_drainSlot` deletes bidder claims** (LiqQueue):
    - Pattern: a Liquity-style premium-tier liquidation queue. The drain path resets `productSnapshot` / `currentEpoch` per slot and calls `delete bidIndex[asset][bidId]`. The recovery state (`epochScaleSum`) is WRITE-ONLY — no reader exists, so bidders cannot reconstruct their unaccrued collateral after a drain.
    - Lesson: when porting forked codebases (Liquity, Uniswap V3 TickMath, Compound interest accrual), grep for the READ side of every storage var the original protocol writes. Missing readers = missing user-facing recovery.

20. **`redeem` with `tokenAmount == 0` silently burns points** (PointsSystem):
    - Pattern: `redeem(points)` computes `tokenAmount = mulDiv(points, rate, 1e18)`. If `points * rate < 1e18`, tokenAmount floors to 0. `_safeTransfer` short-circuits on amount==0 returning true. Balance decrement commits, user loses points for no token.
    - Lesson: any `mulDiv`-based conversion from "user units → external units" must check `result > 0` before debiting the user-side balance. Same hazard in ERC4626 `withdraw`/`redeem` if shares→assets rounds to zero.

21. **Cascade architectures need `nonReentrant` on every callback hook** (CDP bad-debt cascade):
    - Pattern: CDP calls 5 external organs in sequence (`reserve → disco → junior → senior → haircut`). Each call is to a trusted protocol contract today — and the frozen-core doctrine forbids proxies/upgrades (specs/AUTONOMOUS_COLLATERAL.md), so "upgraded callee" is not the threat model here. The reachable reentry paths are the settable cross-organ addresses (a mis-wired or governance-replaced callee before the SET-ONCE sinks lock) and token callbacks at the system's edges. Without `nonReentrant`, partial state across organs could be observed.
    - Lesson: even when all callees are protocol-owned, defensively add `nonReentrant` to the entry points of cross-organ cascades. Cheap insurance against future drift.

### 2026-06-09 — L8 audit-recall campaign (the self-hardening loop's first clean run)

22. **Blind auditors catch ADDED-bad-input bugs but MISS OMISSION bugs** (L8 recall measurement):
    - Pattern: the `audit-recall` campaign re-injected 7 historical Cdp findings as mutants and scored blind auditors. Result: the auditor **caught `CDP-C-3`** (caller-supplied prices — a *positive*, added bad parameter; Brier 0.01) but **missed every `missing-asset-transfer` mutant** (`CDP-C-1` repay, `CDP-C-2` deposit, `CDP-C-5` closePosition, `CDP-C-6` liquidate) and `CDP-M-5`/`M-7`. The deleted-burn/deleted-transfer bugs are *absences* — there's no token to flag, you have to notice something MISSING in 3000+ lines.
    - Lesson: this is the single most important blind spot for an LLM auditor on a port. **Make omission-detection an explicit, mechanical step, not a hope.** For EVERY state-mutating action, build the parity table: does each accounting mutation (`p.amount ±`, `creditMinted ±`, `debt_total ±`) have a matching `Tokenfactory.pull/send/mint/burn` or `safeTransfer*`? A mutation with no paired transfer IS the finding. This is the same check as #11/#12 above — but #11/#12 live in this (hidden-from-auditor) log, so the *method* must be pushed into the auditor's scan prompt, not just recorded here. (Done: `audit-recall.js` framing now reads Steps 1–3 of this file, excluding `## Debug finds`.)
    - Meta: the loop did its job — it converted "we hope the auditor is good" into a measured, specific, reproducible weakness with a concrete fix. Re-run after the framing change should move `missing-asset-transfer` recall up.

23. **The clean-precision control is itself a real audit** (L8 precision pass, 0.80 precision):
    - Pattern: auditing the *unmutated* production `Cdp.sol` as a precision control surfaced 4 judge-CONFIRMED grounded issues (1 false positive → 0.8 precision): (F1) `liquidate` unconditionally `delete p.collateral_assets` + decrements by FULL stored amount without reading what the engine actually seized → borrower residual-collateral loss (in-code comment already self-flags it Major); (F2) `withdraw` price-safety asymmetry — `_requirePriceSafe` only on withdrawn denoms, but final solvency reads ALL collateral via `_resolvePrices` with no safety guard; (F3) `deposit` credits collateral when `assetToken[denom]==0` without pulling tokens (bootstrap-window phantom-collateral mint); (F4) fee-on-transfer over-credit (governance-gated, low likelihood).
    - Lesson: run the precision control on production code at every campaign — it doubles as a live audit. Triage F1/F2/F3 against the Rust source before launch. *(These are findings about CURRENT source, not seeds — route to the audit backlog.)*

### 2026-06-19 — UniswapV3SellWallRouter (DEX sell-wall adapter)

24. **Swap-the-passed-amount, not the held-balance → fee-on-transfer brick** (DEX adapter):
    - Pattern: a "caller transfers tokenIn first, then calls swap(amountIn)" adapter approves and swaps the *passed* `amountIn`. If `tokenIn` is fee-on-transfer, the adapter received `< amountIn`, so the router's `transferFrom(adapter, amountIn)` reverts — bricking the whole liquidation/flow. Also breaks if the caller over/under-sends.
    - Lesson: a pull-then-act adapter should swap `min(amountIn, IERC20(tokenIn).balanceOf(address(this)))` and derive any slippage floor from THAT, not the passed value. Capping at `amountIn` also stops a stray donation from being swept into the swap.

25. **Adapter holds no funds, but add `sweep` + cap anyway** (DEX adapter, stuck-token):
    - Pattern: an atomic swap adapter (approve → exactInput → reset approve, all in one `nonReentrant` call) holds nothing between calls, so "stuck tokens" seems impossible — until a stray/donated transfer lands. No recovery path = permanently stuck.
    - Lesson: even stateless-between-calls adapters want an `onlyOwner sweep(token, to)`. Cheap, and the only way to rescue mis-sent tokens.

26. **Positive: slippage floor MUST reference TWAP, not the swap's own spot** (DEX adapter, MEV):
    - Pattern: when an adapter is the *sole* slippage gate (caller passes `minOut = 0`), the floor `expectedOut = amountIn * priceIn / priceOut` must use the protocol's **median-route TWAP oracle**, never a fresh Quoter/`slot0`. A spot reference lets a sandwich move both the pool AND the floor. With a TWAP floor, even a 90%-loose bound caps extractable value at the discount vs a manipulation-resistant price. `deadline = block.timestamp` is correct here because the swap is atomic *inside* the liquidation tx (it never sits in the mempool as its own tx).

### 2026-06-20 — RevenueDistributor sub-sink wiring (docket #4)

27. **Push-then-pull double-transfer at a cross-organ boundary — masked by a non-pulling mock** (RevenueDistributor → LtvDisco):
    - Pattern: caller does `cdt.safeTransfer(sink, x)` AND then calls `sink.deposit(x)`, but the real `sink.deposit` PULLS via `safeTransferFrom(msg.sender, this, x)` (like `LtvDisco.addExcessYield`). So the value moves TWICE — and since the caller never `approve`d, the pull reverts in production. The sibling code path right above it (the Transmuter credit) used the correct approve-then-pull; the disco path drifted to transfer-then-pull. The unit test passed only because `MockDisco.addExcessYield` recorded `totalReceived += amount` and **never pulled** — a mock tautology.
    - Lesson: when A hands value to B, pin the direction ONCE — either A pushes (`safeTransfer`, B does NOT pull) or A approves + B pulls (`forceApprove` + B's `transferFrom`), never both. Audit grep: for each external `X.deposit/credit/addYield(amount)` call, check whether the callee does `transferFrom(msg.sender, …)`. If it pulls, the caller MUST `forceApprove` (not `safeTransfer`) right before; if it expects a push, the caller MUST `safeTransfer` and the callee must NOT pull.
    - Detector (the class fix): **mocks for pull-style sinks MUST actually pull.** A faithful mock holds an `IERC20 _cdt` + `setCdt`, and its `deposit` does `_cdt.transferFrom(msg.sender, this, amount)` exactly like production. Then a conservation assertion (`balanceOf(sink) == one portion`, `rdBefore - rdAfter == routed portions`) catches push/pull drift on day one. This is the **mock-tautology blindspot** — the same class the formal-verification **L0** layer governs (an in-repo mock that doesn't mirror the real callee's transfer semantics). Negative-controlled: restoring the `safeTransfer` makes the faithful mock revert/under-receive and 4 disco tests fail.

### 2026-07-05 — full-system security fan-out (7-cluster pass; artifacts in `audit/artifacts-2026-07/`)

28. **The omission class dominated again — and it wears many masks.** A 7-agent security fan-out surfaced 6+ criticals; ~half were "accounting mutation with no correctly-bounded matching transfer" (debug #22's class), but each looked different on the surface:
    - `Staking.claimRewards` computes `claimed`, advances the `lastIdx` watermark, emits the event — and **never transfers/mints** (`Staking.sol:402-416`). The watermark advance is the tell: state says "paid," no token moved.
    - `LtvDisco._claimRevenueInternal` reads `already = revenueClaimedOf[user][asset]` (defaults 0) but `submitDeposit` never checkpoints it, so a fresh deposit claims the **entire historical** pool (`LtvDisco.sol:1193-1216`). Uninitialized reward-debt = the *inverse* omission (a subtract-baseline that was never set).
    - `Cdp` increments `creditMinted`/`totalBorrowedAgainstAsset`/`debt_total` by **principal only** but decrements by **principal+interest** (`Cdp.sol:1333-1334` vs `1772-1777`) → the two sides of the ledger use different bases → borrow-cap bypass. **Detector generalization:** for every counter, the increment basis and decrement basis must be the *same quantity*. Grep each `X +=` / `X -=` pair and diff what's being added vs subtracted.
    - Lesson: the parity-table check (#22) must include (a) watermark-advance-without-transfer, (b) subtract-baseline-never-initialized-at-entry, and (c) increment-basis ≠ decrement-basis. All three are "absences" a token-flow grep alone misses.

29. **Cap-consistency across multi-arg cross-organ calls.** `LiquidationEngine._step4_lqQueue` caps the CDT budget arg (`maxAmount → remainingTarget`) but passes the **raw, uncapped** collateral arg (`collAmount`) as the pool `sentAmount` (`LiquidationEngine.sol:1410-1415` ↔ `LiqQueue.sol:713`), so a partial liquidation gives away 100% of collateral for a fraction of value and books fictitious bad debt. The inline comment even documents a *prior* fix that corrected arg 2 and missed arg 3.
    - Lesson: when a function caps a value, grep the **same call** for sibling args that should be capped by the same bound and aren't. A partial fix on one argument is a red flag to check the others. Same shape as the escrow-netting bug below.

30. **Escrow/reserve netted in one branch, forgotten in its siblings.** `Transmuter.exitVault` nets `seniorRefillEscrow` in the `WithdrawAs.CDT` branch but pays from **raw** `cdt.balanceOf(this)` in the `PROPORTIONAL` (enum default!) and `PAIRED`-fallback branches (`Transmuter.sol:1412-1449`) → ordinary exits drain the bad-debt refill reserve. Crucially this is NOT the by-design "tranche capital is swap inventory" behavior (that's about *swaps*, and only the escrow is ever reserved) — it's the escrow reservation being applied *inconsistently across withdrawal branches*.
    - Lesson: when a reserve is subtracted before a payout, enumerate EVERY payout branch (all enum variants + every fallback) and confirm the subtraction is in each. The default enum branch is the one most likely to be forgotten and the most-hit in production. Also: distinguish "reserve deliberately spendable here" (design) from "reserve subtraction missing here" (bug) by checking whether a *sibling* branch does subtract it — if one does and one doesn't, it's a bug.

31. **Mint authority audit = amount-bound × caller-gate, checked independently.** Two separate permissionless-mint criticals: `Acquisition.sendAcquisitionRewardsToDisco` mints a caller-supplied `boostedAmount` with only `>0` (`:575-605`); `Vesting.addAllocation` nests its `onlyOwner` inside `if (vp_provided)` so the `vp_provided==false` path mints instantly-vested MBRN with no owner check (`:322-351`). 
    - Lesson: for every `Tokenfactory.mint`/`burn` site build a 2-cell table: (1) is the amount bounded by non-caller state? (2) is the caller gated on EVERY path reaching the mint? A `>0` check is not a bound. An `onlyOwner` inside a caller-controlled `if` is not a gate. Both must hold on all paths.

32. **Governance interim-stub = a live bypass primitive.** `Governance.sol` accepts caller-supplied voting power / total stake (`stakingVotingPower` set but never read) as a documented Phase-C stand-in until Staking is wired. As written it's a zero-stake arbitrary-`target.call` takeover.
    - Lesson: "interim / to-be-wired" comments are not mitigations. Rate the code as shipped; flag deployment-gating explicitly. Check whether a set-but-unread state var (`stakingVotingPower`) signals a security-relevant integration that was stubbed.

### 2026-07-07 — cross-contract / system-level blindspot pass (5-seam fan-out; see Step 3.5)

The per-contract passes (#28–32) were clean on their own contracts but blind to the *seams*. A 5-seam fan-out (price reflexivity, credit/peg control, bad-debt ordering, revenue/vote, vault liquidity) surfaced a distinct finding class. Several reduced to design-intent-confirmed after owner review — logged here so the next pass frames them correctly, not re-flags them.

33. **A controller's "valuation" output silently scales the LIQUIDATION TRIGGER, not just interest.** `CreditPriceController.redemptionPrice` is documented as a "VALUATION source only" (`CreditPriceController.sol:26-27`) — but `_creditPriceForController()` feeds it into `totalPositionDebt` in BOTH the post-op solvency revert (`Cdp.sol:3624-3657`) and the LTV view that drives liquidation classification (`Cdp.sol:3338`). So a permissionless `poke()` on a below-band CDT re-prices **every** open position's LTV system-wide with zero collateral move. It applies to *total* debt, not the peg-debt subset the rate formula targets (`getRedemptionRate` is consumed nowhere in CDP — grep confirms). Bounded by design (rate cap 15%/yr × 7-day elapsed ⇒ ~0.29%/poke, smooth), so accepted — but the *blast radius* (all debt, liquidation path) was not obvious from the "valuation only" docstring.
    - Lesson: for every controller output, grep its consumer and confirm whether it lands in interest (cost-of-carry, slow) or in solvency/LTV (liquidation trigger, instant). A "valuation" label does not tell you which. Trace `_xForController()`-style readers into the `revert Unsolvent` line.

34. **N permissionless levers feeding one LTV eval, bundle-able in one tx.** `accruePool` (Acquisition) + `poke` (CPC) + `liquidate` are each independently permissionless; `LiquidationEngine._step1_debtAccrue` forces accrual immediately before `_step2` reads the just-poked credit price, so all inflationary inputs compound in the *same* `currentLtv`. Individually rate-limited (so bounded here), but the pattern is the finding.
    - Lesson (Step 3.5 timing-race class): enumerate everything permissionless that feeds a single liquidation/solvency computation and check whether they're callable back-to-back in one tx/bundle. Per-call rate limits are what make this safe — verify each lever HAS one.

35. **Cross-organ ledger monotonic-desync: two contracts, "same" debt, different update events.** `Debt.basket.cdt_minted` (commented "outstanding borrowed CDT principal", used as the interest-accrual base and the `debt_cap` ceiling) is incremented by `mintBorrow` and decremented ONLY by `burnAgainstBadDebt` (Auction-only, `Debt.sol:257`). Ordinary repay/close burn the CDT token directly and update **Cdp's own** ledgers, never calling back into Debt. So `cdt_minted` ratchets up for the protocol's life ⇒ interest accrues on repaid principal, and `debt_cap` becomes a lifetime-gross-issuance ceiling that hard-bricks minting at ~zero net debt. Mirror image of #28's `Cdp` drift, on the *other* organ's ledger.
    - Detector (Step 3.5 desync class): when two contracts track "the same" quantity, grep every `+=` AND `-=` of the shared ledger in **both** files. A ledger one organ increments but only the other (or a narrow path) decrements is monotonic drift. Pin ONE source of truth and have the rest read it via view fns.

36. **Reflexive loop: stake-for-vote == stake-for-revenue, no cooldown on the profitable half.** LtvDisco vote weight elects the oracle route set (the CDP price feed) AND is the exact weight that claims that asset's liquidation revenue; `unvoteRoute`/`claimRevenueForUser` have no time lock (only *capital withdrawal* does). So "vote route → cause liquidations → claim asset revenue → unvote" closes on one address, delayed only by the 7-day dispersal window. Mitigated by: median-of-5 routes, the voter also being majority-capital-at-risk (aligned), and a planned per-asset minimum stake (e.g. 1M MBRN) below which votes use initial params. M6 (`_clearVoterVotes`, `LtvDisco.sol:2453`) does NOT address this — it fires only on `completeUnstake` when stake drops below vote weight; the loop needs no unstake.
    - Lesson (Step 3.5 reflexivity class): when the same stake balance is read by two subsystems (governance/oracle AND rewards), check for a cooldown on EACH exit lever independently. A lock on withdrawing capital is not a lock on un-voting or claiming.

37. **Shared-inventory contention: housekeeping starves the critical flow.** Vault buffer refills (`rebalanceBuffer`/`repayUserDebt` → `transmute(false,…)`) and external peg-defense arb draw on the *same* global monotonic bound (`cumulativePairedSwappedIn ≤ cumulativePairedDeposited`, and `cdtBal − seniorRefillEscrow`, `Transmuter.sol:1563-1618`). Under stress, permissionless vault cranks can exhaust the bound; vault callers try/catch and degrade, but an external arb `transmute` reverts outright — routine housekeeping wins over peg defense. (Owner ruling: shared inventory is the intended PSM reality; logged as accepted, not a bug.)
    - Lesson: for each shared bound with ≥2 authorized callers, ask which caller is wrapped in try/catch and which isn't — the unwrapped one eats the revert when the wrapped one exhausts the bound first.

### 2026-08-17 — minimum-debt remainder gap (liquidation-path dust stranding)

38. **"Structural" invariant stubs shield the exact gap they claim closed.** The rule "no open position has `0 < debt < debtMinimum`" was enforced on every USER path (`Cdp.sol:1553` borrow post-check; `:2098`/`:2601` repay/close post-decrement, M-5) — so the invariant `CDP_position_debt_at_minimum_or_zero` was stubbed `return true` as "STRUCTURAL: enforced at action precondition". But the LIQUIDATION path's floor logic (`_getRepayQuantities`, Rust rs:485-499 parity) only guarded the remainder when bumping a small chunk UP to the floor; a computed partial already ≥ the floor could strand a sub-minimum remainder (repay 700 of 1000 with min 400 → 300 dust). Fixed by the remainder guard (LEP.port.remainder_guard, escalates to full liquidation); the invariant is now a REAL check (Foundry `invariant_position_debt_min_or_zero` + sensory `inv:no-dust-debt`).
    - Lesson: a "structural, enforced at precondition" no-op invariant is an audit TARGET, not an assurance — enumerate every mutation path of the guarded variable (user actions AND liquidation/keeper/admin paths) and demand a post-condition on each. If any path lacks one, the stub is hiding a gap.
    - Detector: grep invariants libraries for `return true;` with a STRUCTURAL/no-op comment; for each, list writers of the protected state and check which have a matching revert/clamp. (Now Scan K.)

### 2026-08-14 — sensory closed-loop run #1 (anvil sandbox; `tools/sensory/hypothesis/DIAGNOSES.md`)

Three production defects found by OBSERVATION — real deploy, real position/venue state — that no unit test could see because none drove real state into the affected paths. Keep a runnable sandbox in the audit loop; it is a detection channel scanning cannot replace.

39. **Registry-governed field hardcoded to a literal at the struct-merge site — entire subsystem silently dead.** `Collateral` governs `max_threshold_to_delay` per asset, but the per-position `CAsset` build/merge path hardcoded the field to `0` on deposit and the merge never touched it (pre-fix `Cdp.sol:1230-1251`, `DIAGNOSES.md:171-190`) — `LiquidationTimerStarted` could never fire at ANY LTV; the whole 8h-delay subsystem was dead in production while unit tests mocked the position struct directly. Fixed in `6039d8c` (inherit from Collateral); pinned by `test/N1CdpThresholdToDelay.t.sol` + sensory suite `liquidation-timer.json`.
    - Lesson: at every struct construction/merge, diff the field list against each field's registry/config source — a `0` literal where a governed value exists is a dead-subsystem candidate. (Now in Scan J.)

40. **Sizing formula under-repays → post-condition bricks the whole band (DoS, not wrong balance).** The partial-liquidation repay `((L−T)/L)·loan` omitted the `1/(1−T)` factor (5x under-repay at T=0.8; pre-fix `LiquidationEngine.sol:1978-1984`, `DIAGNOSES.md:208-238`), leaving the position above maxLTV — so `_assertPositionSolventPostOp` (`Cdp.sol:4039`) reverted EVERY partial liquidation in the 80–100% band. Fixed in `6039d8c`; pinned by `test/Stream4/PartialLiquidation.t.sol`.
    - Lesson: when a post-condition guards an action, an upstream sizing error surfaces as liveness failure of the action itself, and the revert hides the wrong number. Re-derive sizing formulas from the target condition and test the band edges. (Now in Scan I.)

41. **Gated self-report that production never files (+ the fixture prank that hid it).** `CuratorRegistry.setAum` was `msg.sender == vault`-gated (`CuratorRegistry.sol:533-534`) but `CuratorVault` never called it, so `reportedAum` stayed 0 and `RedemptionEngine._walk` skipped every vault (`RedemptionEngine.sol:245`) — redemptions served 0. Invisible because the integration fixture's `_setAum` helper `vm.prank(vault)`'d the exact call production never makes: a mock-tautology smuggled into a REAL-contract test through the fixture door. Fixed on `fix/curator-aum-reporting`: `_syncAum()` (`CuratorVault.sol:811`) self-reports `totalAssets()` at every NAV mutation (`_deposit:358`, `_withdraw:377`, `settleProtocolPayment:528`); helper deleted; `test_D3_DepositSyncsAum_RedemptionServesWithoutManualSetAum` forces AUM to come only from real deposits.
    - **SUPERSEDED 2026-09-07 (owner ruling T3 / defect R15).** The D3 fix was right about liveness and wrong about the SHAPE. `setAum(totalAssets())` reports a LEVEL, and `totalAssets()` sums `convertToAssets` over curator-CHOSEN venues — so the fix handed the ranking denominator to an attacker-controlled mark. Driving it toward zero made `realizedRate` unbounded (the registry clamped `denom == 0` to `1`) and pinned `bucketOf` at `MAX_BUCKET_INDEX`: the TOP of the redemption ladder, redeemed LAST, bought for free. `setAum`/`reportedAum` are DELETED; AUM is flow-accumulated (`creditAum`/`debitAum`) and read through `rateDenominator()`, written only by `CuratorAllocator`. The old branch's 30-day high-water floor is superseded by the committed tracked-routing successor `d8cb0f8e`; current `rateDenominator()` reads `trackedAum` directly. See `test/regression/R15TrackedAum.t.sol`.
    - Lesson: for every `onlyX`-gated setter, grep X's code for the call — a permission with zero callers is a liveness bug wearing an access-control costume. And audit fixtures for pranks that perform writes no production line performs. (Now in Scan J.)
    - Lesson 2 (from the supersession): **fixing a liveness bug by wiring a self-report creates a solvency bug.** When the answer to "nobody files this number" is "make the contract file it automatically," ask what the number is DERIVED from. If it comes from an external mark the reporter chooses, you have not closed the hole — you have automated it. Prefer flows the protocol observes over levels a party computes. (Now in Scan J.)

### 2026-08-16 — auction fee rebase branch (D1/D2 remediation + cdtDenom)

42. **Fee formula inverted vs its defining identity.** The liquidation fee is Euler-exact — `f = L/M − 1`, measured from the liquidation LTV against the max-borrow LTV on every path, and the window-path fee IS the window width — but the handoff implementation ran the ratio backwards. Tests asserting only monotonicity/positivity passed either direction. Fixed in `6039d8c` (fee rebase, gas-indexed floors, instant mode).
    - Lesson: every fee/premium/rate formula gets re-derived from its one-line defining identity before sign-off; check who pays and which way the ratio runs at both band edges. (Now Scan I.)

43. **Settable denom left at zero silently pins an economic quantity to a plausible default.** `cdtDenom` was never wired at deploy; the credit-price read path treated the unset denom as "no market" and returned the peg — credit price silently pinned to 1.00 regardless of market state (fixed in `677da09`). Same class as #41's AUM=0 skip: an unset value decayed to a sane-looking number instead of reverting.
    - Lesson: for every settable address/denom/param, trace each read site with the value still zero; revert-or-explicit-flag is acceptable, a plausible economic default is a finding. (Now Scan J; repo policy: membrane-config-and-flags settable-but-zero.)

### 2026-08-23 — session-branch finds awaiting merge (CapController, supply caps)

44. **Controller elapsed-time always 0: state written before the law reads it.** `CapController.updateOnSwap` ran `_writeObservation` (sets `lastUpdateTimestamp = nowTs`) BEFORE `_evaluateControlLaw` computed `elapsed = nowTs − lastUpdateTimestamp` → elapsed always 0, capDelta always 0, cap frozen at its floor forever. Fix (branch `claude/friendly-shaw-ca2a07`): capture `prevUpdateTs` before the write and thread it into the law (`CapController.sol:135-141`, `:221`, `:249-250`). Tests missed it because `vm.warp(block.timestamp + 1 hours)` inside via_ir loops CSE-folds the timestamp read — repeated warps silently no-op; the fix's tests use a monotonic accumulator and pin liveness with `test_capActivates_StrictlyPositive` + fuzz.
    - Lesson: in any controller/accumulator, order-audit every read of `lastX` against every write of `lastX` in the same call path. And never trust a warp-in-loop test under via_ir — use `skip()`/monotonic timestamps (repo memory: foundry-warp-cse-stale-timestamp).

45. **Cap accumulators in native token decimals compared against 18-dec cap values.** `Cdp.SupplyCap.current` accumulates raw native units, but absolute caps and ratio-basket sums assumed 18-dec — for a 6-dec collateral the cap is off by 1e12 (effectively unenforceable), and mixed-decimal basket sums were meaningless. Fix (branch `claude/frosty-lehmann-20131a`): capture `decimals()` per denom at `setAssetToken` and normalize at enforcement only (`_canonicalCapUnits`, `Cdp.sol:4255-4281`). Invisible while every test token was 18-dec.
    - Lesson: at every accumulator-vs-threshold comparison, name the UNIT of both sides; keep one non-18-dec token as a standing fixture in the suite (`test/SupplyCapDecimals.t.sol` pattern).

### 2026-08-24 — insolvency repay target (single-target/multi-source sizing)

46. **One target variable, several recovery sources: a cap sized for one source strands the rest.** At LTV ≥ 100% `_getRepayQuantities` capped the repay target at collateral VALUE (faithful to Rust `rs:472-473`) — correct for a sell-collateral-only engine, wrong in the port where Step 1.5 venue recall (NOT collateral-bounded) draws on the same `repayTarget`: recalled CDT counted toward the smaller target and stopped the cascade early, leaving insolvent positions open with recallable capital stranded. Fixed in `baa080a` (target = full debt; KNOWN-BY-DESIGN entry pins the intentional Rust divergence); RED evidence 500≠1000 / 700≠1000 in `test/Stream4/PartialLiquidation.t.sol` + `test/Stream4/VenueRecall.t.sol`. Bonus: the collateral-value fee cap in `_applyFeeCap` was unreachable pre-fix — the fee cap only started firing once the target exceeded collateral value.
    - Lesson: when several recovery/filling flows consume one budget/target/quota, check its cap formula against EACH source's capacity bound; source-of-truth parity is not safety when the port unified plumbing the source kept separate. Verify every cap actually FIRES at the boundary. (Now Scan I bullet 3 + Step 3.5 seam 6.)

### 2026-09-17 — split-contract authorization (change-control N12; sweep `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`)

47. **Split-off piece ships `external` with no caller gate; the precondition stays behind on the original.** Rust `liquidate` is a CDP entrypoint with the solvency check in front and the 9 steps as reply handlers; the port made `LiquidationEngine.liquidate` its own permissionless entry and left `CdpInternal.insolvent` on `Cdp.liquidate`. Anyone armed the 8h delay timer on a HEALTHY position (first band entry ≥8h later seized with no window) and force-recalled its venue CDT. Every callee gate (`onlyEngine` on `Cdp.applyVenueRecall`, `onlyLiquidationEngine` on the vaults, `positionsContract` on LiqQueue) authenticated the ENGINE — the piece the attacker drives. Two green tests pinned the defect as intended behaviour. Fix: engine entry `onlyCdp` (fails closed unwired), 2-arg overload deleted; regression `test/regression/N12EngineCallerGate.t.sol`.
    - Scan rule: list every state-mutating `external` with NO caller gate (`scripts/check-unguarded-mutators.py --json` does it mechanically). For each ask, in this order: (1) was this code reachable only THROUGH another function before the split/port? (2) what did that function check first? (3) is that check in THIS function's body? "The callee is gated" is not an answer — name who can drive the gated caller. Register: `scripts/unguarded-mutators.json`.
    - Reverse-history variant (same class, easy to miss): an ALREADY-permissionless primitive later gets a gated wrapper (`Cdp.liquidate` STEP 7 → `Auction.startBlacklistAuction`) and everyone reasons about the wrapper's preconditions. Check the primitive alone.
    - Shared-storage variant: a "standalone"/fuzz-only permissionless surface (`LqProfileRegistry.registerProfile`) merged into a contract whose GATED production path uses the same slot registry + eviction rule. A safety note that reasons about ONE set of counters (`physIn`) says nothing about the others (`slotRegistry`, `legActive`) — enumerate every storage var the unguarded function writes and find each one's production reader.
    - Refuter lesson: a NatSpec "precondition" can be vacuous. `bootstrapAssetIfNeeded` looked like this class ("capital-at-risk deposit" lives on `Transmuter.enterVault`) until the refuter priced the precondition: 1 wei, and the gate self-satisfies after the bootstrap it guards. Price the left-behind precondition before calling DEFECT.

### 2026-09-28 — global senior follow-up (caller-supplied ledger key; mutable eligibility gate)

48. **Ledger keyed by a caller-supplied argument instead of the record it belongs to.** `Cdp.repay(positionId, owner, amount, borrowAsset)` decremented `totalBorrowedAgainstAsset[borrowAsset]` and the supply-cap `debt_total` for WHATEVER key the caller named; `closePosition` checked `p.borrowAsset`, `repay` did not. Anyone repaying their own position could name an ONBOARDING asset and free its onboarding borrow cap; the Transmuter's `repayUserDebt` passed the TRANCHE key, so every cross-asset repay drifted two ledgers. Fix: key from `p.borrowAsset`. Regression `test_repay_booksAgainstPositionBorrowAsset`; detector `Cdp.t.sol:testFuzz_repay_ledgerKeyedByPosition` (handler names a decoy key; ledger == principal, decoy == 0).
    - Scan rule: for every `mapping[k] -= / +=` inside a function whose `k` is a PARAMETER, find the stored record that owns the value being moved and check `k` is compared to (or read from) it. Sibling functions checking and one not is the tell.
49. **Snapshot eligibility read from a stamp that moves later.** `claimRefill` skipped epochs by `seniorJoinedAtEpoch` and lazily snapshotted the rest at the CURRENT balance; `transferDepositOwnership` lowers the receiver's stamp (VO-8), re-opening epochs it was absent for — one share transferred let a large post-haircut holder take an entire epoch's refill (clamped only at the epoch total, i.e. from the holders-of-record). A re-entry raises the stamp and hid the holder's own old epochs. A ledger-identity invariant (`escrow == in − out`) could not see it. Fix + detector: see change-control N15.
    - Scan rule: for every lazily computed per-user value, list every field its computation READS (not only the source balance) and every writer of those fields.

## Efficiency guidelines

- Don't read all references upfront; only the one relevant to a current finding.
- Always run ALL Step-2 scans (A through H); skipping is more expensive than running.
- Report positive findings too: strong defenses (rate-assurance, runtime invariants, capped iterations) calibrate trust.
- Combine related searches when reading a function (access control + CEI together).
- Append a new "debug finds" entry every audit session.

42. **A manipulable input removed from one TERM is still in the FORMULA (R22, 2026-09-07).** `CuratorAllocator.unwind` debited routed principal as `principal x shares / held`. `principalOf` was deliberately mark-free — that was the whole R15 fix. But `held` was not: the shares an allocation buys are `amount / sharePrice`, and share price IS `totalAssets/totalSupply`, i.e. the curator-chosen venue mark. So the mark re-entered through the share count. Attack: mark the venue down, allocate dust (which now buys an enormous share count at the depressed price), unwind exactly those shares — the averaged cost basis debits far more principal than the dust cost. Measured: twelve cycles drained a 1,000,000e18 ledger to ~12,001e18 while the capital never left the vault. Fix is two independent measures and `min(assets, proRata)`: `assets` is a real balance delta, mark-resistant in both directions (a fake mark-down shrinks it too; a fake mark-up cannot conjure tokens the vault does not hold), and the two measures are wrong in opposite directions so the `min` can only under-debit.
    - Lesson: when you remove an attacker-controlled input, enumerate EVERY term in the expression and ask what each is derived from, transitively. A ratio has two sides, and the denominator is a term. "The mark can't reach this number" is a claim about the whole formula, not about one variable. (Now in Scan I.)
    - Lesson 2: the FIRST fix attempt also failed, and only fuzzing caught it — clearing the full remaining principal on a complete exit (`shares == held`) let a markdown-then-full-exit zero the ledger while the tokens stayed stranded in the vault, reclaimable by re-allocating dust. A special case introduced to tidy up rounding dust was the exploit. Grep new special cases for "who benefits when this branch is taken?"
    - Lesson 3: the test `assertEq(trackedAum, 0)` after a full exit looked like hygiene and was the exploit's precondition — it FORCED the special case. When a test pins an exact value an adversary benefits from reaching, ask what code that assertion forces into existence. (Now in Scan J.)

### 2026-09-17 — asset-token denom injectivity (create-once registry aliasing)

47. **Create-once registry keyed by a label that is not injective over the underlying resource (denom→token).** `Cdp.setAssetToken(denom, token)` was create-once per DENOM (`AssetTokenAlreadyWired`) but the reverse direction was unchecked — the same ERC20 `token` could be wired under a second `denom` with no revert, because BA-7's autonomous self-wire keys collateral on `bytes32(uint160(token))` (an address-cast alias) while the owner path keys on an arbitrary string label. A permissionless BA-7 bootstrap on a token the owner had already listed under a string denom would mint a second, disjoint key for the SAME physical ERC20 — splitting supply cap, custody isolation, LTV band and delay window across the two denoms, with callers choosing which one to act through per call. Fixed 2026-09-17: new reverse map (`Cdp.sol:479`) + `TokenAlreadyWired(token, existingDenom)` guard in `setAssetToken` (`Cdp.sol:1083-1110`) made the map injective over the bare token address. RE-KEYED 2026-09-19 (owner ruling: a listing is a `(token, ltvCap)` pair, not a bare token — an asset evolves by adding a NEW denom at a NEW cap): the map is now `denomOfSegment`, keyed by `segmentKey(token, ltvCap)` (`Cdp.sol:1093-1095`) with `ltvCap` read TOLERANT from `collateral` (`_ltvCapOf`, `Cdp.sol:1126-1136`, folds to 0 without a cap-reporting Collateral wired), so `denomOfSegment[segmentOf(d)]==d` (`segmentOf`, `Cdp.sol:1122-1124`) holds for every wired denom — injective per SEGMENT rather than per token: a second denom for the SAME token at a DIFFERENT cap is now a deliberate, allowed segment-evolution move, not a defect. FOLLOW-UP same day (refuter F1): the segment key alone still let the AUTONOMOUS caller open a free different-cap segment (no supply-cap row, no custody flag) on a token the owner had already listed, so a new anchor map `firstDenomOfToken` (`Cdp.sol:489`) plus an `AutonomousSegmentNotAllowed(token, existingDenom)` guard (`Cdp.sol:817`, checked `:1089-1092`, before the segment check) now blocks `msg.sender==ltvDisco` from wiring ANY segment for a token that already has one, at any cap — segment evolution stays available to the owner path only. Regression: `test/AssetTokenDenomInjectivity.t.sol` (real-organ instance), `test/AssetTokenSegmentInjectivity.t.sol` (mock segment-class detector).
    - Lesson: for every create-once registry, check injectivity in BOTH directions independently — "can this KEY be written twice" is not the same question as "can this VALUE receive a second key." A create-once guard on the key alone still lets a permissionless or autonomous second path alias the same underlying resource.
    - Detector: grep for `mapping(bytes32 => IERC20)` / `setXToken`-style setters that check only the key (`existingValue == 0`) before writing; for each, check whether ANY path — owner, autonomous self-wire, or otherwise permissionless — can call the setter again with a DIFFERENT key but the SAME value, and whether downstream accounting (supply caps, custody, LTV, delay windows) is keyed by the label rather than the resource.
