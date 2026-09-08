---
name: membrane-config-and-flags
description: >-
  The single catalog of every configuration axis in membrane-solidity: build
  config (foundry.toml, remappings, foundry.lock), environment variables (FORK_URL,
  CERTORA_KEY, DRIFT_BASE, MUTATION_SANDBOX, MUTATION_DISABLE_VIA_IR, SOLIDITY_ROOT,
  PORT, GOVERNANCE/FOUNDER deploy vars), the on-chain config model (owner≠governance
  two-role split, 14d+2d timelocked config changes, code-immutable hard caps, SET-ONCE
  sinks, settable-but-zero cross-organ addresses and the revert-vs-no-op policy,
  ONBOARDING_WINDOW_DURATION, the CreditPriceController 30% peg→float activation gate),
  which flags are production vs experimental/dead (Staking, Governance stand-in,
  debtAuction sink, DenomResolver, dormant CreditPriceController), and the checklist
  to ADD a config axis. Load this when you need to know a default value, a solc/optimizer/
  via_ir setting, whether a parameter is a config field or a hard-coded constant, which
  env var a script or test reads, whether a contract is wired in production, or how to
  add/change a tunable parameter safely. Triggers: "what's the default for X", "is X
  a config or a constant", "what env var does Y read", "can governance change X", "why
  via_ir", "block_gas_limit", "how do I add a parameter", "is Staking/the debt auction
  used", "when does CDT float", "timelock delay". Verify a value against source before
  quoting; this file date-stamps volatile facts.
---

# membrane-config-and-flags

The configuration reference for the membrane-solidity CDP protocol (a CosmWasm→Solidity
port; "organs" = the ~20 contracts under `contracts/`). Every knob, its default, its
guard, and how to change it — in tables, with a re-verification command per group.

Run all commands from the repo root `/Users/EBmic/membrane-solidity`.

> **Ground-truth policy.** This skill was verified against the current (dirty, ~244
> files modified) working tree **as of 2026-07-08**. Constants and defaults drift.
> Cite **stable anchors** (constant names, function names, `foundry.toml` keys, doc
> section numbers) over raw line numbers in the churning files (`Cdp.sol`,
> `Transmuter.sol`, `LiquidationEngine.sol`, `LtvDisco.sol`, `RevenueDistributor.sol`).
> Before quoting any number to a caller, re-run the matching command in
> **Provenance and maintenance** at the bottom.

## When NOT to use this skill

| You want… | Go to |
|---|---|
| Recreate the build env from scratch; deep EIP-170 / via_ir / submodule build traps | **membrane-build-and-env** |
| Run deploy scripts, the anvil flow, broadcast conventions, mainnet checklist A–J | **membrane-run-and-operate** |
| How a change is classified/gated/merged; the non-negotiable change-control rules | **membrane-change-control** (the "add a config axis" checklist below routes THROUGH it) |
| The wiring/auth graph and why organs connect the way they do | **membrane-architecture-contract** |
| CosmWasm→Solidity translation rules, PORT-ONLY surfaces, the Rust source-of-truth policy | **membrane-port-semantics** |
| The mechanism theory (PD control, RAI bands, PSM, sovereign float) | **membrane-defi-reference** |
| Land the WIP + shrink contracts under 24 KB + mainnet gate | **membrane-launch-campaign** |
| Coverage / mutation / invariant / differential tooling | **membrane-diagnostics-and-tooling** |

This skill answers "what is the value / where is it set / can it change." It does not
teach you how to build, deploy, or measure.

---

## 1. Build configuration — `foundry.toml`

Single source: `foundry.toml` (`[profile.default]`). Verified 2026-07-08.

| Key | Value | Why it is this value |
|---|---|---|
| `src` / `out` / `libs` / `test` | `contracts` / `out` / `["lib"]` / `test` | Contracts live in `contracts/`, not `src/`. |
| `solc_version` | `"0.8.28"` | Pinned. Do not float; a solc bump is a change-controlled event (bytecode + gas shift). |
| `optimizer` | `true` | |
| `optimizer_runs` | `200` | Standard. Lower favors deploy size; relevant to the EIP-170 fight (see membrane-build-and-env / membrane-launch-campaign). |
| `via_ir` | `true` | **Required**: several organs (e.g. `Cdp.sol`) hit *stack-too-deep* without the IR pipeline. Comment in `scripts/mutation-sandbox.sh` states this explicitly. Each via_ir compile is ~30–90 s vs <10 s without. |
| `block_gas_limit` | `9999999999999` | Deliberately absurd. Lifted to run `test_StressUltra_10000Iters_1MBids_TightAlt` — the 10k-iteration LiqQueue stress port executes ~2.9e9 cumulative gas over the (submitBid → liquidate) loop. The real O(1) proof is the in-test assertion that per-call `liquidate` gas ≤ 600k; this cap only accommodates the cumulative wall budget. Rationale is inline in `foundry.toml`. |

`[invariant]` block — tuned for the Quint-mirrored handler suite (Quint = the formal
spec language; each Solidity invariant handler mirrors a Quint action):

| Key | Value | Meaning |
|---|---|---|
| `runs` | `256` | Independent invariant campaigns. |
| `depth` | `50` | Calls per campaign run. |
| `fail_on_revert` | `false` | Reverts are expected (guards fire); a revert is not an invariant failure. |
| `call_override` | `false` | |
| `dictionary_weight` | `80` | Bias fuzz inputs toward the seeded dictionary. |
| `include_storage` | `true` | |
| `include_push_bytes` | `true` | |

`[fuzz]` → `runs = 256`. `[fmt]` → `line_length = 120`, `tab_width = 4`,
`bracket_spacing = false`, `int_types = "long"`, `quote_style = "double"`,
`number_underscore = "thousands"`. Match `[fmt]` when writing code so `forge fmt`
produces no diff.

### Remappings — the vendored-OZ trap

`remappings.txt` (verified 2026-07-08):

```
forge-std/=lib/forge-std/src/
@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/
@openzeppelin/contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/contracts/
```

**Trap:** the three `lib/` entries are NOT all submodules.

| lib dir | Submodule? | How it is pinned |
|---|---|---|
| `lib/forge-std` | **Yes** (`.gitmodules`) | `foundry.lock` → tag `v1.16.1`, rev `620536f…` |
| `lib/openzeppelin-contracts-upgradeable` | **Yes** (`.gitmodules`) | `foundry.lock` → tag `v5.6.1`, rev `7bf4727…` |
| `lib/openzeppelin-contracts` (non-upgradeable) | **No — VENDORED** | Tracked directly in git; **not** in `.gitmodules`, **not** in `foundry.lock`. `git submodule status` does not list it. |

Consequence: `git submodule update --init` does **not** restore
`lib/openzeppelin-contracts`; it is already committed as ordinary files. Never `rm -rf`
it expecting a submodule to re-fetch it — you would delete vendored source. Verify with
`git ls-files lib/openzeppelin-contracts/ | head` (returns tracked files) vs
`git submodule status` (does not mention it).

`foundry.lock` pins only the two real submodules by tag **and** rev. Treat a
`foundry.lock` change as change-controlled.

---

## 2. Environment variables

Every env var an in-repo script or test reads. "Consumer" cites the file that reads it.
All are **read-only leads until re-verified** — grep before trusting.

| Env var | Consumer (file) | Default when unset | When to set |
|---|---|---|---|
| `FORK_URL` | `vm.envOr("FORK_URL","")` in `test/OracleAdapters.t.sol`, `test/DeploymentVault/L0Conformance.t.sol`, `test/Stream1/RouteHealth.t.sol` | `""` → the fork test **skips** itself | Only for a manual mainnet-fork run. **Never set in CI** — `.github/workflows/foundry.yml` runs `forge test -vvv` with no `FORK_URL`, so fork tests self-skip. |
| `CERTORA_KEY` | GitHub **secret**, mapped to job env `CERTORAKEY` in `.github/workflows/certora.yml` | Empty → the certora job prints a warning and **skips** verification | Configure as a repo secret named `CERTORA_KEY`; certoraRun reads it as `CERTORAKEY`. Certora only runs on push to `main`. |
| `DRIFT_BASE` | `specs/scripts/check_drift.sh` (`BASE_REF="${DRIFT_BASE:-origin/main}"`); set to `origin/<base_ref>` by `.github/workflows/drift.yml` | `origin/main` | Override locally to diff SPEC_MAP drift against a different base ref. |
| `MUTATION_SANDBOX` | `scripts/mutation-sandbox.sh` | `/tmp/membrane-mut-sandbox-$NAME` | Point mutation runs at a specific sandbox dir. Mutation is **sandbox-only** — it must never mutate the working tree. |
| `MUTATION_DISABLE_VIA_IR` | `scripts/mutation-sandbox.sh` (`= "1"` check) | `0` (via_ir stays ON) | Set `=1` ONLY for lib-only campaigns whose tests compile without via_ir (~3–9× faster). Leave OFF for organ campaigns (`Cdp.sol` etc. hit stack-too-deep); a pre-flight baseline build catches the bad case. |
| `SOLIDITY_ROOT` | **membrane-core** sibling repo: `specs/scripts/gen_traces.sh` | `/Users/EBmic/membrane-solidity` | Override the output root where the Quint→ITF differential traces are written (`$SOLIDITY_ROOT/test/differential/traces`). Set it if this repo is checked out elsewhere. Also documented in `test/differential/README.md`. |
| `PORT` | `script/anvil-test.sh` (`PORT=${PORT:-8545}`) | `8545` | Change the anvil RPC port for the local deploy-conformance flow. |

Deploy-script env vars (read via `vm.envOr(...)` in `script/`, all with baked-in
defaults so a deploy never *requires* them — but production MUST override the dummies):

| Env var | Consumer | Default (dummy) | Set for production |
|---|---|---|---|
| `GOVERNANCE` | `script/DeployFullSystem.s.sol`, `script/DeployLiquidationCore.s.sol` | `address(0xBEEF)` | Real governance multisig, **distinct** from owner (constructor enforces owner≠governance — see §3). |
| `FOUNDER` | `script/DeployFullSystem.s.sol` (FounderRevenue + Vesting) | `address(0xF04D)` | Founder recipient for the PORT-ONLY vest/skim. |
| `UNISWAP_V3_SWAP_ROUTER` | `DeployFullSystem.s.sol`, `DeployLiquidationCore.s.sol` | `address(0)` | Real router. |
| `DEPLOYER_PK` | `test/anvil/CdpFixedRatePegDebt.s.sol` | anvil key `0xac0974…` | Never commit a real key. |

Deploy-script anatomy and the mainnet checklist live in **membrane-run-and-operate**.

---

## 3. On-chain configuration model

The protocol splits config into four tiers by how hard it is to change. Know which tier
a value is in *before* you propose changing it.

### 3.1 Two-role owner / governance split

Implemented once in `contracts/lib/AccessControl.sol` (contract `MembraneAccessControl`);
every organ inherits it and calls `_initAccessControl(owner, governance)` from its
constructor/initializer. Mirrors the Rust `Config.owner` / `Config.governance` two-role
split (Amendment 4).

| Rule | Where | Behavior |
|---|---|---|
| owner ≠ governance, both non-zero | `_initAccessControl` | reverts `ZeroAddress` / `OwnerGovernanceCollision`. Structural witness: `inv_owner_governance_distinct` per organ (SPEC_MAP.md). |
| owner transfer is 2-step | `proposeOwnerTransfer(new)` → `acceptOwnerTransfer()` (pending-owner accepts) | proposing/accepting governance as owner reverts `OwnerGovernanceCollision`. |
| governance update is immediate, gov-only | `updateGovernance` (`onlyGovernance`) | new gov must be non-zero and ≠ owner. |
| owner can renounce (one-way) | `renounceOwnership` (`onlyOwner`, `whenInitialized`) | after renounce every `onlyOwner` path reverts; the organ is then governed only by `onlyGovernance` + timelocked config changes. Cross-organ wiring (`initialize`) is one-shot, so the graph is frozen post-renounce. |

Modifiers: `onlyOwner`, `onlyGovernance`, `onlyOwnerOrGovernance`, `whenInitialized`.

### 3.2 Timelocked config changes (14d + 2d)

Category-A / B parameter changes (the capital-loss surface) go through a request/execute
timelock in `MembraneAccessControl`. Delays are constants in `contracts/lib/Constants.sol`
(library `MembraneConstants`):

| Constant | Value | Role |
|---|---|---|
| `DEFAULT_TIMELOCK_REQUEST_S` | `14 days` | request → unlock delay |
| `DEFAULT_TIMELOCK_EXECUTE_S` | `2 days` | unlock → expiry execute window |

Flow (all in `AccessControl.sol`):

1. `requestConfigChange(fieldId, newValue)` — **owner-only**. Window is
   `[createdAt+14d, createdAt+16d]`. Re-requesting an already-pending `fieldId` reverts
   `ChangeAlreadyPending`; `cancelConfigChange` first.
2. `executeConfigChange(fieldId)` — **permissionless** (anyone pays gas inside the
   window). Reverts `TimelockNotElapsed` before unlock, `TimelockExpired` after. Calls
   the organ's `_applyConfigChange` override.
3. Each organ overrides `_applyConfigChange(fieldId, newValue)` to switch on `fieldId`,
   `abi.decode` the value, validate against the hard cap, and store. Unknown field →
   `revert UnknownConfigField`. Example: `RevenueDistributor._applyConfigChange` handles
   exactly `bytes32("revdist.split")` and reverts everything else.
4. `_govOrTimelock(fieldId)` is the auth predicate (`msg.sender == governance` OR a
   satisfied timelock window) for one-shot Cat-A actions whose value rides in calldata
   rather than a stored config field. Mirrors `specs/quint/lib/access_control.qnt:gov_or_timelock_satisfied` (the `quint/…` form in Constants.sol dev comments is shorthand for `specs/quint/…`).

The mitigation codes used in the capital-loss surface: **TL** = timelock, **GOV** =
governance multisig, **CAP** = hard contract-level cap, **WIN** = onboarding/switching
window. Defined in `specs/CAPITAL_LOSS_SURFACE.md` §"Mitigation legend".

### 3.3 Code-immutable hard caps (Amendment 4 — NOT config fields)

**Ruling:** hard caps are code-level `constant`s, immutable by owner AND governance.
Amendment 4 forbids making a hard cap a settable config field — a config change can only
move a value *within* its cap. Every timelocked setter validates its input against one of
these. Source: `contracts/lib/Constants.sol` header + `specs/SPEC_MAP.md` §"Capital-loss
access control (Amendment 4)".

| Constant (`MembraneConstants`) | Value | Guards |
|---|---|---|
| `MAX_LTV_HARD_CAP` | `9e17` (90%) | collateral `max_ltv`, disco queue LTV slot |
| `MAX_STARTING_LTV` | `4e17` (40%) | starting LTV ≤ this (< the 90% global cap) |
| `MAX_USAGE_FEE` | `5e16` (5%) | Transmuter `usage_fee` |
| `MAX_REVDIST_PERCENTAGE` | `5e17` (50%) | Transmuter `revenue_distributor_fee_percentage` |
| `MAX_MAX_MGT_FEE` | `1e18` (100%) | Transmuter / LtvDisco `max_management_fee`. **✓ RULED INTENTIONAL (owner ruling, 2026-07-11):** the 100% code ceiling is correct; the protection is the per-manager INCREASE-TIMELOCKED fee-change discipline, not a tight global cap — `LtvDisco.requestManagerFeeChange` (`LtvDisco.sol:1198`) stamps `unlockTs = now + config.managerFeeChangePeriod` (`:1208`, floored at `MIN_SWITCHING_PERIOD_S`, `:568-569`), executed only via `executeManagerFeeChange` (`:1221`), so depositors always get the full notice window to withdraw before an increase lands (rationale engraved at `Constants.sol:33-46`; decreases are instant). **Spec docs are STALE pending amendment:** `specs/quint/lib/access_control.qnt:54`, `SPEC_MAP.md:139`, and `CAPITAL_LOSS_SURFACE.md` A16/A19 still record 25% — a parity audit hitting this must cite this ruling, not flag it as a divergence bug. Follow-up owed (proper PR per change-control, like `MAX_INTEREST_RATE_BPS`'s "Amendment 5" block): amend the Quint spec + SPEC_MAP + CAPITAL_LOSS rows to 100% with an amendment note. |
| `MAX_LIQ_FEE` | `1e17` (10%) | LiquidationEngine / CDP `liq_fee` |
| `MAX_INTEREST_RATE_BPS` | `1e18` (100%/yr) | CDP interest rate base (Amendment 5 raised 50%→100%) |
| `MAX_COMPARATIVE_RATE` | `1e18` (100%/yr) | comparative-rate base |
| `MAX_AFFILIATE_FEE` | `5e16` (5%) | affiliate fee |
| `MAX_PRICE_DEVIATION_PCT` | `1e17` (10%) | oracle max deviation per update |
| `MAX_DAILY_BORROW_PCT` | `1e17` (10%/day) | daily borrow flow limit |
| `MAX_ORACLE_STALENESS_S` | `1 hours` | oracle staleness |
| `MIN_SWITCHING_PERIOD_S` | `7 days` | Transmuter switching-period **floor** |
| `MIN_UNSTAKING_PERIOD_S` | `7 days` | LtvDisco unstaking-period floor |
| `MIN_UNBONDING_PERIOD_S` | `7 days` | staking unbonding floor |
| `DAILY_WINDOW_S` | `1 days` | daily borrow window |
| `REVENUE_DISPERSAL_WINDOW_S` | `7 days` (`uint64`) | RevDist `distribute()` cadence — **now immutable** (the `setRevenueDispersalWindow` setter was removed, Phase O Stream 3.D) |
| `DECIMAL_FRACTIONAL` | `1e18` | the 1e18 fixed-point unit |

PORT-ONLY founder economics (no Rust counterpart; do NOT flag as parity drift — see
membrane-port-semantics): `FOUNDER_VEST_RATIO = 9e16` (9%), `FOUNDER_REVENUE_RATIO = 1e16`
(1%), `FOUNDER_VEST_DURATION_S = 1460 days`.

### 3.4 SET-ONCE sinks and settable-but-zero cross-organ addresses

Some cross-organ addresses are settable **once** and then frozen; others default to
`address(0)` and gate their use with a zero-check. Two distinct policies:

| Policy | Meaning | Example |
|---|---|---|
| **SET-ONCE (revert on re-point)** | first wiring allowed; re-pointing a wired address reverts. Migrate by redeploying. | `RevenueDistributor.setTransmuter` / `setDiscoExcessYield` — revert `SinkAlreadyWired` if already set. Rationale: a compromised owner cannot redirect held revenue to a hostile contract. `initialize(...)` is likewise one-shot (`AlreadyInitialized`). |
| **NO-OP when unset (hold, don't revert)** | if a *revenue sink* is `address(0)` or its credit call reverts, `RevenueDistributor.distribute()` **holds** that slice on a ledger (emits a `Todo*Unset` event) instead of reverting, so one dead sink can't halt distribution. | RevDist guards every sink call with `if (address(x) != address(0)) …` and try/catch; on unset/failure it credits the held-revenue ledger for later `flushHeld`. |
| **REVERT when required address unset** | a cross-organ address that is load-bearing for a privileged action reverts if unset/unauthorized. | `RevenueDistributor` deposit path reverts `NotAuthorized` if the source isn't allowlisted; `NotCdp` if the caller isn't `cdpContract`. LtvDisco reverts `NotAuction` if the caller isn't the wired `auctionContract`. |

**Rule of thumb:** revenue *distribution* fails **open** (holds and continues);
*authorization* and *set-once wiring* fail **closed** (revert). When adding a cross-organ
address, decide which policy applies and cite it in the CAPITAL_LOSS_SURFACE row.

### 3.5 Immutable windows

| Config | Value | Where | Note |
|---|---|---|---|
| `ONBOARDING_WINDOW_DURATION` | `90 days` | `contracts/Collateral.sol` (`public constant`) | Autonomous permissionless collateral onboarding is only allowed while `now < onboarding_window_end` (= deploy + 90 days). The **duration** is a code constant, not a config field — it bounds the blast radius of the no-GOV autonomous-add path (`AddAssetAutonomous`, CAPITAL_LOSS_SURFACE row A4, mitigation **WIN**). |

### 3.6 The peg → floating-sovereign-currency activation gate

The protocol's defining end-state: CDT starts as a pegged stablecoin (bootstrap phase)
and, with **no governance trigger**, autonomously begins to float once external adoption
crosses a threshold. Two layered, code-constant gates — both **present in production but
dormant by design** until crossed:

| Layer | Contract | Constant | Value | Effect |
|---|---|---|---|---|
| Base gate | `CapController` | `MIN_EXTERNAL_THRESHOLD` | `1e17` (10%) | Keeps the 180-day baseline external-ratio TWAP at 0 until 10% of CDT supply is held *outside* the Transmuter over a 180-day (`BASELINE_WINDOW`) window; also requires `MIN_PROTOCOL_AGE = 180 days`. Below this, the PD control law returns early. |
| Float gate | `CreditPriceController` | `ACTIVATION_THRESHOLD` | `30e16` (30%) | Sits ON TOP of the base gate. Once the CapController baseline external-ratio TWAP reaches 30% (derived from the IMF ~30% "structurally competitive" currency-substitution threshold), the controller activates its RAI-style asymmetric redemption-price bands. CDT then floats free of the fixed peg. |

`CreditPriceController` safety rails (all `public constant`): `REDEMPTION_RATE_CAP = 15e16`
(15%/yr max drift under total oracle capture), `MAX_CEILING = 10e18`, `MIN_REDEMPTION = 1e17`,
`MAX_REDEMPTION = 10e18`, `MAX_ELAPSED = 7 days`. The asymmetric band (documented divergence
from the original spec doc, in the contract header): price above ceiling → ceiling rises /
redemption falls; price below floor → redemption rises, floor frozen; within band → dead
zone. The controller never mutates CDP debt principal — it exposes the redemption price as
a **valuation** source only. Mechanism theory: **membrane-defi-reference**;
open-problem framing: **membrane-research-frontier**.

> The 30% figure is `CreditPriceController.ACTIVATION_THRESHOLD`, **not** a CapController
> field. The brief phrasing "CapController's 30% gate" is imprecise — CapController's own
> gate is 10%; the 30% float trigger is layered on top in CreditPriceController.

---

## 4. Production vs experimental / dead flags

Do NOT assume a deployed contract is a live path. As of 2026-07-08 (protocol-owner
rulings recorded in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`):

| Contract / surface | Status | Detail |
|---|---|---|
| `Staking.sol` | **NOT IN USE** (owner ruling 2026-07-06) | Earns nothing in the port. `depositFee` has no production caller (RevenueDistributor never routes to Staking — revenue goes junior/senior/disco/reserve + founder skim only); `claimRewards` computes/emits but transfers nothing. Dead surface, not a bug. Do NOT flag staking revenue as parity drift or build on the fee-accrual machinery. Analysis: `docs/STAKING-REWARDS-PAYOUT-GAP.md`. |
| `Governance.sol` | **Interim Phase-C stand-in** | Accepts caller-supplied voting power / total stake because Staking isn't wired (`stakingVotingPower` is set but unread). A complete bypass primitive as written. **Gate deployment on wiring real stake reads** — verify current status before relying on it. |
| `debtAuction` sink (`LiquidationEngine`) | **Present-but-DO-NOT-WIRE** | The hook exists; the canonical deployment should leave it unwired. The Rust `DebtAuction` Item is dropped entirely — the port uses a `reserve → disco → junior → senior` cascade with senior-refill-from-future-revenue, no MBRN debt auction (`specs/BAD_DEBT_WATERFALL.md`). Double-booking if *multiple* bad-debt sinks are wired is a real finding (M2); the unused hook's presence is by design. |
| `Auction.sol` MBRN sale | **Live** (distinct from debtAuction) | The `mbrnSale` singleton IS the bad-debt MBRN-sale path (discount-curve only, no TWAP/oracle). Do not confuse it with the dropped Rust `DebtAuction`. Kept asymmetric vs Staking (`sendToStakers=false`, `Auction.stakingContract=0`) to avoid a constructor cycle. |
| `CreditPriceController.sol` | **Production, DORMANT until gate** | Deployed but inert until the 30% external-ratio gate crosses (§3.6). Not experimental — it is the intended float mechanism. |
| `DenomResolver` (`contracts/oracle/DenomResolver.sol`) | **DEAD** | Library present, **zero callers** (`grep -rn "DenomResolver\." contracts/ | grep -v DenomResolver.sol` returns nothing, 2026-07-08). Latent issues matter only once wired. |
| `DecimalNormalizer` (`contracts/lib/DecimalNormalizer.sol`) | **WIRED — the KNOWN-BY-DESIGN "dead" note is now stale** | The 2026-07-06 register lists it alongside DenomResolver as "not imported by live paths," but the current working tree calls `DecimalNormalizer.toCanonical/fromCanonical` in `LtvDisco.sol` (`toCanonical`/`fromCanonical` externals) and `Oracle.sol`. **Flag this drift**; do not route around it. Re-verify before treating DecimalNormalizer as dead. |
| `Cdp.freezeTimer`, `Acquisition.claim` mint path, `Vesting` clawback burn | **Dead / removed by prior stream reverts** | Fail-open where relevant; do not assume the protection is active. |

---

## 5. How to ADD a configuration axis

Adding or changing a tunable parameter is a **change-controlled event**. This checklist
is the ordering; the *authority* for each gate is **membrane-change-control** — do not
route around it (the drift gates, PR checklist, and CAPITAL_LOSS_SURFACE row-before-handler
rule are non-negotiable).

Order matters. Do them in this sequence:

1. **CAPITAL_LOSS_SURFACE row FIRST.** Before writing any handler, append a row to
   `specs/CAPITAL_LOSS_SURFACE.md` with the loss mechanism and its required mitigation
   code(s) — **TL** (timelock), **GOV** (governance), **CAP** (hard cap), **WIN**
   (window). SPEC_MAP.md states this verbatim: *"When a new param is added to any organ,
   append a row there BEFORE writing the corresponding execute handler."* A row with no
   mitigation is a violation of the top-level `inv_no_unilateral_capital_loss_path`.
2. **Decide the tier (§3):** is it a settable **config field** (goes through the 14d+2d
   timelock, bounded by a hard cap) or a **code-immutable constant** (a new hard cap, or
   a value Amendment 4 forbids making settable)? Hard caps may NOT be config fields.
3. **Quint var + SPEC_MAP row.** Add the matching `var` to the organ's `.qnt` module and
   a row to `specs/SPEC_MAP.md`. The `sync-verbose-specs` skill + the drift gate enforce
   this; a state var without a SPEC_MAP row fails `specs/scripts/check_drift.sh` (and the
   `drift` workflow). Per `specs/PR_CHECKLIST.md`: "New state variable added? → matching
   `var` in organ.qnt and a SPEC_MAP row."
4. **Write the handler.** If a config field: add the `bytes32("organ.field")` case to the
   organ's `_applyConfigChange` override, `abi.decode` the value, validate against the
   cap, store, emit. Guard direct Cat-A callsites with `require(_govOrTimelock(fieldId))`.
   If a hard cap: add the `constant` to `MembraneConstants` and reference it in the
   validator.
5. **Invariant witness.** Add the Quint invariant per `require!` / `return Err` branch
   (PR checklist: "New execute handler? → an invariant per branch") and a Foundry
   invariant handler mirroring it. See **formal-verification** for the "verified enough"
   bar and mutation kill-rate.
6. **Test + docs.** Unit + fuzz/invariant test; update the relevant `specs/verbose/0[0-4]-*.md`
   (the `sync-verbose-specs` PostToolUse hook triggers on state-var / external-function /
   precondition / invariant / cross-organ changes).
7. **Re-verification command.** Add the constant/field to §Provenance below (or the
   organ's own doc) so the next reader can re-confirm it.

The full classification of *which* gate a given change needs, and the incident behind each
non-negotiable, is **membrane-change-control**.

---

## Provenance and maintenance

Volatile facts are date-stamped **2026-07-08** against the dirty working tree
(HEAD `04ba404`, bad-debt-waterfall rework in flight). Re-run per group before quoting.

| Claim group | Re-verify command (from repo root) |
|---|---|
| Build config (solc, via_ir, optimizer, block_gas_limit, [fuzz]/[invariant]) | `cat foundry.toml` |
| Remappings + vendored-OZ trap | `cat remappings.txt; git submodule status; git ls-files lib/openzeppelin-contracts/ | head -1` |
| Submodule pins | `cat foundry.lock; cat .gitmodules` |
| Env vars (consumers) | `grep -rn 'FORK_URL\|CERTORAKEY\|CERTORA_KEY\|DRIFT_BASE\|MUTATION_SANDBOX\|MUTATION_DISABLE_VIA_IR\|SOLIDITY_ROOT\|\bPORT\b\|GOVERNANCE\|FOUNDER' test script scripts .github specs/scripts` |
| `SOLIDITY_ROOT` (sibling repo) | `grep -n SOLIDITY_ROOT /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh` |
| Timelock delays (14d/2d) | `grep -n 'DEFAULT_TIMELOCK_REQUEST_S\|DEFAULT_TIMELOCK_EXECUTE_S' contracts/lib/Constants.sol` |
| Owner≠governance enforcement | `grep -n 'OwnerGovernanceCollision\|_initAccessControl\|renounceOwnership\|_govOrTimelock\|proposeOwnerTransfer\|acceptOwnerTransfer' contracts/lib/AccessControl.sol` |
| Hard-cap constants | `grep -n 'MAX_\|MIN_\|_HARD_CAP\|REVENUE_DISPERSAL_WINDOW_S' contracts/lib/Constants.sol` |
| SET-ONCE sinks + revert-vs-noop | `grep -n 'SinkAlreadyWired\|setTransmuter\|setDiscoExcessYield\|UnknownConfigField' contracts/RevenueDistributor.sol` |
| Onboarding window | `grep -n ONBOARDING_WINDOW_DURATION contracts/Collateral.sol` |
| Peg→float gate (10% / 30%) | `grep -n 'MIN_EXTERNAL_THRESHOLD\|ACTIVATION_THRESHOLD\|REDEMPTION_RATE_CAP' contracts/CapController.sol contracts/CreditPriceController.sol` |
| Dead/experimental flags | `grep -n 'Staking\|Governance\|debtAuction\|DenomResolver\|DecimalNormalizer' audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`; `grep -rn 'DenomResolver\.\|DecimalNormalizer\.' contracts/ | grep -v 'Resolver.sol\|Normalizer.sol'` |
| CI drift-base staleness (known open issue) | `sed -n '/Checkout (Core)/,/fetch-depth/p' .github/workflows/drift.yml` |

### Known open issue (flag, don't route around)

`.github/workflows/drift.yml` checks out `membrane-core` with **no `ref:`** →
GitHub uses that repo's **default branch** (`main`, ~11 months stale as of 2026-07-08),
not the canonical parity tip `c87c2ff7…` on `new-age-cdp`. The Quint baseline-tree parity
step therefore diffs against stale spec. This is a **known defect to fix** (pin the ref),
not a fact to design around. The canonical Rust source-of-truth policy lives in
**membrane-port-semantics**.
