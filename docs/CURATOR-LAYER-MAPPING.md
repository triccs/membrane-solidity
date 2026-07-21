# Curator Layer — MetaMorpho/Blue Contract Mapping Memo

**Date:** 2026-07-21 · **Repo:** membrane-solidity (branch `feat/remove-redemption-pricing`)
**Scope:** W0 gate deliverable (honey-pot memo §A8): what we reuse, adapt, or
reject from MetaMorpho + Morpho Blue for the W2 curator layer, with the
licensing call. Sources read at shallow clones of `morpho-org/metamorpho`
(GPL-2.0) and `morpho-org/morpho-blue` (GPL-2.0 since 2026-01-01); file:line
refs are into those repos as of 2026-07-21 (MetaMorpho.sol = 905 SLOC core;
Morpho.sol = 555 SLOC). Agent-read, main-loop-synthesized.

## Verdict

**Reimplement, don't fork.** The parts of MetaMorpho worth having are its
*shapes* (roles/timelocks, queues, caps, fee accrual, 4626 conformance), all
of which are protocol-agnostic and small; the Blue-coupled half of the file
(~40% — the entire liquidity-allocation section) is replaced by *simpler*
code in our model because ERC-4626 venue wrappers do their own share
accounting. Reimplementing ~500 effective lines against our own interfaces is
cheaper than forking 905 and carrying GPL obligations plus Blue idioms into
an MIT repo. **Licensing call: no code copied → no GPL headers needed; the
memo records shape-level inspiration only.** (If any file IS later copied
verbatim, it carries GPL-2.0 headers — decide per file at PR time.)

## Adopt (shapes, reimplemented)

| Pattern | Source | Use in W2 |
|---|---|---|
| Role square: owner / curator / allocator / guardian, with pending-value timelocks (`PendingUint192{value,validAt}`), raise-delayed/lower-immediate asymmetry for caps, guardian as revoke-only | MetaMorpho.sol:139-181, 213-303, PendingLib | Curator-vault roles verbatim in shape. Guardian = pure defense (can only delete pending changes, never move funds) — matches our no-discretion doctrine. |
| supplyQueue (deposit routing preference) vs withdrawQueue (canonical position set; superset invariant; `totalAssets` sums over it), `MAX_QUEUE_LENGTH=30`, try/catch skip of reverting markets | MetaMorpho.sol:308-363, 583-587, 769-822 | Same two-queue shape over venue wrappers, keyed by **venue address** (not content-addressed Id — see below). try/catch skip = our banned-venue resilience. |
| `reallocate` as the allocator's fast lever with the net-zero invariant (`totalWithdrawn == totalSupplied`) | MetaMorpho.sol:366-414 | Adopt whole: rebalancing can never net-extract vault assets. |
| Fee accrual: `zeroFloorSub(totalAssets, lastTotalAssets)` — interest skim floored at zero, no charge on loss | MetaMorpho.sol:881-903 | **This is HP-30's gains-only charging, production-proven.** Our `settleProtocolPayment` uses the same snapshot-delta-floor shape, with the protocol % applied to the delta. |
| Split-direction rounding as named API (`toSharesDown/Up`, `toAssetsDown/Up`), rounding against the caller on every money path | Blue SharesMathLib:27-44; call sites Morpho.sol:183-283 | Checklist rule for every curator-vault conversion. |
| Virtual shares/assets inflation defense (no dead-deposit bootstrap step) | Blue SharesMathLib:20-24; MetaMorpho DECIMALS_OFFSET :128 | Factory-friendly (no per-instance seed to forget). Our wrapper factory's funded conformance probe already covers the rest. |
| Whitelist-parameters / permissionless-instance governance (one-way enables) | Morpho.sol:104-164 | Already our factory's pattern — validated. Difference kept deliberately: Blue leaves oracles unwhitelisted; we do NOT. |
| Fee-as-minted-shares to recipient (compounds automatically; accrue-before-fee-change rule) | Morpho.sol:127-130, 492-500 | Candidate mechanic for the curator's own fee. Protocol payments still settle as CDT transfers to RevenueDistributor (the `recordRevenue` rail needs tokens). Accrue-before-parameter-change adopted as a rule wherever the payment % changes (composes with the 7d gate, HP-5). |

## Reject / replace

| MetaMorpho/Blue piece | Why not |
|---|---|
| Content-addressed `Id = keccak256(MarketParams)` keying + MarketParamsLib | Our markets are deployed wrapper contracts — plain `address` keys; the hashing trick is reused only in the **factory** for wrapper-config dedup (one wrapper per unique (venue,asset) config, cf. HP-52b's one-profile-per-combo). |
| The whole Blue-coupled liquidity section (`_supplyMorpho`/`_withdrawMorpho`/`_withdrawable`/`_accruedSupplyBalance`, Blue share-math at call sites) | Collapses to plain 4626 `deposit`/`withdraw`/`maxWithdraw`/`convertToAssets` per venue wrapper — net simplification, largest deleted surface. |
| Singleton architecture | Our factory-instance model is a settled containment decision (blast-radius isolation; audited templates). |
| Non-fork-safe EIP-712 domain (chainid+address only), nonce-bump-on-any-signed-call | Flagged as a known Blue limitation; if we add operator sig-auth, build it fork-safe. |
| Inline bad-debt socialization to lenders (Morpho.sol:389-402) | We have the tranched waterfall; lenders are not the first backstop. Contrast only. |
| LLTV-derived liquidation incentive formula | Our LQ premium tiers are user-elected (HP-49); formula-derived bonus is contrast material. |

## What has no Morpho analogue (build fresh — unchanged from §A8)

Payment-% ledger + trailing realized ranking (HP-5), bond registry + base-cap
+ reputation ramp + slash (HP-7/8/37c), redemption engine + in-place swap +
buckets (HP-3/25), CDT buffer (HP-11), draw/retire tracker (HP-23), the LQ
profile system (HP-50–53).

## One number worth stealing outright

`MAX_QUEUE_LENGTH = 30` is MetaMorpho's empirically-chosen bound for
"iterable set of positions per user action" — the same physical constraint
as our registry cap C (HP-52b). Expect C in the same decade; measure per
HP-54.
