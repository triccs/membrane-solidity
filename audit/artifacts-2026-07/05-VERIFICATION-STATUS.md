# Verification Status — 2026-07-05

Confidence ledger so a downstream reader knows what to trust without re-checking. "✔verified" = the
synthesizer (Fable) re-read the cited source directly and confirmed the mechanism. "CONFIRMED" = a
cluster agent confirmed by direct code reading but the synthesizer did not personally re-open it.
"PLAUSIBLE" = mechanism confirmed, exploitability depends on an external precondition.

## Personally re-verified against source (highest confidence)

| Finding | Verified fact | Line re-read |
|---|---|---|
| C1 Staking pays nothing | `claimed` computed, `lastIdx` advanced, no transfer/mint in the function body | Staking.sol:402-416 |
| C2 LtvDisco snipe | `already = revenueClaimedOf[user][asset]` defaults 0; no deposit-time checkpoint | LtvDisco.sol:1193-1216 |
| C3 LE over-seizure | arg2 `maxAmount` capped, arg3 `collAmount` passed raw; inline comment confirms prior partial-fix | LiquidationEngine.sol:1388-1416 |
| C4 Vesting mint | `onlyOwner` nested in `if (vp_provided)`; `else` branch sets `{cliff:0,linear:0}` | Vesting.sol:322-351 |
| C5 Acquisition mint | `boostedAmount` caller-supplied, minted with only `>0` guard; `sent_to_disco` not a re-entry guard | Acquisition.sol:575-605 |
| C6 Transmuter escrow | `CDT` branch nets `seniorRefillEscrow`; `PROPORTIONAL`/`PAIRED`-fallback use raw balance | Transmuter.sol:1412-1449 |
| C7 Governance forged power | `submitProposal` uses `input.submitter_voting_power`; `stakingVotingPower` unread | Governance.sol:251-277 |
| M1 Oracle breaker | GP-1 route path `return (m, ...)` before `_enforcePriceSafe`; only GP-2 checks breaker | Oracle.sol:366-422 |

## Agent-CONFIRMED (direct code reading, not re-opened by synthesizer)

H1 CDP ledger drift, H2 segment-growth DoS, H3 fixed-cap ratchet, H4 aggregate-cap mismatch,
H5 cascade fault-isolation, H6 pullFee unbounded, H7 liqPremium dead code, H9 swap-and-pop desync,
H10 unstake-all, H11 vault maxWithdraw, H12 spot-liquidity ranking, H13 accruePool no ACL,
H14 median ratchet, M2 double-book, M4 CapController wrap, M5 admin keys, M6 stale votes,
and the L1–L14 set. **These merit a spot re-read before ticketing** (cheap: each is 1-3 lines).

## PLAUSIBLE (needs precondition modeling before rating)

- H8 LiqQueue gas-DoS — depends on deploy-time `minimumBid` value.
- H15 Transmuter share resurrection — requires a prior full-wipeout event.
- M3 Governance submitter veto — may be intended "author can withdraw."
- H14 exploit feasibility — depends on `maxDeviationPct` and cost of sustaining route TWAP moves.

## Two CDP passes (cross-check)

CDP core was audited by two independent agents; their findings are complementary, not contradictory:
- Pass A surfaced the **ledger-drift cap bypass** (H1) and fixed-rate cap issues (H3, H4) + CEI/dead-code items.
- Pass B surfaced the **segment-growth DoS** (H2), **cascade fault-isolation** (H5), quota brick (L1),
  and admin-key concentration (M5).
Where they overlap (CapController wrap M4, solvency-precision L2) they agreed. Treat CDP coverage as
the strongest in this pass.

## Dedup / novelty note

Cross-reference against `audit/PRODUCTION-FINDINGS-2026-06-09.md` (F1–F4 already fixed) and the
`*-parity.md` set before ticketing. The findings that appear **new** (not in the production-findings
summary): C1, C2, C3, C4, C5, C6, H1, H7, H9, H10, H11, H12, H13. The F1/F2/F3-adjacent CDP items
from the earlier pass are already remediated — do not re-open those.

## Recommended fix order

1. **C1, C3, C6** — active value loss on normal operation (rewards lost / collateral over-seized /
   escrow drained). No special preconditions.
2. **C2, C5, C4** — mint/claim integrity (supply inflation, revenue snipe). Bound + gate + checkpoint.
3. **H1, H2, H3, H5** — cap-bypass and liquidation-liveness DoS.
4. **C7 gating** — do not deploy Governance without wiring real stake reads.
5. Remaining High/Medium per the checklist; Low/Info as hardening.
