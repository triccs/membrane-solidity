# TemplateVote — durable governance for oracle adapter templates (memo, 2026-08-25)

**Status: MEMO ONLY. No `TemplateVote.sol` is written.** Per the house
memo→ruling→register pattern, this precedes both the CAPITAL_LOSS_SURFACE rows
(N2) and any handler. Two decisions below need a dated owner ruling before code.

Owner ask (2026-08-25): *"allow me the owner and MBRN voting from the Disco to
add new oracle adapter templates so that we can continue evolving. To clarify, I
the owner dont need a vote."* Reference implementation to copy from:
`membrane-core` `contracts/governance` (an Astroport Assembly fork).

Related: `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md` (the first template this governs),
`docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md` R1 (defers permissionless wiring here),
`specs/CAPITAL_LOSS_SURFACE.md` §AAW/§ESA.

---

## 1. What the ruling actually requires (the immutability correction)

The intuitive design — "let a vote call `registerTemplate`" — **cannot deliver
evolvability**. `OracleTemplateFactory` is immutable: `registerTemplate` only
flips an enable-bit for template kinds whose deploy functions are already
compiled into the deployed bytecode. A genuinely new adapter family is new
*code*, and no transaction can add code to a deployed contract.

The real lever is therefore **factory adoption** — authorizing a vote to trust a
NEWLY DEPLOYED factory that contains the new template code. `setAdapterSource`
must be vote-executable too, or new templates would be registerable but
un-attachable to any denom.

| Surface | Adds new code? | Verdict |
|---|---|---|
| `registerTemplate` (enable a compiled kind) | No | Useful, insufficient alone |
| `setAdapterSource` (wire adapter→denom) | No | **Required** — else templates are inert |
| factory adoption | **Yes** (a new factory carries new templates) | **THE lever** |

### 1.1 Factory trust must become a SET, not a pointer (owner ruling 2026-08-25, TV-R6)

> **⊘ OWNER RULING 2026-08-25 (TV-R6).** Owner: *"do we need to set the factory
> though? or set existing factories?"* Ruled: **a set.** `Oracle.oracleFactory`
> becomes an approved-factory mapping; adoption is ADDITIVE.

Today `oracleFactory` is a single `address` (`Oracle.sol:86`) and
`setAdapterSource` gates on `IOracleTemplateFactory(oracleFactory).isAdapter(...)`
(`Oracle.sol:260-263`). Re-pointing does **not** break already-wired adapters —
`getPrice` reads `adapterSource[asset]`, never the factory — but it permanently
severs the ability to wire NEW instances from the old factory. Consequences of
keeping the pointer:

- Every new factory must **recompile every prior template family** or those
  families become un-listable. Family N's deploy re-ships families 1..N−1:
  compounding redeploy cost and a fresh audit surface each time.
- A legitimate adoption can silently cause an **availability regression** (a
  family that quietly stops being listable), which is a failure mode nobody
  reviews for.

The set fixes both: a new factory carries ONLY its new family, and prior
factories keep minting theirs.

```
  setOracleFactory(v2)              addFactory(v2)
  ├─ v1 adapters already wired  ok  ├─ v1 adapters already wired  ok
  └─ NEW wiring from v1        DEAD └─ NEW wiring from v1          ok
     └─ so v2 must re-ship v1's        └─ v2 ships only what's new
        families to stay listable
```

**Implementation:** `mapping(address => bool) approvedFactory`, with
`setAdapterSource(bytes32 asset, address factory, address adapter)` verifying
`approvedFactory[factory] && IOracleTemplateFactory(factory).isAdapter(adapter)`.
Naming the factory explicitly keeps the check O(1) and avoids iterating a growing
set (the `block_gas_limit` trap again) — and it is safe precisely because the
named factory is verified against the approved mapping, not trusted from the
adapter. Removal (`removeFactory`) blocks NEW wirings while leaving existing
`adapterSource` entries untouched — a clean revocation path the single pointer
only offered by accident.

**Honest scoping of the security gain:** additive adoption improves the
*accident* surface (no availability regressions, no forced re-ships), not the
*attack* surface. Adopting a MALICIOUS factory is exactly as dangerous as
re-pointing to one — either way it can vouch for a rogue adapter. So this does
NOT justify relaxing the TV-R5 quorum for factory adoption; §5.1 keeps it at 33%.

**Row impact:** `AAW-A1` currently rates `setOracleFactory`
(`specs/CAPITAL_LOSS_SURFACE.md:181`). It must be re-scoped to `addFactory` /
`removeFactory`, with removal's availability-only loss mechanism rated
separately, when this lands.

## 2. LOAD-BEARING: the whole system must ship PRE-RENOUNCE

`renounceOwnership()` is permanent and every `onlyOwner` path dies with it
(`accesscontrol-renounce-freezes-timelock`). Three independent facts force the
entire TemplateVote stack into the pre-renounce window:

1. `Oracle.setAdapterSource` / `setOracleFactory` are `onlyOwner` today
   (`Oracle.sol:925-968`). Authorizing a vote executor as a second identity is an
   **Oracle code change**.
2. Any protocol-wide stake accumulator (§3) is an **LtvDisco code change** — new
   state plus new write sites in `deposit`/`requestUnstake`/`cancelUnstake`.
3. `LtvDisco.emissionsVotingContract` is set only in the one-shot `onlyOwner`
   `initialize()` (`LtvDisco.sol:625-650`); there is no setter. If TemplateVote
   is ever to block unstaking of vote-backing stake through that hook, it must be
   deployed and wired before renounce, or LtvDisco needs a new setter added
   pre-renounce.

**Consequence: "we can add this later" is false.** Post-renounce there is no path
to install it. This belongs on the launch checklist, not a follow-up sprint.

## 3. Vote weight — the one genuine design decision

LtvDisco has **no protocol-wide stake total**; everything is keyed per-asset
(`assetTotalMbrn[asset]` `LtvDisco.sol:346`, `_userVtTotal[user][asset]` `:399`,
`_voterStake(asset,voter)` `:2599-2604`). Three candidate primitives:

| Option | Weight source | Gas | Ships pre-renounce? | Alignment |
|---|---|---|---|---|
| **A — sum per-asset over the asset list** | `Collateral.assetList()` × `voterStakeIn` | **REJECT** — `_assetList` (`Collateral.sol:75`) has NO cap and grows monotonically; an unbounded loop in the weight/tally hot path is precisely the repo's documented `block_gas_limit` masking trap (passes tests at low asset counts, dies later) | n/a | n/a |
| **B — protocol-wide accumulator in LtvDisco** | new `protocolStake[user]`, maintained O(1) alongside existing per-asset bookkeeping | O(1) | **Required** (LtvDisco code change) | Weight = **capital actually at risk in Disco** |
| **C — MBRN ERC20Votes checkpoints** | raw token balance, checkpointed | O(1), free snapshots | Yes (new contract only) | Weight = **token holdings**, at-risk or not |

**Recommendation: B.** C's only real advantage — "no pre-renounce change needed"
— is illusory, because §2.1 already forces an Oracle change into that window
regardless. What remains is a pure alignment question, and C decouples governance
power from capital at risk: anyone who buys MBRN and leaves it idle in a wallet
outvotes a curator with the same MBRN staked and slashable behind a live asset.
That inverts the protocol's own skin-in-the-game thesis on the *one* lever that
can install new pricing code. B keeps the vote in the hands of people who lose
money when the templates they approve turn out to be wrong.

B must copy LtvDisco's existing and correct cooldown semantics: weight is dropped
at `requestUnstake` time via the `pendingUnstakeVt` reservation
(`LtvDisco.sol:966-974`), not at completion — exiting stake never votes.

## 4. Snapshot — required, and nothing existing can be reused

`voteRoute` has **no snapshot**: it checks live stake and rescales votes when
stake moves (`_syncVotesToStake` `LtvDisco.sol:2616-2629`). `BackingDeposit.startTime`
(`:183`, written `:781`) is **never read anywhere** — and each `deposit()` mints a
fresh key with a fresh timestamp, so it is resettable and unusable as a
stake-age gate as written.

For a 7-day, 66%-threshold vote that can install new oracle code, live weighting
permits *see-proposal → acquire → stake → vote*. Recommend **checkpointing the §3
accumulator** (block-number → value, ERC20Votes-style) and snapshotting at
proposal creation. Cost is one SSTORE on stake-changing ops; those are rare
relative to the risk being defended. The cheaper alternative — live weight plus
blocking `requestUnstake` while a vote is active — is O(1) and reuses the
anticipated `hasAnyVotes` pattern, but leaves the acquire-to-vote window open.

## 5. Lifecycle — copy the Rust parameters, drop the Rust machinery

Deploy constants: `membrane-core/contracts/launch/src/reply.rs:33-39`. Bounds:
`packages/membrane/src/governance.rs:10-19`. **Every row below was re-verified
against the Rust source on 2026-08-25** (an earlier summary of these values had
two errors, corrected here):

| Element | Rust (verified) | Port | Why |
|---|---|---|---|
| Quorum | **33%** — `PROPOSAL_REQUIRED_QUORUM = "0.33"` (`reply.rs:38`). Denominator is **total network voting power**, not turnout: `proposal_quorum = (total_votes + aligned_power) / total_voting_power` (`contracts.rs:503`) | **33%** | Copy |
| Threshold | **66%** — `PROPOSAL_REQUIRED_THRESHOLD = "0.66"` (`reply.rs:39`); measured against votes CAST, and force-set to 50% for proposals with no executables (`contracts.rs:512-515`) | **66%** | Supermajority is the real defense once quadratic is dropped |
| Voting period | **1 day by default** — `PROPOSAL_VOTING_PERIOD = *VOTING_PERIOD_INTERVAL.start()` and that interval is `BLOCKS_PER_DAY..=14*BLOCKS_PER_DAY` (`governance.rs:16`). **7 days is not the default** — it is a FLOOR forced on any proposal carrying executable messages (`contracts.rs:206-207`) | **7d flat**, no expedited | A TemplateVote proposal ALWAYS carries executables, so 7d is the effective Rust behavior for this proposal class. Setting it flat removes a footgun. Expedited exists only for the vesting contract (`contracts.rs:1206-1231`) — no analogue |
| Execute delay | **~6 seconds, almost certainly a bug**: `PROPOSAL_EFFECTIVE_DELAY = 1` carries the comment `//1 day`, but `DELAY_INTERVAL` is denominated in BLOCKS (`governance.rs:17`), so a real day is `BLOCKS_PER_DAY`=14400. The literal `1` is multiplied by 6 at the use site → 6s (`reply.rs:35`) | **2d — deliberate divergence, not a copy** | Do NOT port this value. 2d matches the repo's existing 14d+2d timelock rhythm and is the mitigation the CLS rows will claim |
| Expiration | 14d — `*VOTING_PERIOD_INTERVAL.end()` (`reply.rs:36`) | **14d** | Copy |
| Min proposer stake | 1,000 MBRN — `*STAKE_INTERVAL.start()` = `1000000000` base units (`governance.rs:19`) | **carry a floor** | Cheap anti-spam gate |
| Quadratic (sqrt) | ON by default | **DROP** | Rust has zero sybil defense: splitting one stake across N wallets yields N·sqrt(x) > sqrt(N·x), so it strictly *rewards* the whale it targets. Linear + 66% does the real work |
| Delegation (≤10% commission, fluid re-delegation) | Full system in staking | **DROP** | Per-delegation sqrt bookkeeping is sign-sensitive and bug-prone; a single-purpose template vote does not need a delegate market |
| Alignment/Pending phase, Align votes | Yes | **DROP** | General-DAO bootstrap machinery; overkill for one decision type |
| Proposal gate | network stake floor + proposer power > 0 | **min proposer stake** | Keep one cheap anti-spam gate |

Executed payload is deliberately narrow: **only** `registerTemplate`,
`setAdapterSource`, `setOracleFactory` on the Oracle/factory pair — not an
arbitrary `CosmosMsg`-style batch. A general execute surface would make this the
protocol's universal backdoor.

> **⊘ OWNER CLARIFICATION 2026-08-26.** The absence of a Rust-style general
> Governance/Assembly contract in the Solidity port is an **intentional port
> skip**, not a gap. TemplateVote is purpose-built machinery for one decision
> type; it is not, and must not grow into, a port of the Assembly. The deployed
> `Governance` stand-in (`DeployFullSystem.s.sol:434`; KNOWN-BY-DESIGN C7 —
> accepts caller-supplied voting power) is NOT a base for TemplateVote.

### 5.1 Quorum is TIERED BY BLAST RADIUS (owner ruling 2026-08-25, TV-R5)

> **⊘ OWNER RULING 2026-08-25 (TV-R5).** Owner: *"quorums should be smaller for
> templates since they don't go into use immediately and the risk is isolated to
> the markets that DO onboard it — at least 20%, but higher seems unnecessary."*
> Accepted, with the tiering below: the premise is exactly right for two of the
> three executable surfaces and does not hold for the third.

| Executable | Blast radius | In use on execution? | Quorum |
|---|---|---|---|
| `registerTemplate(kind)` | None until an adapter is minted AND wired — a registered kind prices nothing | **No** | **20%** |
| `setAdapterSource(asset, adapter)` | **One denom.** Authoritative for that asset with no fallthrough (`Oracle.sol` STEP IPS-0.5, `:526-532`); other assets keep their own sources | Yes, that asset only | **20%** |
| `setOracleFactory(addr)` | **Protocol-wide.** Re-points the gate that vouches for EVERY future adapter; a rogue factory makes `isAdapter` lie for all subsequent wirings (already rated AAW-A1) | Not immediately, but poisons all later wiring | **33%** |

**Threshold stays 66% on all three.** Quorum and threshold do different jobs:
lowering quorum makes it easier to *reach* a decision, lowering threshold makes
it easier to *pass a bad one*. Only the former is wanted here.

**What 20% actually buys — state the arithmetic.** Passing needs quorum
participation AND 66% of cast votes in favour, so the minimum yes-weight is
`quorum × threshold`: **13.2%** of all capital-at-risk weight at 20% quorum,
versus 21.8% at 33%. That is the number to accept or reject, not the quorum
figure on its own.

**The strongest argument FOR the lower number is liveness.** Under TV-R1 the
electorate is not all MBRN holders — it is staked, non-exiting Disco stake only,
a materially smaller base. A quorum that cannot realistically be met converts the
"durable post-renounce path" into owner-only-forever, which is precisely the
resting state this whole memo exists to escape. An unreachable quorum is not a
safe failure mode; it is a silent one.

**Qualification on "isolated" — corrected 2026-08-25 after verifying the
waterfall.** An earlier draft of this memo claimed bad debt on one asset "reaches
the shared junior/senior waterfall." That was imprecise. Verified split:

- **PRINCIPAL loss IS asset-scoped.** Tranche entitlements are keyed per-asset
  (`trancheStates[asset][isJunior].total_staked`, `Transmuter.sol:817-823`,
  `:854-858`) and no path debits another asset's `total_staked` during
  absorption. Juniors/seniors of unrelated assets keep their capital.
- **YIELD is socialized, deliberately.** While any asset has an open senior
  haircut hole, `distribute()` routes 100% of EVERY asset's revenue into
  `refillLargestFirst`, which selects the largest open claim across all assets
  (`RevenueDistributor.sol:594-597`, `Transmuter.sol:1023-1058`). The spec states
  this is intentional (`specs/BAD_DEBT_WATERFALL.md:20-26`, `:375-396`;
  in-code comment `Transmuter.sol:1014-1015`).

So the owner's per-asset containment premise is **correct for principal** and the
socialization is **a yield haircut on other assets, not a capital haircut**. The
TV-R5 20% quorum reasoning survives on the stronger reading.

> **⚠ SUSPECTED CRITICAL, OUT OF SCOPE FOR THIS MEMO (spawned separately,
> 2026-08-25).** The verification also surfaced that the LiquidationEngine routes
> bad debt keyed by the CREDIT denom (`LiquidationEngine.sol:1995` — and
> `creditDenom` appears nowhere in `DeployFullSystem.s.sol`, so it falls back to
> the literal `bytes32("cdt")`) while every absorption sink is keyed by
> COLLATERAL denom. If that holds end-to-end, waterfall steps 2–7 absorb NOTHING
> and the entire loss lands on the global step-8b sink as an unclaimable hole.
> UNPROVEN — needs a through-the-engine PoC that fails on current code. Does not
> change any ruling in this memo; noted so the isolation claim above is read as
> *spec-and-tranche-accounting* isolation, not a claim about the live path.

## 6. Owner leg

Pre-renounce the owner calls `registerTemplate` / `setAdapterSource` /
`setOracleFactory` directly, no vote, unchanged from today. TemplateVote is a
*second* authorized identity, not a replacement. The factory's one-way
`freezeRegistration()` latch is **superseded for the template surface** — the
supersession needs dated amendments in three docs (tracked separately) or an
audit pass will read the change as a regression.

## 7. Owner rulings — 2026-08-25

> **⊘ OWNER RULING 2026-08-25 (TV-R1) — vote weight is DISCO CAPITAL-AT-RISK.**
> Option **B** adopted; option C (MBRN token checkpoints) rejected. Weight is a
> new O(1) protocol-wide accumulator in LtvDisco counting MBRN actually staked
> behind live assets and slashable, with exiting stake dropped at
> `requestUnstake` per the existing `pendingUnstakeVt` semantics
> (`LtvDisco.sol:966-974`). Idle wallet MBRN carries **zero** governance weight.
> Rationale of record: the one lever that can install new pricing code must be
> held by parties who lose money when the code they approved misprices.

> **⊘ OWNER RULING 2026-08-25 (TV-R2) — the weight is CHECKPOINTED.**
> Block-number checkpoints on the TV-R1 accumulator, snapshotted at proposal
> creation; weight reads `getPastWeight(voter, proposal.snapshotBlock)`. Stake
> acquired after a proposal is posted has zero weight. Accepted cost: one SSTORE
> on stake-changing operations. The cheaper live-weight + block-unstake variant
> is rejected — it leaves the see-proposal→acquire→vote window open.

> **⊘ CONSEQUENCE (TV-R3) — pre-renounce sequencing is a LAUNCH BLOCKER.**
> Both rulings require code inside LtvDisco and Oracle (§2). Neither can be
> installed after `renounceOwnership()`. TemplateVote therefore ships before
> launch or the durable post-renounce governance path never exists at all.

> **⊘ OWNER RULING 2026-08-25 (TV-R4) — the owner keeps a SOLO template path,
> permanently.** Clarified by the owner: *"I want to be able to pass in new
> templates solo as well."* The vote is an ADDITIONAL path, never a replacement,
> and the solo path must survive `renounceOwnership()` — not just the launch
> window.

### 8. TV-R4 — how a permanent solo path is actually built

`onlyOwner` cannot carry this: `renounceOwnership()` is permanent and kills every
`onlyOwner` route (`accesscontrol-renounce-freezes-timelock`). The repo already
has the right home — `MembraneAccessControl`'s **three-role split**
(`contracts/lib/AccessControl.sol`): `owner` (renounced at launch), `governance`
(**never renounced**), and owner-initiated timelocked config. The solo lever
therefore rides the `governance` role, giving three authorized identities on the
template surface:

| Path | Identity | Survives renounce | Vote? | Delay |
|---|---|---|---|---|
| Launch wiring | `owner` | No — dies at renounce | No | None (WIN) |
| **Owner solo, permanent (TV-R4)** | `governance` | **Yes** | **No** | **Timelocked — see below** |
| MBRN vote (TV-R1/R2) | TemplateVote executor | Yes | 33%/66%/7d | 2d execute delay |

**CONSTRAINT — solo yes, instant no.** An *instant* permanent single-address
lever on the one surface that can install new pricing code is precisely what
`AC.inv_no_unilateral_capital_loss_path` forbids
(`specs/CAPITAL_LOSS_SURFACE.md:5-9`: no single address may cause capital loss in
one tx or before a public mitigation window elapses). Under N2 a param with no
recognized mitigation is *rejected at design review* — so an unmitigated instant
solo path cannot ship as written. The admissible form keeps the owner acting
**alone and without a vote**, but behind the existing **14d request + 2d execute**
timelock (`_govOrTimelock`, `AccessControl.sol:264-270`), which is the same
mitigation class every other permanent config lever in this protocol already
carries. The owner still decides unilaterally; users simply get a public window
to exit first.

> **⊘ OWNER RULING 2026-08-25 (TV-R4 CONFIRMED) — timelocked, with a rotatable
> governance wallet.** Owner: *"yes, timelock TV-R4 & add a wallet to the
> deployment script that it is set to and ensure this wallet can change once its
> live to a new address."* Solo path = `governance` role behind the standard 14d
> request + 2d execute timelock. Mitigation of record: **TL+GOV**.

**Rotation — already supported, but one-step.** `updateGovernance(address)` is
`onlyGovernance`, so the wallet rotates ITSELF and therefore survives
`renounceOwnership()` — exactly the requirement, no new machinery needed
(`AccessControl.sol:190-196`). It is guarded against zero and against colliding
with `owner` (`inv_owner_governance_distinct`).

> **RECOMMENDED HARDENING (needs a ruling).** `updateGovernance` is **immediate
> and one-step**. Since this role survives renounce and is shared by every organ
> inheriting `MembraneAccessControl`, a single mistyped or compromised call
> permanently destroys the solo lever protocol-wide with **no recovery** — the
> owner cannot repair it post-renounce. The owner-transfer path already uses a
> safer two-step propose/accept (`AccessControl.sol:145`, `:153`). Recommend
> mirroring it: `proposeGovernanceTransfer` / `acceptGovernanceTransfer`, so the
> incoming wallet must prove it can transact before the role moves.

**Deploy wiring (TV-R4).** `DeployFullSystem.s.sol` must set a real `GOVERNANCE`
address rather than a placeholder, since it is the permanent solo lever. Add it
alongside the existing deploy vars, assert it is non-zero and distinct from the
owner in the script's conformance `require()` block (that block is what the CI
deploy-conformance sim gates on), and confirm it is threaded into every organ's
`_initAccessControl(owner, governance)`. Any organ left with a placeholder
governance is a permanent hole.

## 9. Build order (unblocked)

1. `specs/CAPITAL_LOSS_SURFACE.md` §TV rows — N2, before any handler. Must cover
   BOTH the vote executor and the TV-R4 `governance` solo lever.
2. `TemplateVote.sol` (proposal lifecycle §5, narrow execute payload).
3. `LtvDisco` protocol-wide checkpointed accumulator (TV-R1/TV-R2).
4. `Oracle`: authorize **two** additional identities on `setAdapterSource` /
   `setOracleFactory` — the TemplateVote executor and the `governance`/timelock
   path (TV-R4). Same for `OracleTemplateFactory.registerTemplate`, which is
   `onlyOwner` + freeze-latched today.
5. Tests, then N6 spec sync + the dated doc amendments (§6).

### 9.1 Forward obligation — amend when TemplateVote LANDS (not before)

The dated amendments of §6 have been applied (2026-08-25) to
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` (Autonomous adapter-wiring entry),
`docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md` (Revision banner + Verdict table half A
+ R1), `specs/AUTONOMOUS_COLLATERAL.md` §12.3, and
`docs/AUTONOMOUS-ORACLE-RISK-REGISTER.md` (AOR-1 residual, AOR-1 summary row,
AOR-OQ-6).

The following passages were **deliberately left untouched**: they describe the
freeze latch as permanent, which is an accurate statement of **live current
behavior** in the deployed code. They become wrong only at the moment TemplateVote
ships, and must be amended **in that landing commit**, not now:

| Location | What it asserts today | Amend to |
|---|---|---|
| `specs/verbose/04-infrastructure.md:395` | contract-table row: template set "sealed by a one-way `freezeRegistration()` latch" | seal is re-openable by a vote adopting a new factory |
| `specs/verbose/04-infrastructure.md:464-466` | `setSeriesBandConfig` + `registerTemplate(ExpirySeries)` "die at `freezeRegistration()` — no curated safety parameter or template kind can be introduced post-freeze" | post-freeze introduction happens via vote-adopted new factory |
| `specs/verbose/04-infrastructure.md:1655` (ADP-2) | invariant: register/unregister revert `RegistrationFrozenError` after freeze (one-way latch) | invariant holds per-factory; add the vote-executable `setOracleFactory` path |
| `specs/verbose/04-infrastructure.md:1658` (ADP-5) | same for `setSeriesBandConfig` | same |
| `specs/verbose/04-infrastructure.md:1805` | file-map row: "Template-frozen adapter factory" | template-frozen **per factory**, factory swappable by vote |
| `contracts/oracle/OracleTemplateFactory.sol` NatSpec (`:15-16`, `:31-33`, `:107-108`, `:117`, `:132`, `:171-173`) | "permanently closes", "the factory has NO privileged", "can NEVER be cleared … the only way to add a template family is a new factory", "frozen for the life of the factory" | all still true **of one factory instance**; add that `Oracle` can be vote-re-pointed to a successor factory |

Rule for whoever lands the code: **do not pre-emptively soften these.** A doc that
claims a vote path exists before `TemplateVote.sol` does is a worse defect than one
that lags a day.

**Amend when TemplateVote lands** (these accurately describe live behavior today
and must NOT be pre-emptively rewritten): `specs/verbose/04-infrastructure.md`
lines ~395, ~464-466, ~1655, ~1658, ~1805, and the `freezeRegistration`
permanence NatSpec in `contracts/oracle/OracleTemplateFactory.sol` (~15, 33, 107,
117, 153, 164, 180-181, 217).
