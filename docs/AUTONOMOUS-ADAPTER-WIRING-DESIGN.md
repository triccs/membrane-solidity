# Autonomous Adapter-Wiring Mechanism — Design Memo

**Date:** 2026-08-23 · **Repo:** membrane-solidity (worktree `bold-bhaskara-cb9df0`, HEAD `d55580e`)
**Scope:** How a renounced-ownership system onboards NEW collateral end-to-end — the
cross-organ self-wire (`Cdp`/`LiqQueue`/`LiquidationEngine`) and the oracle price-source
side (template-frozen adapter factory + `Oracle` gate) — and exactly which half is
autonomous vs launch-wired.

**Status of the artifacts.** The adapter stack (`contracts/oracle/Adapter4626Base.sol`,
`Erc4626UnwrapAdapter.sol`, `OracleTemplateFactory.sol` + 3 interfaces) and the two
spec-as-tests (`test/Oracle4626Adapter.t.sol`, `test/AutonomousCollateralWiring.t.sol`)
are WRITTEN. The organ-side wiring they specify is NOT yet implemented — both test files
currently fail compilation against tracked contracts. This memo is the design of record
for that missing half; the "Proposed changes" section is applied by the same workstream.

> **LANDED 2026-08-23 (same session).** All of R1–R5 implemented; both spec-suites green
> (19/19 + 5/5), full suite 3,281/0. One accepted deviation: R4's revert is gated on
> `v3Factory != address(0)` so voting-based (`v3Factory == 0`) deployments keep the
> out-of-band route-voting path — see the KNOWN-BY-DESIGN Bug09 entry. The ground-truth
> line numbers in this memo are pre-landing; re-grep before citing. Bug09 artifacts:
> `test/regression/Bug09.t.sol` + `scripts/check-swallowed-catch.sh` (CI-wired).

---

> ## ⊘ Revision 2026-08-25 — owner ruling: adapter templates stay EVOLVABLE (vote-gated resting state, superseded text is struck, not deleted)
>
> **OWNER RULING 2026-08-25.** Oracle adapter TEMPLATES stay evolvable post-launch.
> The owner registers new templates **directly, with NO vote** (pre-renounce,
> unchanged from this memo); **MBRN voting from the LtvDisco stake** becomes the
> durable **post-renounce** path. This **supersedes in intent** two things in this
> memo — the Verdict table's "template set sealed by a one-way `freezeRegistration()`
> latch" (§Verdict, half A) and **R1**'s "post-renounce, no new adapter can be wired"
> — and it **narrows** the 2026-08-16 autonomy ruling ("nothing owner-gated outside
> launch"): the resting state is now **vote-gated**, not **frozen**. An MBRN-staked
> vote is not a standing admin power, so it is an allowed resting state where
> previously only a permanent freeze was.
>
> **⚠ NOT BUILT. `TemplateVote` is a dated design ruling with a memo — there is no
> `TemplateVote.sol`.** Every mechanism described in this memo, including the
> permanent freeze latch and the owner-only `setAdapterSource`, is **LIVE CURRENT
> BEHAVIOUR** and stays accurate until TemplateVote ships. Nothing below is deleted.
>
> **The immutability correction (why `registerTemplate` is not the lever).**
> `registerTemplate` only flips an enable-bit for template kinds already compiled
> into the deployed factory; no transaction can add code to an immutable contract.
> The real lever is **`Oracle.setOracleFactory`** — a vote re-pointing the adapter
> gate at a NEWLY DEPLOYED factory carrying the new template code — with
> **`Oracle.setAdapterSource`** vote-executable too, or new templates would be
> registerable but un-attachable to any denom.
>
> Follow-on rulings, same day: **TV-R1** weight = the LtvDisco capital-at-risk
> accumulator (staked, slashable MBRN; idle wallet MBRN has zero weight);
> **TV-R2** weight is block-number checkpointed, snapshotted at proposal creation;
> **TV-R3** the stack is a **LAUNCH BLOCKER** — it requires LtvDisco and Oracle code
> changes that cannot be installed after `renounceOwnership()`.
>
> **Canonical source: `docs/TEMPLATE-VOTE-DESIGN.md`** (rulings §7, build order §8).
> Companion amendments: `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
> (Autonomous adapter-wiring entry), `docs/AUTONOMOUS-ORACLE-RISK-REGISTER.md`
> (AOR-1 / summary row / AOR-OQ-6), `specs/AUTONOMOUS_COLLATERAL.md` §12.3.

---

## Verdict

**Two halves with deliberately different trust models:**

| Half | Mechanism | Trust model | Status |
|---|---|---|---|
| A — price source | ⊘ **AMENDED 2026-08-25 — see the Revision banner.** `OracleTemplateFactory` mints adapters from a template set ~~sealed **permanently** by a one-way `freezeRegistration()` latch~~ → the latch and its semantics are UNCHANGED IN CODE and remain live behaviour, but the *permanence* is superseded in intent: post-TemplateVote a Disco-MBRN vote can re-point `Oracle.setOracleFactory` at a new factory carrying new templates. `Oracle.setAdapterSource` accepts ONLY factory-minted adapters (unchanged) | Factory minting is **permissionless**; *wiring* an adapter to a denom is **owner launch wiring** (dies at renounce) — ⊘ superseded in intent 2026-08-25: wiring becomes vote-executable when TemplateVote ships; NOT BUILT, owner-only today | Factory, adapter and owner-only Oracle gate implemented; TemplateVote remains future design |
| B — collateral organs | `LtvDisco.bootstrapAssetIfNeeded` self-wires `Cdp.setAssetToken`, `LiqQueue.addQueue`, `LiquidationEngine.setCollateralToken` in one tx (STEP BA-7), create-once per denom | **Permissionless + post-renounce** — auth is the disco *identity*, granted by three owner launch setters | Implemented; production identity wiring checked by DeployFullSystem conformance |

## Ground truth (verified 2026-08-23)

| Surface | Exists today | Missing vs spec-tests |
|---|---|---|
| `LtvDisco.bootstrapAssetIfNeeded` | `LtvDisco.sol:3103` (guard wrapper); `_bootstrapAsset` `:3116-3222` does decimals probe, fee-on-transfer probe, V3 route pick, `maybeOnboard`, oracle push | STEP BA-7 (three-organ self-wire) absent; no `liqQueueContract` field; oracle push is a swallow-all `try/catch` (`:3216`) — the half-onboard bug |
| `Cdp.setAssetToken` | `Cdp.sol:943-947`, `onlyOwner`, overwrite-allowed | owner-**or-disco** auth; create-once + `AssetTokenAlreadyWired(bytes32)` |
| `LiquidationEngine.setCollateralToken` | `LiquidationEngine.sol:649-653`, `onlyOwner`, overwrite-allowed | owner-**or-disco** auth; create-once + `CollateralTokenAlreadyWired(bytes32)`; no `ltvDisco` field / `setLtvDiscoContract` |
| `LiqQueue.addQueue` | `LiqQueue.sol:1043-1061`, owner-or-positions (`NotOwnerOrPositions` `:673`), already create-once (`DuplicateQueue` `:676`, enforced `:1051`) | third authorized identity (disco); no `ltvDisco` field / `setLtvDiscoContract` |
| `Oracle` adapter gate | `sources` legacy registry `:76`; route registry via `setRouteOracle` `:868` (disco-gated `:873`); `PriceUnavailable` `:95`; one-shot-sink pattern to imitate at `initialize` `:848-855` | `setOracleFactory`, `setAdapterSource`, `FactoryNotSet`, `NotFactoryAdapter(address)`, adapter branch in `getPrice`/`isPriceSafe` |
| Adapter stack | `Adapter4626Base` (growth clamp `_ceiling`/`_clamp` `:145-157`, `readPrice` `:177`, permissionless `poke` `:207`), `Erc4626UnwrapAdapter`, `OracleTemplateFactory` (`isAdapter` registry, freeze latch `:120-123`) | — (complete) |

## Design rulings

**R1 — Adapter WIRING stays launch-gated; permissionless wiring is deferred.**
⊘ **AMENDED 2026-08-25 (owner ruling) — see the Revision banner. Read the scope
carefully: R1 governs the WIRING gate (`Oracle.setAdapterSource`, adapter→denom),
NOT template registration (`registerTemplate`, which code families exist). Those are
two different gates and the amendment must not be read as conflating them.** R1 is
nonetheless affected, on these grounds explicitly: the TemplateVote design makes
`setAdapterSource` **vote-executable too** — not because templates are being
registered by vote, but because a vote that can adopt a new factory (`setOracleFactory`)
would produce templates that are registerable yet **un-attachable to any denom** if the
wiring gate stayed owner-only. So the sentence below — *"Post-renounce, no new adapter
can be wired"* — is superseded **in intent**: post-TemplateVote, a new adapter CAN be
wired post-renounce, by a Disco-MBRN vote. It is **not** superseded in fact:
`setAdapterSource` is `onlyOwner` in the deployed code, TemplateVote is NOT BUILT, and
everything R1 says about owner-REVIEWED clamp params and the DFK-17 reconciliation is
**live current behaviour** and stays accurate until the vote path ships. When it does
ship, DFK-17's precondition binds it exactly as written here (params template-fixed
before permissionless/vote-gated wiring), and the ESA-R7 `marketFactory.isValidMarket`
obligation attaches to the same moment.

`Oracle.setAdapterSource` is `onlyOwner`. Post-renounce, no new adapter can be wired —
the adapter path serves genesis/launch collateral (the yield-dollar carry beachhead);
post-renounce additions use the existing autonomous UniV3-route path
(`setRouteOracle`). This RECONCILES the apparent contradiction with
`DISCO-FAMILY-KEYING-DESIGN.md` DFK-17 ("clamp params must be template-fixed …
before ANY autonomous wiring ships"): `deployErc4626Unwrap`'s caller-supplied
`maxYieldPerSecondWad`/`redeemDivergenceToleranceWad` are owner-REVIEWED at wire time
because wiring is owner-gated. DFK-17's precondition binds the FUTURE permissionless
`setAdapterSource`, which ships only with the family-keying/curated-metadata
workstream. `AUTONOMOUS-ORACLE-RISK-REGISTER.md` open questions AOR-OQ-1..5 stay open
against that future work, not this one.

**R2 — An adapter source, once set, is AUTHORITATIVE and fail-closed.**
New STEP GP-0.5 at the top of `Oracle.getPrice`/`isPriceSafe` (before the route-median
GP-1 branch at `Oracle.sol:391` and the legacy GP-2 branch at `:409`): if
`adapterSource[asset] != 0`, delegate to `IOracleSource(adapter).readPrice(asset)`;
`ok == false` ⇒ `revert PriceUnavailable(asset)` / `isPriceSafe == false`. NO fallback
to routes or legacy tiers — an unrealizable 4626 venue (failed `previewRedeem` probe)
must not be repriced by a manipulable secondary source while stays borrowable. Owner
intent (deliberate wire) outranks autonomous routes on the same denom.

**R3 — Organ self-wire is create-once on the denom, keyed to the token-address trust
anchor.** For an autonomous asset, `denom == bytes32(uint160(token))` — the denom IS
the token, so first-wire-wins is safe and re-wire is meaningless. `Cdp.setAssetToken`
and `LiquidationEngine.setCollateralToken` become create-once (`*AlreadyWired`
errors); `LiqQueue.addQueue` already is (`DuplicateQueue`). Auth on all three becomes
*owner OR the wired LtvDisco identity*; the identity is granted by three owner launch
setters (`LtvDisco.setLiqQueueContract`, `LiqQueue.setLtvDiscoContract`,
`LiquidationEngine.setLtvDiscoContract`) that die at renounce — consistent with the
settled renounce-freezes-config model (never widen that gate). Semantics change note:
the two existing setters lose overwrite-ability; `DeployFullSystem.s.sol` wires each
denom exactly once (`:612`, `:715`), so genesis is unaffected.

**R4 — The half-onboard is fixed by making the oracle push ATOMIC with the bootstrap.**
Today `_bootstrapAsset` swallows `setRouteOracle` failure (`LtvDisco.sol:3216`), leaving
an asset `assetBootstrapped = true`, registered on `Collateral`, with NO price route and
NO retry path (the guard blocks re-bootstrap; `setRouteOracle` is disco-only). Fix:
when `oracleContract != address(0)`, a selected route MUST push successfully and a
production bootstrap with NO selectable route MUST revert
(`BootstrapOracleRouteFailed(asset)`) — the whole onboard is atomic; a failed asset
retries via the permissionless entry point once conditions change. `oracleContract ==
address(0)` (harness config) keeps the current permissive path. Side benefit: a token
with no observable UniV3 route can no longer squat a denom's create-once wiring.

**R5 — STEP BA-7 ordering.** The three self-wire calls run AFTER the existing probes
(decimals, fee-on-transfer, route selection succeed first) and BEFORE
`assetBootstrapped = true` is finalized, all in the same tx — any organ revert
(e.g. `DuplicateQueue` from a launch-wired denom colliding) aborts the whole
bootstrap. `LiqQueue.addQueue` is called with the launch-configured default premium
band; `Cdp`/`Engine` get the token address recovered from the denom anchor.

## Capital-loss surface (N2 — rows added BEFORE handlers)

| New handler | Loss vector | Mitigation class |
|---|---|---|
| `Oracle.setOracleFactory` | point the gate at a rogue "factory" whose `isAdapter` lies | WIN (launch-window only — dies at renounce) + owner-reviewed |
| `Oracle.setAdapterSource` | wire a mispricing adapter (inflated clamp params) for a live denom | WIN + CAP (factory `isAdapter` gate — only template-minted code) |
| `LtvDisco.setLiqQueueContract`, `LiqQueue.setLtvDiscoContract`, `LiquidationEngine.setLtvDiscoContract` | grant the self-wire identity to an attacker contract | WIN (launch-window only) |

Permissionless `bootstrapAssetIfNeeded` itself adds NO owner loss path — it can only
create-once-wire a fresh denom whose token is the denom anchor, at the conservative
0-peer starting LTV, borrow-capped by the junior tranche stake.

## PORT-ONLY (N4)

The entire mechanism — factory, adapters, `setAdapterSource` gate, BA-7 self-wire,
the three identity setters — has NO Rust counterpart (`membrane-core` onboarding is
governance-driven). Tag PORT-ONLY in the landing commit body AND
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`; parity audits must not flag it as
drift. Canonical spec home: `specs/AUTONOMOUS_COLLATERAL.md` gains the oracle-adapter
+ self-wire section (task-#5 spec sync).

## Security considerations

1. **Rogue adapter** → blocked: `setAdapterSource` requires `factory.isAdapter`,
   only factory-minted template code can ever be a source (`NotFactoryAdapter`).
2. **Clamp-param abuse at deploy** → owner-reviewed at wire time (R1); permissionless
   wiring deferred until params are template-frozen (DFK-17).
3. **Donation/rate-spike manipulation of a wired 4626** → `Adapter4626Base` growth
   ceiling clamps upward moves to `maxYieldPerSecondWad`; downward moves pass
   instantly (liquidation-safe).
4. **Unrealizable venue** → `previewRedeem` divergence probe marks unsafe; R2
   fail-closed semantics stop borrowing against it instead of falling back.
5. **Denom squatting / garbage-token bootstrap** → fee-on-transfer probe + R4 route
   requirement + create-once collision aborts + tranche-cap borrow gate.
6. **Self-wire identity theft post-renounce** → impossible: the three identity
   setters are owner-only and owner is `address(0)`.

## Sequencing

1. Oracle half: `adapterSource` mapping, `setOracleFactory`, `setAdapterSource`,
   GP-0.5 branches (+ errors). Makes `Oracle4626Adapter.t.sol` compile+pass.
2. Organ half: identity fields + setters on `LtvDisco`/`LiqQueue`/`Engine`; auth +
   create-once on `Cdp.setAssetToken`/`Engine.setCollateralToken`; `LiqQueue.addQueue`
   third identity.
3. `_bootstrapAsset`: STEP BA-7 + R4 atomic-oracle fix (this closes the task-#3 bug;
   3-artifact protocol applies — the ACW suite is the instance regression; class
   detector = swallowed-catch sweep, see N1 routing).
4. Suite green incl. both spec-tests; then gates: `--sizes` deltas (Cdp/LtvDisco are
   known-red, Engine/Oracle/LiqQueue must NOT newly breach), selector-conformance
   classification for `IOracleTemplateFactory`/`IOracleView`, spec-sync (N6) +
   SPEC_MAP + `AUTONOMOUS_COLLATERAL.md` section.

**Owner decisions flagged (non-blocking, defaults applied):** (a) R1 defers
permissionless `setAdapterSource` to family-keying — confirm; (b) R3 removes
overwrite-ability from two existing owner setters — confirm no operational
re-wire flow depended on it.
