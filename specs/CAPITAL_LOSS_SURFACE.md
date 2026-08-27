# Capital-loss surface — admin/governance attack model

This document enumerates every parameter change or admin action across the protocol that **can result in user capital loss if executed maliciously or in error**, and the mitigation each one is gated by under the spec.

The top-level invariant the spec enforces (`AC.inv_no_unilateral_capital_loss_path`):

> No single address (owner, governance signer, manager, oracle operator) can, in a single transaction or before a publicly observable mitigation window elapses, take an action that results in user capital loss.

Mitigations recognized by the spec — every Category A/B row below MUST be covered by at least one:

| Code | Mitigation | What it gives the user |
|------|------------|-------------------------|
| **TL** | **Timelock** — request/execute pattern (14-day request + 2-day permissionless execute, mirroring the manager-fee-change pattern in Amendment 2). | A window to exit before the change takes effect. Permissionless execute means even an offline admin can't slip a change in past the window. |
| **GOV** | **Governance multisig** — `info.sender == config.governance`, where `config.governance` is the multi-sig DAO address, distinct from `config.owner`. | Multiple independent signers required; no rogue single key. |
| **CAP** | **Hard contract-level cap** — value bounded above (or below) by a constant baked into the contract code, immutable by either owner or governance. | Even with both governance and a timelock breach, the magnitude is bounded. |
| **WIN** | **Onboarding/switching window** — already-spec'd 14d+2d pattern around the action itself (e.g. `onboarding_window_end`, `switching_period`). | Senior LPs can flee before the change is effective. |
| **N/A** | Not applicable — the action does not cause direct capital loss (cosmetic/operational). | — |

A row is **violating** the top-level invariant if it lists no mitigation, or only mitigations the contract does not actually enforce.

---

## A. Direct capital-loss vectors

| # | Organ / Contract | Action / Param | Loss mechanism | Required mitigation | Spec invariant |
|---|---|---|---|---|---|
| A1 | Oracle | `SetPrice(denom, price)` | Adversarial price → triggers wrongful liquidations OR lets attacker mint excess CDT against under-priced collateral | **GOV** + **CAP** (max-deviation-per-update bound) + **CB** (auto-trip circuit breaker, Amendment 5) | `OR.inv_setprice_governance_only`, `OR.inv_max_deviation_capped`, `OR.inv_trip_threshold_at_least_max_deviation`, `OR.inv_cb_only_governance_resets` |
| A1b | Oracle | Stale or anomalous feed used downstream | Liquidation engine fires on bad data | **CB** (Amendment 5: `price_safe` predicate consumers MUST call) | `OR.inv_consumers_use_price_safe` (structural — every CDP / liquidation / Transmuter price read goes through `price_safe`) |
| A2 | Tokenfactory / Osmosis-Proxy / Neutron-Proxy | Add `owner_contract` (mint authority) | Granted address can mint CDT/MBRN out of thin air | **GOV** | `OX.inv_authority_grant_governance_only`, mirror in `NX` |
| A3 | Collateral | `AddAssetAtInstantiate` | Adds toxic collateral asset with cooked params | **GOV** + **CAP** (max_ltv ≤ MAX_LTV_HARD_CAP, default 90%) — instantiate-only path | `COL.inv_instantiate_collateral_governance_only`, `COL.inv_max_ltv_hard_cap` |
| A4 | Collateral | `AddAssetAutonomous` | Adds toxic collateral post-instantiate | **WIN** (`onboarding_window_end > now`) + **CAP** (max_ltv ≤ MAX_LTV_HARD_CAP) — no GOV required because the WIN bounds blast radius | `COL.inv_autonomous_window_set` (already), `COL.inv_max_ltv_hard_cap` |
| A5 | Collateral | `UpdateAsset` raises `max_ltv` | Existing positions become under-collateralized at next liquidation pass | **TL** + **CAP** | `COL.inv_max_ltv_increase_timelocked` |
| A6 | Collateral | `UpdateAsset` switches `oracle_source` | Reroutes price feed to attacker oracle | **GOV** + **TL** | `COL.inv_oracle_switch_governance_and_timelocked` |
| A7 | Liquidation Engine | Update `liq_fee` upward | Liquidators / protocol siphon more on each liquidation | **TL** + **CAP** | `LE.inv_liq_fee_increase_timelocked`, `LE.inv_liq_fee_capped` |
| A8 | Debt | Update interest-rate base upward | Existing debt accrues at higher rate, faster insolvency | **TL** + **CAP** (100%/yr — Amendment 5 raised from 50%) | `DBT.inv_rate_increase_timelocked`, `DBT.inv_interest_rate_capped` |
| A8b | Debt | Update comparative-rate base upward | Same loss mechanism applied via cross-asset spread | **TL** + **CAP** (100%/yr) | `DBT.inv_comparative_rate_capped` (Amendment 5) |
| A8c | Debt | Update `borrow_limit_pct` upward | Faster mint flow → less time for liquidations / risk teams to react | **TL** + **CAP** (≤ 10%/day, code-immutable) | `DBT.inv_borrow_limit_pct_capped` (Amendment 5) |
| A9 | Debt | Update `debt_cap` downward | Forces liquidations / blocks repayments mid-flight | **TL** | `DBT.inv_debt_cap_decrease_timelocked` |
| A10 | Transmuter | Update `usage_fee` upward | Each LP swap loses more value to fee | **TL** + **CAP** (≤ 5%) | `TR.inv_usage_fee_increase_timelocked`, `TR.inv_usage_fee_capped` |
| A11 | Transmuter | Update `revenue_distributor_fee_percentage` upward | Diverts vault yield away from LPs | **TL** + **CAP** (≤ 50%) | `TR.inv_revdist_pct_increase_timelocked`, `TR.inv_revdist_pct_capped` |
| A12 | Transmuter | Switch `deposit_pair.paired_asset` | New paired asset could be valueless / attacker-controlled | **GOV** | `TR.inv_paired_asset_switch_governance_only` |
| A13 | Transmuter | Update `cdp_contract` | Reroutes the privileged CDT→paired swap callsite to attacker-controlled contract | **GOV** + **TL** | `TR.inv_cdp_addr_switch_governance_and_timelocked` |
| A14 | Transmuter | Update `acquisition_contract` | Grants new address the deposit-bypass + ExitVault auth | **GOV** + **TL** | `TR.inv_acquisition_addr_switch_governance_and_timelocked` |
| A15 | Transmuter | Add to `allowlist` | Allowlisted addresses skip usage_fee → revenue diversion | **TL** | `TR.inv_allowlist_add_timelocked` |
| A16 | Transmuter | Update `max_management_fee` upward | Future manager fee hikes can be larger | **TL** + **CAP** (≤ 25%) | `TR.inv_max_mgt_fee_increase_timelocked`, `TR.inv_max_mgt_fee_capped` |
| A17 | Transmuter | Update `switching_period` downward | Shrinks the safety window for junior LPs / onboarding seniors | **TL** + **CAP** (≥ 7 days) | `TR.inv_switching_period_decrease_timelocked`, `TR.inv_switching_period_floor` |
| A18 | LTV Disco | Update `unstaking_period` downward | Lets MBRN holders flee bad-debt waterfall faster | **TL** + **CAP** (≥ 7 days) | `DI.inv_unstaking_period_decrease_timelocked`, `DI.inv_unstaking_period_floor` |
| A19 | LTV Disco | Update `max_management_fee` upward | Future hikes can be larger | **TL** + **CAP** (≤ 25%) | `DI.inv_max_mgt_fee_increase_timelocked`, `DI.inv_max_mgt_fee_capped` |
| A20 | LTV Disco | Update `auction_contract` | Grants slashing authority to attacker contract | **GOV** + **TL** | `DI.inv_auction_addr_switch_governance_and_timelocked` |
| A21 | LTV Disco | `CreateQueue` / `UpdateQueue` widens LTV range | New riskier slot lures depositors who absorb future bad debt | **TL** + **CAP** (max LTV slot ≤ MAX_LTV_HARD_CAP) | `DI.inv_queue_range_widen_timelocked`, `DI.inv_queue_range_capped` |
| A22 | Acquisition | Update `emission_max` upward | Excess MBRN minting → MBRN holder dilution | **TL** + **CAP** | `AQ.inv_emission_max_increase_timelocked`, `AQ.inv_emission_max_capped` |
| A23 | Acquisition | Update `transmuter` / `disco` addresses | Reroutes user deposits to attacker contracts | **GOV** | `AQ.inv_routing_addr_switch_governance_only` |
| A24 | Revenue Distributor | Update split / recipients | Diverts revenue to attacker-controlled addresses | **GOV** + **TL** | `RD.inv_recipient_switch_governance_and_timelocked` |
| A25 | Staking | Update unbonding period downward | Lets stakers flee with fee share before slashing | **TL** + **CAP** (≥ 7 days) | `ST.inv_unbond_decrease_timelocked`, `ST.inv_unbond_floor` |
| A26 | All organs | Transfer `config.owner` | New owner inherits all routine powers | **GOV** + **TL** | `AC.inv_owner_transfer_governance_and_timelocked` |
| A27 | All organs | Transfer `config.governance` | New governance inherits all catastrophic powers | **GOV** (≥ 2-of-N current set) + **TL** | `AC.inv_governance_transfer_double_gated` |

## B. Indirect capital-loss vectors (compounded effects)

| # | Organ / Contract | Action / Param | Loss mechanism | Required mitigation | Spec invariant |
|---|---|---|---|---|---|
| B1 | Transmuter | Update `cdt_target_ratio` | Forces deposit-alignment errors that lock LPs out of EnterVault | **TL** | `TR.inv_target_ratio_timelocked` |
| B2 | Transmuter | Update `composition_leeway` downward | Same as B1 — narrows entry path | **TL** | `TR.inv_composition_leeway_timelocked` |
| B3 | LTV Disco | Update `affiliate_fee` upward | Diverts a slice of revenue from depositors | **TL** + **CAP** (≤ 5%) | `DI.inv_affiliate_fee_capped` |
| B4 | LTV Disco | Update `chain_proxy_contract` | Compound swaps execute on attacker-controlled router | **GOV** + **TL** | `DI.inv_chain_proxy_governance_and_timelocked` |
| B5 | Manager (per-deposit/user) | RequestManagerFeeChange (increase) | Fee hike on existing managed users | **TL** (already in Amendment 1/2) | `MGR.inv_fee_increase_timelocked` |
| B6 | LTV Disco | Slot reorder / `UpdateQueue` shifts | Could change weight distribution in adverse way | **TL** | `DI.inv_slot_reorder_timelocked` |
| B7 | All organs | Disable rate-assurance via config | Removes the safety check on VT-rate decrease | **CAP** — rate-assurance is structural, not configurable. (Witnessed: no config field exists to disable it.) | `AC.inv_rate_assurance_not_configurable` |
| B8 | Oracle | Update staleness window upward | Stale prices accepted → bad liquidation decisions | **TL** + **CAP** (≤ 1 hour) | `OR.inv_staleness_capped` |
| B9 | TWAL Oracle | Tampered Uniswap pool address mapping | Reroutes supply-cap input to attacker-controlled pool | **GOV** | `TWAL.inv_pool_mapping_governance_only` |
| B10 | TWAL Oracle | Shorten `twal_window_s` | Lets recent liquidity spikes inflate supply caps | **TL** + **CAP-floor** (≥ 7 days, suggested) | `TWAL.inv_window_floor` |

## C. Operational changes (no direct capital loss; documented for completeness)

| # | Organ | Action | Mitigation needed | Why none |
|---|---|---|---|---|
| C1 | Transmuter | Update `swap_history_cap` / `volume_history_cap` | None | Bookkeeping caps — affects query pagination, not user funds. |
| C2 | LTV Disco | Tracker caps (TVL, daily deposit, etc.) | None | Same as C1. |
| C3 | All organs | Pausing / circuit-breaker | None for activation; **TL** for permanent enable in non-emergency | Pause is a safety feature; abuse is a liveness issue, not capital-loss. |
| C4 | All organs | Updating event/attribute labels | None | Off-chain breakage only. |

---

## Top-level invariant: `AC.inv_no_unilateral_capital_loss_path`

For every action `a` in `Category A ∪ Category B`:

```
∃ mitigation m ∈ {TL, GOV, CAP, WIN} : a satisfies m
```

Equivalently in Quint:

```quint
val inv_no_unilateral_capital_loss_path: bool =
  dangerous_actions.forall(a => mitigation_satisfied(a))
```

Where `dangerous_actions` is the union of A and B above and `mitigation_satisfied` is a per-action predicate defined in `specs/quint/lib/access_control.qnt`. Each per-organ invariant in the table is a structural witness that the corresponding `a` carries its required mitigation.

---

## Two-role split: `owner` vs `governance`

Every organ's `Config` gains a second authority address:

| Field | Used for | Recommended holder |
|-------|----------|--------------------|
| `owner` | Routine config tweaks (caps, allowlist add/remove with TL, history sizes, etc.) | Multisig (3-of-5 ops) |
| `governance` | Catastrophic actions (oracle/CDP/proxy address switches, owner transfer, instantiate-only collateral additions, mint authority grants) | DAO multisig (e.g. 5-of-9 with timelock); ideally on-chain governance contract |

The two-role split is **enforced structurally** by the spec — no action requires only `info.sender == config.owner` for a Category-A item. Existing handlers that today take `info.sender == config.owner` (e.g. `UpdateConfig` in the Transmuter at `contracts/transmuter/src/contract.rs:1675-1680`) must be split: routine fields stay on `owner`; Category-A fields move to `governance` and route through the timelock.

## What still requires manual review at audit time

1. **Multisig setup correctness**: the spec invariants ensure `governance` is a separate Addr; whether the multisig is healthy (fresh keys, off-chain key custody) is out of scope.
2. **Oracle cartel**: `OR.inv_setprice_governance_only` does not stop the multisig itself from being adversarial. CAP via max-deviation-per-update (`OR.inv_price_deviation_capped`) is the structural defense.
3. **Token-factory minting**: even with GOV gating on grants, an existing grantee can mint indefinitely. A burn-rate cap is OUT of scope here — track as a follow-up if minting velocity becomes a vector.

---

## Implementation note for the Rust pass

This spec adds:
- A new `Config.governance: Addr` field to every organ.
- A `RequestConfigChange` / `ExecuteConfigChange` / `CancelConfigChange` triplet on every organ that holds Category-A/B fields. Body mirrors the manager-fee-change pattern from Amendment 2: 14d wait + 2d permissionless execute window + decrease-instant for fields where applicable.
- Hard caps on the values listed (constants, not config — code-level immutable).

The ASCII table above is the audit-time source of truth. When a new param is added to any organ, append a row here BEFORE writing the corresponding execute handler.

---

## HP. Honey-pot / curator-layer surfaces (pre-code rows, added 2026-07-21)

N2 gate rows for the deployment-vault honey-pot build (docs/
DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md, HP-N ids). Written BEFORE any handler
exists, per the row-before-handler rule. All new surface is PORT-ONLY.

| # | Organ / Contract | Action / Param | Loss mechanism | Required mitigation | Design anchor |
|---|---|---|---|---|---|
| HP-A1 | Curator bond registry (W2) | Slash execution | Wrongful slash burns curator bond | **CAP** (≤10% of bond per incident, code constant) + structural: slash condition is mechanically objective (below-market % AND failed redemption — no discretionary trigger) + slash routes to RevenueDistributor, never to a party who can trigger it | HP-8 |
| HP-A2 | Curator bond registry (W2) | Bond-parameter changes (base cap, bond %, reputation ramp) | Raising bond % strands existing curators; shrinking base cap freezes small vaults | **TL** + **CAP** (ramp floor/ceiling code constants); reputation multiplier ceiling code-immutable | HP-29, HP-37c |
| HP-A3 | Curator listing (W2) | Admin ban/delist of a vault | Paused exposure/AUM for its depositors | **GOV** + **TL** for discretionary bans; the mechanical ban path (failed redemption/settle) is objective and self-triggered — no admin discretion | HP-27, §A4 |
| HP-A4 | Transmuter draw tracker (W4) | Usable-fraction / per-epoch draw-cap raise | Larger vault draws deplete swap inventory → lender exit liquidity loss | **TL** + **CAP** (hard ceiling on usable fraction, code constant) | HP-23, HP-47 |
| HP-A5 | Transmuter (W4) | Public USDC→CDT utilization-fee curve change | Steeper curve = swappers pay more; flatter = recall budget drains free | **TL** + **CAP** (max fee bounded by existing MAX_USAGE_FEE-class constant) | HP-13 |
| HP-A6 | Redemption engine (W3) | Lender exit-fee curve change upward | Exiting lenders pay more when inventory short | **TL** + **CAP** | HP-39 |
| HP-A7 | Redemption engine (W3) | Bucket width / walk bounds / registry cap C | Mis-set constants distort redemption fairness or gas-brick exits | **CAP** — all three are CODE CONSTANTS (0.5% buckets, empirical C per HP-54), not config; changing them is a contract upgrade, not a param | HP-25, HP-52b |
| HP-A8 | Avoidance rate (W1/W3) | Genesis seed; TWAP length / step cap params | Mis-set → overcharges undeployed borrowers | **TL** + **CAP** (absolute rate ceiling ≤ existing MAX_INTEREST_RATE_BPS) ; genesis seed SET-ONCE | HP-31, HP-35 |
| HP-A9 | Disco cap voting (W5) | Deposit-weighted supply-cap votes | Whale vote chokes a collateral or inflates own-bag caps | Structural: **WIN**-class (vote weight from time-locked deposits only) + **CAP** (CONTINUOUS SYMMETRIC GLIDE — every cap move, up OR down, is bounded by an allowance that accrues at 20% per 7 days and is itself capped at one period's worth; no cadence gate, `applyCap` freely callable; plus a code-immutable overflow-SANITY bound, deliberately NOT an economic ceiling — owner ruling 2026-07-25, which REVERSED the asymmetric/instant-decrease build of the same day) + HP-40 skin metric published per vote | HP-41 |
| HP-A10 | Curator vault (W2) | Curator raises declared protocol % | Vault users' realized yield drops | Market action, not admin: **WIN**-class 7d gate on declared-% changes + free user exit; ranking uses trailing realized rate so instant flips don't move rank | HP-5 |
| HP-A11 | `DiscoCapVoting` → `Cdp.setVotedSupplyCap` (W5, PORT-ONLY N4, BUILT 2026-07-22) | `castVote(asset,cap)` / `applyCap(asset)` — deposit-weighted voted supply cap written to CDP | Whale deposit→vote→exit chokes/inflates a collateral cap; a runaway/compromised writer sets an unbounded cap | Concrete impl of HP-A9. **WIN**: `committedWeight` counts only deposits aged ≥ `COMMITMENT_PERIOD_S` (14d) and subtracts pending-unstake VT — fresh/exiting stake is worth 0. **CAP** (CONTINUOUS SYMMETRIC GLIDE, owner ruling 2026-07-25 — this REVERSED the asymmetric/instant-decrease build of the same day): `DiscoCapVoting._glideToward` moves the live CDP cap toward the voted average by at most `prior · MAX_CAP_MOVE_PER_PERIOD_WAD (20%) · elapsed / GLIDE_PERIOD_S (7d)`, IDENTICALLY in both directions, with `elapsed` clamped to `MAX_ACCRUAL_S` (= one period, so idling a year cannot bank a year of allowance for one jump). There is NO cadence gate and no `EpochNotElapsed` error: `applyCap` is freely callable by anyone at any time and simply moves by whatever has accrued (zero elapsed ⇒ zero movement, returned quietly, no revert), which is what removes the griefing surface a cadence gate creates. Rationale for rate-limiting DECREASES too: the cap was never the risk-EXIT tool — WITHDRAWAL is (a cut blocks only NEW borrowing and does not touch existing debt); instant movement in any direction is a weapon (vote low, fire the cut, revote high); and slow movement in BOTH directions is the disciplining mechanism, since a manager who cannot yank a cap back will not vote near the edge of risk. KEY PROPERTY: the applied cap is a TIME-INTEGRAL of the vote — a 75%-weight voter swinging to ~0, cranking an hour later and reverting moves the cap 0.119%; only SUSTAINED conviction moves a cap. CORRECTNESS GUARD (not anti-grief): `applyCap` early-returns WITHOUT stamping `lastApplyAt` when the computed cap equals the live cap — stamping on a no-op would DISCARD accrued allowance and let anyone freeze a cap by spamming. **CAP** (sanity, NOT an economic ceiling): applied = min(voted, `MembraneConstants.SUPPLY_CAP_SANITY_BOUND` = `type(uint128).max`), enforced in `DiscoCapVoting._glideToward` AND re-enforced at the CDP boundary in `setVotedSupplyCap` (defense in depth, `SupplyCapAboveSanityBound`). The old 1e30 economic ceiling was dropped: with no governance in this system an immutable ceiling is a wall nobody can move, and risk is already bounded by the symmetric glide (nothing can jump in EITHER direction) plus the deposit-weighted vote (the voters ARE the loss-bearers). Writer is SET-ONCE (`Cdp.setSupplyCapVoter`), reverts while unwired (`NotSupplyCapVoter`). **SKIN**: `FrontendLens.managerSkin` emitted in `CapVoted` and returned by `voteOf` (guardrail d). | HP-41, HP-40 |

| HP-A12 | `LiqQueue.liquidate` transmuter VIRTUAL bids + `Transmuter.drawForLiquidation` (W6 Stage 3, PORT-ONLY N4, BUILT 2026-07-22 as HP-45, **REWORKED to HP-49 2026-07-24**) | Transmuter tranche CDT sits in the LiquidationQueue's own premium slots as a VIRTUAL bid. When a liquidation walks the queue, the virtual leg is consumed pro-rata alongside the escrowed native bids, the real CDT is pulled from the pot and burned, and the WON COLLATERAL GOES TO THE INDIVIDUAL DEPOSITOR whose stake funded the fill (claimed via the ordinary `claimLiquidations`). The tranche earns nothing; there is NO recycle/auction leg (deleted 2026-07-24). Loss surface: (a) the queue could believe more virtual CDT than the pot can honour (queue insolvency — it owes bidders collateral against CDT that does not exist); (b) the virtual leg could take collateral away from the native bidders in its slot; (c) the draw->auction->credit cycle could realize a NET LOSS that lowers the junior/senior share rate; (d) an unbounded/discretionary premium could over-seize borrower collateral. | **CAP (never-overstate)**: believed virtual depth is `min(elected seed, potUsable())` with ONE global `potUsable = usableCdt x 80%` budget spent down across the slot walk (`LiqQueue._virtualDepth` / `_virtualSupply`), and `LqProfileRegistry.liquidateVirtual` RE-CLAMPS at fill — a swap-drained pot deflates the fill (partial, never phantom). Gated by `invariant_queue_never_overstates_depth` + `invariant_virtual_fills_are_pot_backed` (every believed virtual CDT is backed 1:1 by a measured pot draw). **Structural (equal treatment)**: the slot's collateral splits at the SAME ratio as its CDT, so `vColl/vFilled == nColl/nFilled` — the virtual leg cannot take a native bidder's share; the native remainder flows through the UNCHANGED Liquity P/S path. Gated by `invariant_same_premium_same_prorata_rate`, `invariant_bid_conservation` (escrowed CDT is never consumed by the virtual leg) and `invariant_collateral_claims_are_covered` / `invariant_collateral_conservation` (`test/invariants/LqVirtualBidInvariants.t.sol`). **Structural (rate-assurance)**: every draw is `_assertRateNonDecreasing`-gated Transmuter-side (draw is OFF-BOOK => rate flat; proceeds return via `addRevenue` => rate up); the full draw->addRevenue cycle is `invariant_backstop_rate_nondecreasing` (`test/invariants/TransmuterInvariants.t.sol`). **CAP (premium)**: the premium IS the depositor's elected LQ slot, bounded by `LiqQueue.MAX_PREMIUM` (50) and the queue's per-asset `maxPremium` — no code schedule, no owner lever, no per-liquidation input. **CAP (repayTarget)**: unchanged frozen-core behaviour — the engine caps its ask at the remaining repay target and the asset's collateral. **HP-47 junior-first: REMOVED** (owner 2026-07-24 — "from the user perspective its all prorata"); consumption follows the depositor's own elected premium slot, never a tranche priority. **C6 (ledger-backed)**: `drawForLiquidation` now burns the depositor's tranche shares in lockstep with the CDT (CEIL'd `vtBurn`, rate-neutral for non-participants) — without this the ledger over-stated physical backing and `seniorRefillEscrow` could be reserved against CDT already gone (`invariant_escrow_is_backed`). **SET-ONCE**: registry `liquidator`/`virtualSeeder`, Transmuter `lqRegistry`/`liquidationConsumer`, `LiqQueue.setLqBackstop`. | HP-46B/47/49/50/51; `docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md` |

Rows HP-A1–A10 are admission-gated: the corresponding handlers may not be
written until the row's mitigation is reflected in the implementation design.
Row HP-A11 is BUILT (2026-07-22) — the mitigation above is realized in
`contracts/DiscoCapVoting.sol` + the `Cdp.setVotedSupplyCap` seam.
Row HP-A12 is BUILT (2026-07-22) and REWORKED (2026-07-24) — the mitigation above
is realized in `LiqQueue.liquidate` (STEP 3b/4/5/5b) + the `LqProfileRegistry`
(`liquidateVirtual`/`seedDepthOf`/`potUsable`) / `Transmuter.drawForLiquidation` /
`TranchePotAdapter` seam; PORT-ONLY. The FIRST build (HP-45, commit `6175c3c`)
inserted a separate cascade step into `LiquidationEngine` with its own premium
schedule; **HP-49 supersedes HP-45** and that step was REVERTED — the engine is
byte-identical to pre-Stage-3 and takes no part in this row. The seam lands
behind the extended Transmuter rate-assurance gate PLUS the LQ-native gate
`test/invariants/LqVirtualBidInvariants.t.sol`.

| HP-A13 | `LiqQueue` DIRECT-DEPOSITOR bidding escrow (HP-50/HP-53 PHY leg, PORT-ONLY N4, BUILT 2026-07-24) | `depositForBidding` / `electLeg` / `retractLeg` / `withdrawBiddingPrincipal`. A direct depositor escrows CDT in the LiqQueue ITSELF (the queue is the escrow) and elects legs across many `(asset, tier)` slots; ONE principal is committed IN FULL to EVERY leg (HP-50). Loss surface: (a) the same principal is spent twice across two legs (double-spend); (b) a leg keeps believing capital that has already been withdrawn; (c) the PHY escrow collides with the ordinary `submitBid` slot escrow so one CDT balance backs two claims; (d) per-tier elections advertise the same CDT repeatedly. | **CAP (no double-spend)**: election bounds every leg by the principal, and each fill eagerly shrinks depth on ALL other legs of the same source (`_depleteOtherLegs`, keyed on the SOURCE not the slot). Gated by `invariant_sigma_fills_never_exceeds_the_principal` and `invariant_no_leg_believes_more_than_its_principal`. **Structural (withdraw ordering)**: `_moveBiddingPrincipal` shrinks believed depth on every active leg BEFORE the CDT leaves — no leg is left believing departed capital. **CAP (ledger disjointness)**: `submitBid` escrow lives in the real slots' `totalBidAmount`; PHY escrow lives in `biddingPrincipal`/`biddingEscrowTotal`; no path writes both. Gated by `invariant_two_cdt_ledgers_never_overlap` + `invariant_queue_cdt_conservation`. **CAP (global budget)**: a `phyBudget` (Σ unconsumed principal) bounds advertised PHY supply — added after the invariant caught per-tier elections advertising the same CDT several times. **Equal treatment**: escrowed + VIRT + PHY split pro-rata at one premium with no priority (`invariant_same_premium_same_prorata_rate`). **GAP CLOSED 2026-07-25 (owner ruling 2026-07-24, PORT-ONLY N4)**: ALL token custody moved out of `LiqQueue` into `contracts/LiquidationEscrow.sol`, which carries the onchain held-balance-vs-ledger assert `cdt.balanceOf(this) >= ordinaryEscrowTotal + biddingEscrowTotal` (`HeldLedgerMismatch`) on EVERY money path, plus the collateral analogue (`CollateralLedgerMismatch`). `LiqQueue` is now pure logic and holds no tokens at rest; the escrow's ONLY authorized caller is the wired queue (`onlyQueue`, SET-ONCE both directions, no owner drain path). NOTE for the record: moving the custody code out did NOT free LiqQueue bytecode (the SafeERC20 call sites were already deduplicated by via_ir and measured ~0 B); the headroom for the guard came from the ESCROW's own 21.5 kB of margin, and LiqQueue net went 24,383 B → 24,362 B (193 B → 214 B margin). Gated by `invariant_two_cdt_ledgers_never_overlap` (now asserted against the escrow) + `test/LiquidationEscrow.t.sol`. | HP-50, HP-53; `test/invariants/Hp50SharedPrincipalInvariants.t.sol` |
| HP-A14 | `CuratorRegistry.servedAssetDenom` slash-attribution key (W2 rework, PORT-ONLY N4, BUILT 2026-08-10) | `setServedAssetDenom(bytes32)` (owner, immediate — deploy-wiring window only) / timelock field `curator.served_asset_denom` post-renounce. Replaces the hard-keyed `bytes32("CDT")` attribution that was UNDELIVERABLE under collect-on-repay (revenue parked permanently in held* ledgers). | Re-keying misdirects FUTURE slashed-bond CDT attribution to the wrong asset's junior/senior/disco claim sets — revenue owed to the served-asset claimants is delivered elsewhere. An unset/zero key parks slash CDT unattributed at the distributor. | **TL** (post-renounce changes only through the 14d+2d `curator.served_asset_denom` field) + **GOV**. Structural: attribution stays INSIDE the RevenueDistributor sink graph — no external recipient exists on this path, so the worst case is misfiling between asset buckets, never exfiltration. Unset key NEVER reverts a slash (slashing liveness) and NEVER attributes under `bytes32(0)` (silent misfiling): the CDT waits unattributed, surfaced by `SlashRevenueUnattributed`, recovered by setting the denom + a permissionless flush. PROVENANCE NOTE: row added 2026-08-10, the SAME DAY as the handler — an N2 sequencing miss (row-before-handler), recorded rather than backdated. | HP-8; `CuratorRegistry.setServedAssetDenom` / `_applyConfigChange` |

---

## CU. Custody / issuer-freeze surfaces (PORT-ONLY N4, added 2026-08-27)

N2 rows for the per-position custody + blacklist-auction subsystem
(`specs/FROZEN_COLLATERAL.md`, `contracts/lib/PositionCustody.sol`,
`contracts/lib/SeizureTransfer.sol`, `contracts/lib/AssetFreezeList.sol`).

PROVENANCE NOTE, recorded rather than backdated: rows CU-1 and CU-2 cover admin
params that were SHIPPED BEFORE any row existed (`setCustodiedDenom` /
`setUsdcCustodyImpl` landed with the custody branch). That is an N2
sequencing miss on the original branch. It is logged here at merge time, on the
same day the register gap was found, per the HP-A14 precedent. CU-3 and CU-4 are
row-before-handler and were written first.

The whole subsystem is PORT-ONLY: no Rust or Quint counterpart exists. Parity
audits must not flag any of it as drift (see
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`, "Custody / issuer-freeze").

| # | Organ / Contract | Action / Param | Loss mechanism | Required mitigation | Design anchor |
|---|---|---|---|---|---|
| CU-1 | `Cdp.setCustodiedDenom(bytes32,bool)` | Owner registers/deregisters a denom for per-position custody isolation | Turning a denom OFF while positions hold clone balances strands those balances: `quoteFrozenAuction` skips non-custodied entries, so the lot quotes 0 and the clone's funds are no longer reachable through the auction. Turning one ON does not migrate pre-existing pooled balances, so a freeze that lands on the pooled remainder is not individually sellable. | **TL** post-renounce (owner is renounced, not transferred — the timelock is the only remaining path). Structural: the ZERO-FACE-VALUE ESCAPE means a stranded/deregistered denom can still reach the bad-debt cascade instead of wedging — `startBlacklistAuction` accepts a 0-value lot and `routeFrozenToBadDebt` no longer requires a clone, so no configuration of this flag can leave residual debt with NO write-off path. Loss is bounded to the affected position's own collateral; no cross-position path exists (one clone per position). | `Cdp.sol` `setCustodiedDenom`; `specs/FROZEN_COLLATERAL.md` |
| CU-2 | `Cdp.setUsdcCustodyImpl(address)` (LEGACY NAME; the impl is denom-agnostic) | Owner sets the `PositionCustody` implementation that future clones delegate to | A malicious or broken implementation address drains every clone minted AFTER the change — the clone is an EIP-1167 proxy and its logic is whatever this address holds. | **TL** post-renounce. Structural, and this is the load-bearing part: **already-deployed clones are UNPATCHABLE** — EIP-1167 bakes the implementation into the proxy's runtime code, so changing this field cannot reach a single existing clone or the funds in it. The blast radius is strictly forward-looking, which is why `PositionCustody` is kept deliberately minimal. **CAP**: no owner drain path exists on the clone itself (`onlyCdp` attached / `onlyOwner` detached, no sweep). | `Cdp.sol` `setUsdcCustodyImpl`; `PositionCustody.sol` |
| CU-3 | `Auction.setBlacklistAuctionDuration(uint64)` | Owner sets how long a blacklist auction runs before it can be concluded unsold | Too SHORT: the lot expires into the bad-debt cascade before buyers can bid, so recoverable collateral is written off and the loss is socialized through LtvDisco. Too LONG: the position's residual debt sits unresolved while the Dutch curve decays toward 99% off, and the eventual buyer pays less. | **CAP** — bounded IN CODE to `[MIN_BLACKLIST_AUCTION_DURATION, MAX_BLACKLIST_AUCTION_DURATION]` = [1h, 30d] (`Auction.sol`, `BlacklistAuctionDurationOutOfRange`). Neither extreme is reachable by any admin. **TL** post-renounce for changes inside the band. | `Auction.sol` `setBlacklistAuctionDuration` |
| CU-4 | `Cdp.probeFrozen(uint256,bytes32)` — PERMISSIONLESS keeper lever, no admin param | Anyone records an issuer-freeze verdict for a (position, denom) | THE sharp edge of the subsystem. A FALSE frozen verdict prices the entry at 0, makes the position insolvent, and opens a permissionless Dutch auction decaying to a 99% discount — i.e. a griefer who can forge a verdict buys a healthy position's collateral at 1c on the dollar. Listed here despite not being an admin param because it is the largest capital-loss surface the subsystem adds. | **CAP (unforgeable verdict)**, layered: (a) NO RECIPIENT ARGUMENT EXISTS — `SeizureTransfer.probeSelf` can only send to `address(this)`, deleting the recipient-failure class by construction rather than by check; (b) gas floor `SEIZE_GAS_FLOOR` (400k) enforced BEFORE and AFTER the call, so EIP-150 63/64 underfunding cannot manufacture an OOG-as-freeze; (c) non-zero balance REQUIRED and the probe moves exactly 1 wei to itself — a zero-balance or zero-value probe would false-positive on honest tokens, so the probe reverts rather than guessing, failing toward the SAFE (not-frozen) side every time; (d) the position must exist and must actually hold the denom, and the holder is derived from state, never supplied; (e) the write goes through `_markObservedFrozen`, the same single writer the engine uses. **Structural (recoverable, not terminal)**: the lever is SYMMETRIC — a successful probe CLEARS a stale flag, and the withdraw path self-heals too, after which `Auction.cancelBlacklistAuction` retires the auction. **NOT a liquidation-gate bypass**: the `insolvent` precondition in `liquidate` is untouched; the lever only writes the flag and lets the existing zeroed-price path do the rest. | `Cdp.probeFrozen`; `SeizureTransfer.probeSelf`; adversarial tests E4-E8 in `test/UsdcBlacklistAuction.t.sol` |

| CU-5 | `Collateral.wireCustody(address cdp_, address impl_)` (added 2026-08-27) | Owner ONE-SHOT wiring of the clone recycler: which CDP may acquire/release clones, and which implementation freshly-minted clones delegate to | A wrong `cdp_` hands clone acquisition and release to a foreign contract, which could release live clones onto the free-list for reissue to other positions. A wrong `impl_` mints future clones over malicious logic (same shape as CU-2). | **CAP (one-shot)** — reverts `CustodyAlreadyWired` on a second call, so there is no post-launch repoint and therefore no ongoing owner lever at all. **Structural**: `onlyCustodyCdp` gates both `acquireClone` and `releaseClone`; `acquireClone` independently re-validates every recycled candidate (`!detached()`, `cdp() == custodyCdp`, `isEmpty()`) and SKIPS a failing one rather than reverting, so a poisoned free-list entry can neither be reissued nor block acquisition for everyone. Already-deployed clones are unreachable by this param (EIP-1167, per CU-2). **Deploy gate**: `_assertConformance` pins `collateral.custodyImpl() == cdp.usdcCustodyImpl()`, converting the two-sources-of-truth hazard into a deploy-time failure. | `Collateral.wireCustody`; `Cdp._mintOrRecycleClone` |
