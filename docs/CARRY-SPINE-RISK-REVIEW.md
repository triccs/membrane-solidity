# Carry-Spine Risk Review — working inventory

> **Historical review (protocol owner decision 2026-09-08).** Retained as the September 6 investigation record. Findings and proposals below must be checked against later owner rulings and current code; this document does not reopen κ usage caps or the trailing payment window. See `docs/CS3-CONTAINMENT-DESIGN.md` and the current `specs/CAPITAL_LOSS_SURFACE.md` for the containment and redemption φ design.

**Date opened:** 2026-09-06 · **Branch:** `docs/carry-spine-risk-review` (off
`feat/carry-usp-free-deployed-debt` @ `f44de61d`) · **Owner ask:** "iron out what
the actual risks are" of the carry-spine landing (free deployed debt CS-1/CS-2 +
the three-way split). Base design: `docs/CARRY-SPINE-DESIGN.md`; N2 rows
HP-A16/HP-A17 in `specs/CAPITAL_LOSS_SURFACE.md`.

This file is the session's working ledger: every risk gets a verdict —
ACCEPT (with reasoning), HARDEN (with the change), or ESCALATE (owner ruling
needed). Nothing here is settled yet; seeded from the build session's own notes.

## Seed inventory (from the build session — verify, don't trust)

| # | Risk | Where | Seed notes |
|---|---|---|---|
| R1 | **Canonical allowlist freezes at renounce** — post-renounce, no NEW venue can ever become rate-eligible; the zero-rate universe is frozen at the launch-curated set. Conflicts with the "autonomous evolution" thesis the rest of the protocol follows (autonomous collateral onboarding exists; autonomous venue onboarding does not). | `DeploymentVaultFactory.registerCanonicalVenueTarget` (onlyOwner) | Deliberate trade in HP-A16. The design alternative on record: HP-31's payment-floor discipline (a venue qualifies by PAYING ≥ avoidance rate — unfakeable settled CDT) could replace owner curation and is renounce-proof. Deferred in the build; this review should decide ACCEPT vs build the floor. |
| R2 | **Unregister has no grace window** — de-canonicalizing a target starts charging every position deployed there at the next touch, retroactively for the current window (min-clamp charges the whole elapsed window at the lower coverage). | `canonicalVenue` computed live; vault-agent note #4 | Borrowers punished for an owner action they didn't cause. Candidate hardening: unregister stamps a grace timestamp; coverage counts until grace end. Or ACCEPT: pre-renounce-only lever, operational discipline. |
| R3 | **Recall principal-vs-claim skew** — `repayUserDebt` reduces `depositPrincipal` by CDT *sent* but burns shares at pre-fee value; for USDC vaults sent < valueSpent (usage-fee haircut), so post-recall principal errs HIGH. Claim leg usually still binds via the min(). | vault-agent note #3; `DeploymentVaultBase.repayUserDebt` | Quantify the worst case (max usage fee × recall size); confirm the claim leg always caps it; if not, subtract valueSpent instead. |
| R4 | **Coverage warm-up overcharge UX** — deposit mid-window ⇒ that window fully charged; withdraw needs a pre-poke (`accrue`) or the closing window is fully charged. Errors deliberately on the charge side, but the UX depends on frontends poking accrual around coverage changes. | `_accruePosition` STEP 1b min-clamp | Confirm CdpRouter can batch poke+deposit / poke+withdraw atomically; if not, add router helpers. App-side note for membrane-app. |
| R5 | **Undeployed-debt asymmetry as marketing honesty** — "zero interest" copy must say deployed-into-canonical-venues; undeployed debt pays the avoidance base (1% genesis). Shell-dodge via non-canonical wrappers is blocked, but the copy and the docs must not overclaim. | marketing no-dials-usp.md; audit session pinged | Verify the audit session's re-check lands; align copy. |
| R6 | **CDT-vault payment floor still unbuilt** (HP-31 second half) — a CDT-denominated *listed* CuratorVault faces no redemption discipline and no minimum payment; deferred as vault-side (not borrower-side) in the build. Re-examine whether any borrower-side leak reopens through it. | CuratorRegistry; deferred item in CARRY-SPINE-DESIGN §5 | Interacts with R1's alternative (payment floor machinery would serve both). |
| R7 | **Curator fee cap is 100%** — `curatorFeeWad ≤ WAD`; a curator can (after the 7d gate) take the entire residual gain above the protocol leg. Depositors' only defense is exit during the gate. MetaMorpho caps fee at 50%. | `CuratorVault.declareCuratorFee` | Decide: hard cap (e.g. 50%) vs market discipline. Note protocol leg is gathered first either way. |
| R8 | **Per-owner-per-venue stamp UX** — first-registered position monopolizes a venue's coverage for that owner; moving it requires deregister+re-register (and eats a charged window per R4). Multi-position borrowers may be surprised. | `venueCoverageClaimedBy` | Probably ACCEPT + document; check the lens should expose the stamp. |
| R9 | **Dust principal after full exit** — `depositPrincipal` can hold wei-dust with zero shares (floor rounding); `coverageOf` correctly reports 0. Confirm nothing else ever reads `depositPrincipal` directly for eligibility. | vault-agent note #2 | Grep-and-verify item. |
| R10 | **Gas-bomb/griefing economics at accrual** — 3 venues × 2 gas-capped external calls per accrual on every position touch. Capped at 150k each; failure = charge side. Verify the added gas on hot paths (borrow/repay/liquidate) is acceptable and that a reverting canonical venue can't make accrual annoying-expensive (it can't make it revert). | `_positionCoverage` | Measure with forge snapshot on the hot paths. |
| R11 | **Settle liveness for the curator leg** — partial-liquidity settles pay protocol first (correct), curator gets remainder; a chronically illiquid vault under-pays the curator silently. Curator's own lever is buffer management. | `settleProtocolPayment` gather order | Probably ACCEPT (matches HP-38c teeth direction); confirm no accounting residue. |
| R12 | **3-way-apply contamination class** — the build session caught two stale-branch hunks (withdraw gate removal, setAssetToken auth) via the test suite. Worth a one-off `git diff master` full-hunk audit on this branch as review hygiene, since one commit carries multiple agents' work. | branch diff | Mechanical sweep; also confirms nothing else slid in. |

## Method

Adversarial per-row: try to REFUTE the mitigation, not confirm it. Use the
evm-defi-audit skill's posture; read `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
first (N3). Code changes that fall out go through bug-to-hardening (N1) on their
own branches; rulings get dated entries per membrane-change-control §5.

---

# Verdicts — review pass 2026-09-06

Owner was live during the pass; dated rulings below are from that session.
**Sequencing ruling (owner 2026-09-06): spine merges to master AFTER the small
hardenings from this review land on the spine branch; the R1 permissionless
rail is its own memo + branch off master, built before renounce.**

## R1 — HARDEN (owner ruling 2026-09-06: "zero rate on deployments needs to be permissionless")

> **SUPERSEDED — read `docs/CARRY-SPINE-OFFSET-DESIGN.md` (CS-3) for the ruled
> mechanism.** Everything below is the derivation that led there and is kept for
> provenance. Two claims in it are withdrawn; see "Remaining to close this pass" §5.

The owner ruled mid-review that rate-eligibility must not freeze at the
launch-curated allowlist. Adversarial findings that shaped the mechanism:

- **Attack×lever matrix**: template + probe + principal ledger + stamp + min-clamp
  kill simple-swap venues, address swaps, mark inflation, double-cover,
  retro-timing, and gas-bombs (A1-A3, A5-A8). The open hole is **A4
  behave-then-backdoor**: a venue that honors the creation probe
  (`DeploymentVaultFactory.sol:238-252`) then returns deposits to its owner
  while quoting `claim = principal`. One-tx, ~zero-capital via flash-deposit-drain
  (deposit X, venue hands it back same tx; wrapper principal ledger and venue
  quote both stay X forever ⇒ permanent full coverage). The transmuter gate
  (`DeploymentVaultBase.sol:466-487`) prices only the recall/conversion path —
  A4 never touches it. Payoff is bounded to avoidance-rate evasion
  (HP-A16: never principal loss), but evasion becomes free for anyone who can
  deploy a contract — guts the only price on perpetual CDT leverage.
- **Why the template cannot gate this**: the wrapper's two load-bearing inputs
  cross into creator-chosen code — `venue = abi.decode(venueData)` at
  `DeploymentVault4626.sol:25`, money leaves via `venue.deposit` (`:39`), value
  is `venue.previewRedeem` (`:58`). Same structure as the HP-38b ruling at the
  curator layer (audited code, curator-influenceable quote input): a quote is a
  claim; don't rate on claims.
- **Branch sweep (2026-09-06)**: NO unmerged branch contains any venue
  rate-eligibility mechanism beyond `isFactoryVault` + the allowlist.
  `feat/points-emissions-affiliates` is curator-reward alignment, not venue
  authenticity. `the-mechanism-library/` has nothing venue-shaped. The only
  bonded/slashed non-owner-curated eligibility model in repo history is the
  MERGED `CuratorRegistry` bond+slash (`CuratorRegistry.sol:194` `bondOf`,
  HP-7/8/37c) — a template to port, not a ready solution.

**Mechanism proposal (CS-3, NEW this session — not from any prior chat/doc;
pending owner ratification of a dedicated design memo):** port the
CuratorRegistry bond shape down to venue targets + make the creation probe
continuous: (1) permissionless bonded `registerCanonicalVenueTarget`;
(2) permissionless challenge = forced withdrawal of the wrapper's claimed
value into template custody (HP-34 realized-withdrawable doctrine — "the
probe, re-runnable at any time, sized to the claim"); (3) dwell rule defeats
flash-passes (challenged value sits in wrapper custody; pulling it out shrinks
coverage); (4) failure ⇒ slash + de-canonicalize, and the min-clamp
retro-charges the faker's whole open window (R2 semantics as teeth);
(5) challenger stakes a fee paid to depositors on a passed challenge
(prices griefing), rate-limited per target. Allowlist stays as launch
bootstrap rail. Open params for the memo: bond size, challenge stake, dwell
length, rate limit.

## R2 — ACCEPT (owner-confirmed 2026-09-06; runbook recorded)

Confirmed: no grace window (`DeploymentVaultFactory.sol:172-179` flips a bool),
`canonicalVenue` read live (`:186-188`), min-clamp `Cdp.sol:4145` charges the
WHOLE elapsed window at `min(covNow, covLast)` ⇒ unregister retro-charges up to
100% of the window (overcharge = gross·u/D, unbounded in D). Reasons to accept:
pre-renounce-only lever (verified: onlyOwner, no other callers, renounce zeroes
owner); charge-side bias is the design's stated posture; retro-charge is the
CORRECT outcome for a caught fake venue (and becomes CS-3's teeth); for honest
delists the free mitigation is operational — `Cdp.accrue` is permissionless
(`Cdp.sol:2364`), so poke all affected positions BEFORE unregistering.
**Runbook: never unregister an honest target without a prior accrue sweep.**

## R3 — HARDEN (owner-confirmed "simple fix"; N1 branch off the spine)

REFUTED mitigation. `repayUserDebt` burns shares at pre-fee value
(`DeploymentVaultBase.sol:557`, `valueSpent`) but reduces principal by post-fee
CDT received (`:564`, `sent = fromBuffer + cdtFromConversion`, where the
transmuter's public path takes `uf ≤ MAX_USAGE_FEE = 5e16` — `Transmuter.sol:1773-1788`,
`lib/Constants.sol:34`). The claim leg of `coverageOf`'s min (`:453-458`) does
NOT bind in the normal solvent case (shares were burned correctly, so claim
tracks true value ≥ inflated principal ⇒ principal leg passes the inflation
through). Worst case: principal overstated by 5% of the recalled amount —
coverage errs on the FREE side, violating CS-1's charge-side principle.
**Fix SHIPPED (2026-09-06): `_reducePrincipal(user, valueSpent)`** on branch
`fix/carry-spine-recall-principal` (`dc403c02`; R12 removal `bde0cc95`). NOTE:
the ledger's original formula `fromBuffer + valueSpent` was WRONG — `valueSpent`
is initialized to `fromBuffer` at `DeploymentVaultBase.sol:505` and already
includes it; the original form would double-count the buffer (spot-check
verified). N1 artifacts shipped in `test/CarryCoverage.t.sol`: instance
regression `test_recall_usdcVault_reducesPrincipalByPreFeeValue` + fuzz class
detector `testFuzz_recall_principalReductionCoversValueSpent` (256 runs), both
plain-forge-test wired; pre-fix RED captured in the commit body (997.5 CDT
principal inflation on a ~99,750 recall at 1% fee). Full suite on the fix
branch: 3698 passed / 0 failed / 3 skipped; selector gate PASS.

## R4 — HARDEN (owner-confirmed 2026-09-06: "ship the auto-poke"): wrapper auto-poke

Mitigation half-REFUTED: `Cdp.accrue` is permissionless (`Cdp.sol:2364-2380`)
but `CdpRouter` has no accrue in `ICdpForRouter` (CdpRouter.sol:12-27) and
venue deposits/withdrawals never pass through the router, so the design memo's
"frontends poke atomically" is not achievable in one tx for EOAs. Damage
bounded: one window of avoidance-rate interest on the withdrawn coverage.
**Proposed fix: `DeploymentVaultBase.withdraw/redeem` best-effort
`try cdp.accrue(owner_, [venueCoverageClaimedBy(owner_, this)])` BEFORE
`_reducePrincipal`** — covered window settles at zero automatically.
**Owner ruling 2026-09-06: SHIP IT** onto `fix/carry-spine-recall-principal`,
with N1 artifacts. Best-effort only — a revert in `accrue` must never block a
withdrawal; the catch branch falls back to exactly today's charge-side behavior.

## R5 — ACCEPT (copy is disciplined; two app-repo handoffs)

`membrane-app/docs/marketing/no-dials-usp.md:33-39` carries the correct
qualifier and future-gates present-tense claims on the master merge (verified
unmerged); no live page ships "zero interest" unqualified (grep-verified).
Handoffs (app repo): (1) `SEO_RULESET.md:110` lists "interest-free crypto loan"
as a target keyword with no qualifier — conflicts with the MYCELIUM_NARRATIVE
ban (Aug 24) if followed literally; (2) reconcile that ban with no-dials-usp's
(later, Sept 6) "Deployed debt IS free" language.

## R6 — ACCEPT (no borrower-side leak through CDT vaults)

`CuratorVault` does not implement `IDeployableVenue` ⇒ not registrable on a
position; no wiring path from coverage/accrual into the curator layer (grep:
zero cross-references). Avoidance-rate discovery excludes CDT vaults from
numerator AND denominator (`CuratorRegistry.sol:820`); redemption walk skips
them (`RedemptionEngine.sol:243,254`). The deferred HP-31 floor is vault-side
fairness only. Interacts with R1: CS-3, if ratified, supplies the discipline
machinery both halves can share.

## R7 — ACCEPT (owner ruling 2026-09-06: keep 100%, market discipline)

Cap verified `CuratorVault.sol:638` (≤ WAD); 7d raise gate solid (re-declares
only extend, never shorten; decreases immediate); protocol leg gathered first
(`:574-580`). The review surfaced the illiquidity-trap combo (curator controls
both fee and exit liquidity — `maxWithdraw` bounded by `_instantLiquidity()`,
no fee-specific lock) and the owner ruled it a depositor-diligence problem;
gains-only charging means principal is never at risk. Dated ruling recorded here.

## R8 — ACCEPT (document; public getter suffices)

Stamp semantics confirmed (`Cdp.sol:2696-2698` set-if-unclaimed, `:2727-2729`
clear, `:2908-2910` clear-on-liquidation-fail). First-registrant monopoly per
owner+venue is intended anti-double-cover. No lens exposure, but
`venueCoverageClaimedBy` is a public mapping — the auto-getter + events serve
frontends. App-note: expose the stamp in the venue UI; poke accrue before
deregister (comment at `Cdp.sol:2723-2726`).

## R9 — ACCEPT (grep-verified)

No production site reads `depositPrincipal` outside `coverageOf`'s min gate;
`Cdp.sol:4103` consumes only `coverageOf`. Dust-with-zero-shares is inert
(claim=0 binds). Only cost-basis ledger in the codebase.

## R10 — ACCEPT (measured 2026-09-06)

Non-participants pay ~nothing: the only external calls (`factory.canonicalVenue`
`Cdp.sol:4093`, `venue.coverageOf` `:4098`) sit inside the loop over
`p.deployedTo` (`:4090`) — empty array ⇒ zero iterations; overhead is two
SLOADs, and STEP 1b is further gated on `gross > 0 && principalDebt > 0`
(`:4138`). Participants (opt-in): measured over the CarrySpine/CarryCoverage
suites, `Cdp.accrue` min 119,715 / median 244,719 / avg 253,132 / max 429,860
gas (1,569 calls); `registerDeploymentVenue` ~130k; liquidate-with-recall up to
468k. Structural worst case ≤ 3 venues × 2 views × `VENUE_VIEW_GAS_LIMIT` 150k
(`Cdp.sol:209`), all charge-side on failure. Cost lands only on the opted-in
borrower; griefing is self-inflicted gas.

## R11 — HARDEN (owner ruling 2026-09-06: owed ledger)

Confirmed: partial-liquidity settles silently forgive unpaid legs —
`lastSettledAssets = totalAssets()` unconditional (`CuratorVault.sol:614`), no
owed variable exists, protocol-first split (`:576-580`) means curator shorts
first. One-way revenue leak to depositors; not principal-touching. Gaming
vector: settle is permissionless and the curator controls liquidity ⇒ a
curator-depositor can engineer illiquid self-settles to dodge the protocol leg;
counter-pressure is ranking + redemption walks (bites only when redemption
volume exists). Options put to owner: ACCEPT (HP-38c posture) vs ~10-line owed
ledger (`owedProtocol += protocolPay − actual`, paid first next settle).
**Owner ruled the owed ledger 2026-09-06**; shipping on
`fix/carry-spine-recall-principal` with N1 artifacts. Second reason it is the
right call, surfaced after the ruling: CS-3 makes `realizedRate()` = settled
payments ÷ AUM the LADDER RUNG (`CuratorRegistry.sol:559-571,577-580`), so a
forgiven leg understates a vault's rung and buys it a longer freshness window —
the leak stops being revenue-only and becomes a discipline bypass.

## R12 — HARDEN (trivial) + ACCEPT (disclosed scope-creep)

Full hunk audit vs master: everything traces to the spine except (1) orphaned
`error AssetTokenAlreadyWired` + stale "create-once" comment at
`Cdp.sol:668-675` — dead residue of the reverted stale-branch auth hunk
(zero references repo-wide); **remove on the hardening branch**; (2) the
`Collateral.enabled` DISPLAY-ONLY comment ruling (comment-only, self-disclosed
in KNOWN-BY-DESIGN) — ACCEPT as bundled ruling, note for the merge message.

## R1 addendum — design evolution from the live owner exchange (2026-09-06)

Owner objection 1 (ACCEPTED, revises CS-3): a withdraw-NOW challenge would
slash honest-but-illiquid venues (sUSDe cooldown, Aave utilization) — "venues
aren't always gonna be liquid, that's why we had the bond setup." Revision:
challenges run on the venue's OWN declared exit window (adapter templates know
each venue's liquidity shape), bond-first slashing absorbs ambiguity (HP-37b
deterrence posture). A time-boxed challenge still kills A4: capital that must
be returnable on demand within the window is not free capital; the dwell rule
traps returned value behind the principal ledger.

Owner proposal (payment-offset): charge the 1% base, credit back what the
venue pays the protocol (pay 0.5% ⇒ charged 0.5%). Analysis: unfakeable
(settled CDT), permissionless, kills A4 free — but it is the avoidance rate
RELOCATED (wrappers are feeless, so a new yield skim funds it ⇒ honest
deployed cost ≈ avoidance; and a gains-contingent payment goes to 0 in
zero-yield months ⇒ backend charge snaps to 1% ⇒ negative carry returns).
Owner's own verdict: "doesn't sound good enough."

Owner question (capital-in-vault as signal): answered — capital is a signal
only where measurable: template custody (balanceOf fact, but idle-drag =
HP-39 anti-pattern) or challenged/settled flows. Venue-quoted AUM and
third-party-depositor signals are fakeable/sybilable (HP-38b).

~~Proposed synthesis: TWO RAILS~~ **OWNER RULING (2026-09-06, later same
session): challenge idea REJECTED — do not re-propose. PAYMENT-OFFSET is the
R1 model** (single rail): borrower rate = max(0, avoidance − venue's settled
payment rate), permissionless, no allowlist/bond/challenge machinery. Owner's
negative-carry rebuttal accepted: carry flips negative only when venue yield
< avoidance, bounded to (yield − avoidance), self-correcting (sub-avoidance
venues get abandoned/redeemed "at some speed"). Economics: deployed borrowers
net yield − avoidance (toll self-funded from yield, never out of pocket);
undeployed net −avoidance; the deploy differential = full venue yield.

**Owner's open question + answer (circularity):** if offset payers enter
avoidance-rate discovery, the rate pegs to its own output (an offset payer's
rational payment is EXACTLY the current avoidance — paying more buys nothing)
and freezes at genesis. Resolution: split PRICE-MAKERS from PRICE-TAKERS.
Discovery stays exclusively on the redemption-exposed curator-vault set
(`CuratorRegistry.avoidanceRate()`, HP-35b as built), whose payments are
driven by an independent force (pay-to-rank competition for lender capital
under redemption pressure). Deployment-wrapper offset payments are price-taker
flows: routed to RevDist via a SEPARATE ledger that must NEVER enter
`CuratorRegistry` buckets/rate discovery. Memo wiring items: wrapper gains-only
skim leg (settled tokens, not quotes — realized withdrawal to RevDist keeps it
unfakeable vs A4); per-vault offset rate = annualized settled payments / AUM;
offset attribution to covered borrowers; thin-curator-set fallback = hold-last
+ genesis seed (HP-35 unchanged); allowlist demotes to bootstrap or deletes.

**Curator-mix follow-up (owner, same session — pending ruling):** today
borrowers do NOT interface through curator vaults (R6: CuratorVault is not
IDeployableVenue; borrowers → wrappers → venues; lenders → curator vaults).
If borrowers were routed through curator vaults, the vault-TYPE price-maker/
taker split breaks (borrower-heavy curator vaults would sit in the lowest
bucket paying exactly avoidance ⇒ re-peg). Generalization that survives both
architectures: split by CAPITAL type, not vault type — **discovery weight =
vault AUM − Σ coverage-claimed principal** (measurable today via
`venueCoverageClaimedBy` + `depositPrincipal`); offset-claiming capital is a
price-taker wherever it sits, unmarked (lender) capital is the price-maker.
Layering then becomes a product choice, not a security requirement.
**Probation option (owner):** offsets activate only after ~90d of clean
settled payments per target (asset-onboarding precedent), with a veto during
probation sourced from Disco MBRN stake (precedent: template-governance
ruling 2026-08-25 — owner + Disco MBRN vote; renounce-proof). Composable
defense-in-depth on top of the offset, not a replacement.

**ARCHITECTURE CORRECTION (owner, same session — code-verified):** the review's
"lenders → curator vaults" framing was BACKWARDS. Reality on master: lender/
tranche capital sits RAW in Transmuter junior/senior (`userTranches`) and
LtvDisco (`backingDeposits`) and is NEVER walked by the RedemptionEngine — the
walk (`RedemptionEngine.sol:220-273`) touches only `redemptionExposed` members,
which are gated to the CuratorVault factory family (`CuratorRegistry.sol:391-410`
via `isFactoryVault`). CuratorVaults are open-deposit ERC-4626 vehicles FOR
deploying into the venue layer (curator manages allocation; can draw transmuter
USDC via `drawForVault`, HP-23 tracker `Transmuter.sol:1950-1961`). The
lender-management wrappers (TrancheVault → transmuter senior via `enterVault`,
`TrancheVault.sol:338-350,568-575`; DiscoVault → LtvDisco MBRN backing,
`DiscoVault.sol:451-470`) exist ONLY on `feat/points-emissions-affiliates` —
not on master. Consequence: the price-maker and offset-claimer roles SHARE the
CuratorVault class by design ("curator vaults are FOR the deployment venues"),
so the capital-type discovery rule (weight = AUM − coverage-claimed principal)
is LOAD-BEARING, not optional, in the offset memo.

## R13 — GAP (verified 2026-09-06; owner ruling: "it's GAP")

The bond→AUM-cap curve is **not** enforced on any capital-inflow path. Verified:

- Curve: `aumCap(vault) = BASE_CAP + bondOf·DECIMAL_FRACTIONAL/bondCurveWad(ramp)`,
  `CuratorRegistry.sol:479-485` (`bondCurveWad` linear 20%→5% over the ramp, `:489-493`).
- **Deposit path has no check.** `CuratorVault._deposit`
  (`contracts/vaults/CuratorVault.sol:388-400`) pulls assets, mints, credits
  `idleLedger`, walks the supply queue, calls `_syncAum()` — no cap comparison.
  No `maxDeposit`/`maxMint` override exists in the file, so OZ ERC4626's default
  `type(uint256).max` applies unmodified.
- **AUM is self-reported and unvalidated.** `_syncAum` (`:960-965`) calls
  `registry.setAum(totalAssets())`; `CuratorRegistry.setAum` (`:533-543`) stores
  whatever the vault reports with zero comparison to `aumCap(vault)` and no
  `_checkInvariants()` call.
- **`drawForVault` has no check.** `Transmuter.sol:1950-1961` gates only on
  `_requireListedVault()` + paired-balance sufficiency (`:1943-1945`).
- **The only revert-gated use is cap REDUCTION:** `beginUnbond`
  (`CuratorRegistry.sol:437-443`, `newCap >= currentCap` reverts) and
  `completeUnbond` (`:455`, `reportedAum > u.newCap` reverts). `_checkInvariants`
  at `:862` asserts only `cap ≥ BASE_CAP` (curve sanity), never `aum ≤ cap`.
- **HP-28 says the opposite of the code:** "ALL vaults … are AUM-capped by bond ×
  multiplier, regardless of transmuter usage"
  (`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:192`). Nothing in
  `03-KNOWN-BY-DESIGN.md` rules the deposit-path absence intentional — this is a
  gap, not a documented decision.

**Owner's question answered — does the cap cap Transmuter usage? NO.** The capped
quantity is the vault's whole `totalAssets()` (idle + buffer + venue positions,
`CuratorVault.sol:373-374`), not a transmuter figure; `drawnOf` is never compared
to `aumCap` or any cap. Drawn USDC does land in `idleLedger`
(`CuratorVault.sol:806`) and so feeds `totalAssets`, so enforcing the cap on
inflow would bound draw **transitively** — usable for the permissionless-rate
question as a ceiling on vault size, not as a draw-specific gate.

**Fix on its own branch with N1 artifacts:** `maxDeposit`/`maxMint` override +
a hard require in `_deposit` against `registry.aumCap(address(this))`.
**On CS-3's critical path** — the offset memo uses AUM as the denominator of both
the ladder rung and the discovery weight (`docs/CARRY-SPINE-OFFSET-DESIGN.md` §7).

## R14 — NEW FLAG (surfaced by the R13 sweep; needs its own pass)

**Nothing bounds a listed vault's Transmuter draw.** `drawnOf`
(`Transmuter.sol:526`, written `:1959`) is never compared to any cap; there is no
global draw cap, no per-vault draw cap, no utilization bound. The only constraint
on `drawForVault` is available paired liquidity (`Transmuter.sol:1943-1945`).
`drawnOf` never decrements — profits do not reduce it (HP-23, `:1948-1949`) — and
nothing forces retirement: `retiredOf` is bounded BY `drawnOf` (`:1977-1978`) but
no path compels it. HP-28's "regardless of transmuter usage"
(`DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:192`) reads as deliberate about the cap's
scope, but says nothing about a draw bound existing elsewhere. Larger than R13;
rate it before renounce.

## R15 — CRITICAL, against ALREADY-MERGED code (opened 2026-09-06)

**`realizedRate` is an `assets ÷ shares` primitive with a self-reported,
attacker-controlled denominator.**

`realizedRate(vault)` = annualized trailing settled payments ÷ `reportedAum`
(`CuratorRegistry.sol:559-571`). `reportedAum` is whatever the vault pushed via
`setAum` (`:533-543`), which stores it with **no validation and no
`_checkInvariants()` call**; the only writer is `CuratorVault._syncAum`
(`contracts/vaults/CuratorVault.sol:960-965`) passing its own `totalAssets()`.

A near-zero denominator yields an unbounded rate. That rate sets `bucketOf`
(`:577-580`), which is the redemption ladder rung — the walk is
lowest-realized-rate-first (`RedemptionEngine.sol:217-218`). **So a vault can buy
the top of the ladder and be redeemed LAST, for free**, by under-reporting AUM.

This exact primitive has been exploited repeatedly (`docs/redteam/05`, `04`):
**dTRINITY 2026-03 inflated Aave's `liquidityIndex` 6.2-million-fold and
PERMANENTLY** via a near-zero denominator; Cream/yUSD $130M; Resupply $9.8M;
Morpho PT-reUSD $36.4M; Makina 2026-01 ($4.13M, share price 1.01 → 1.33 in one
tx using 280M USDC).

**Fix (also §3.1 of the CS-3 v2 memo): floor the denominator at
`coverageClaimedPrincipal`**, so it can never be smaller than the notional being
subsidised — structural, not a magic constant. `MIN_DENOM` as a backstop.

**Interaction with R13:** enforcing `aumCap` bounds AUM from ABOVE and does
nothing about a floor near zero. R13 and R15 are complements, not substitutes.

**Does NOT block the carry-spine merge train** — it is pre-existing on master and
not introduced by the spine. But it is on CS-3's critical path, since the offset
is computed from this quantity.

## Remaining to close this pass

1. DONE 2026-09-06: R2 ACCEPT+runbook, R4 auto-poke SHIP, R11 owed ledger — all
   owner-confirmed. R1 ratified in a dedicated memo (see below).
2. DONE: hardening branch `fix/carry-spine-recall-principal` (R3 `dc403c02` +
   R12 `bde0cc95`, suite 3698/0/3, selector PASS); R4 + R11 landing on it.
3. DONE: R10 measured (see row).
4. DONE: R13 verified = GAP (own row above). NEW: R14 opened.
5. **R1 mechanism ratified and superseded into its own memo:
   `docs/CARRY-SPINE-OFFSET-DESIGN.md` (CS-3, 2026-09-06).** The payment-offset
   survives as the ladder ORDERING, not the price: deployment vaults join the
   redemption-exposed set and inherit the merged bond+slash immune system
   (`RedemptionEngine.sol:273-288`, `CuratorRegistry.sol:670-696`), coverage
   requires a FRESH redemption pass with a rung-scaled staleness window, and the
   lapse charge is the next rung's rate, forward-only. Open param for owner
   ruling: `T_BASE`. Two review-pass claims are WITHDRAWN by that memo: (a) that
   a free-riding venue would never be reached by a redemption — the walk is
   lowest-realized-rate-first (`RedemptionEngine.sol:217-218`), so free-riders
   are tested FIRST; (b) that wrapper payments must never enter `CuratorRegistry`
   buckets — they must (the bucket IS the rung); only the discovery WEIGHT
   excludes coverage-claimed principal.
6. Merge fix branch → spine (real merge message per change-control), coverage
   gate, then spine → master per sequencing ruling. Memory file update.
