# NN breeding: are foals of Genesis starters viable roots? (2026-10-03)

Audit item 7 (research/design-vs-implementation.md): `Breeding.breed` always
made a kind-0 (tabular) foal, so two NN parents reverted with "brain kind
mismatch". Every Genesis starter is an NN, so breeding was unusable on the
product path. The audit-fixes lane makes the foal take the parents' kind
(`Breeding.KindMismatch` when the two parents' kinds differ; for an NN kind
`setBrainKind(foal, kind, seed)` then the unchanged
`breedBrains(stud, dam, foal, seed, 15, 40)`). This memo measures what that
foal is worth on the real product path.

Status tags: MEASURED, READ FROM CODE, ASSUMED.

## 0. Pre-registration (written BEFORE any measurement run)

### 0.1 Facts read from code that shape the design
- `BrainStore.breedBrains` NN branch (READ FROM CODE): the movement network
  is crossed UNIT-GRANULAR (`QBrainLib.breed`: whole hidden neurons / input
  columns from either parent by a seeded coin, then `mutatePct` = 15%
  mutation); `inheritPct` (40, the young-brain discount) has NO weight-space
  analogue and is ignored for the movement network. The DUEL brains are
  inherited row by row with the 40% keep (`_inheritDuel`).
- So a same-line foal (two starters of one founder, each a 15%-mutated bud of
  it) is close to the founder, while a CROSS-line foal mixes hidden units of
  two independently trained networks. Hidden units are not aligned across
  independently trained networks (permutation symmetry), so a cross-line
  foal may be a damaged brain.
- The product path for a foal is the starter's: a PetNFT pet ->
  `WorldCampaign.budFromPet(W1)` (mutate 15, inherit 100) -> the gated W1
  curriculum (train 16 / probe, cap 800 per rung, 8 lives, Trial locked until
  every rung graduates, <= 5 Trials). A foal is NOT born graduated
  (`PocketGP.initBredPet` sets `graduated` only for Genesis starters), so it
  may also train in PocketGP on the cooled schedule; that is not the campaign
  path and is not measured here.

### 0.2 Arms (NN kind 2, all three Genesis lines)
Population seed `s`; every brain is built with the on-chain ops (twin =
`demo/engine.js` ENGINE.chain, the DemoParity-pinned engine; harness =
scratch `w26/lib.js`, line-identical to on-chain CampaignPathSim).
- **STARTER(L)** (reference): the Genesis starter of line L — the shipped
  product path (campaign-trials.md §11: 99.4 / 100 / 97.2% on 0-179).
- **FOAL-SAME(L)**: stud = starter(L, s), dam = starter(L, s + 10000) (two
  players' starters of one line), foal = the Breeding op with breed seed
  keccak("NNB.breed", L, L, s).
- **FOAL-CROSS(A x B)** for (ladder x ring), (ladder x balanced),
  (ring x balanced): stud = starter(A, s), dam = starter(B, s + 10000).
- **BLANK** (control): a fresh kind-2 NN (`setBrainKind(id, 2, seed)`,
  random init) as the W1 root — does an inherited brain beat a random one?
- **UNTRAINED** (control, every arm's root): the root brain budded into W1
  and taking the W1 Trial with the lock OFF, no training (8 attempts,
  `trial(force)`), i.e. "born ready".
- Single-rung memorizer and off-world arms do not apply: this is a ROOT
  quality question; a foal-rooted bud meets the unchanged W1 gate, whose
  memorizer / off-world numbers are campaign-trials.md §10-§11 (declared).

Each root runs the exact documented player protocol on W1 (`worldRun`, 8
lives, cap 800, <= 5 Trials). Lives re-bud the SAME root pet (rebirth), as
on chain.

### 0.3 Seeds
- CALIBRATION: s = 800-819 per arm (20). Used only to check the harness
  (STARTER must land within 10 pp of §11's 97-100%) and freeze the analysis
  script. No parameter is chosen: the breeding constants are the shipped
  ones (MUTATE_PCT 15, INHERIT_PCT 40) and the W1 protocol is the shipped one.
- HELD-OUT: s = 900-959 per arm (60), never used by any study.

### 0.4 Pass / fail (held-out)
- **H1 viability (primary):** FOAL-SAME certifies W1 >= 90% on every line.
  PASS => a same-line NN foal is a viable campaign root.
- **H2 cross-line:** every FOAL-CROSS pair certifies >= 90%. Below 90% on any
  pair => OWNER FLAG (the chain cannot tell lines apart: the rule is kind
  match only) and a UI warning on cross-line breeding; below 50% => recommend
  an owner decision on cross-line breeding.
- **H3 inheritance carries value:** pooled FOAL-SAME median training races
  (certified buds) <= 0.75 x BLANK's, OR FOAL-SAME certification >= BLANK
  certification + 20 pp. Neither => OWNER FLAG ("a foal is no better than a
  random brain as a W1 root").
- **C1 controls (reported, no bar):** BLANK certification; UNTRAINED Trial
  pass rate per arm (prediction: <= 20% for every arm — W1 Trial draws are
  unseen flow layouts, and starters are not W1-certified brains).

Predictions: H1 PASS (FOAL-SAME ~ STARTER within 5 pp); H2 FAIL on at least
one pair (cross-line mixing damages the network; the curriculum may still
recover some); H3 PASS on races (an inherited driver graduates rungs faster
than a random network).

### 0.5 On-chain confirmation
- Default suite (test/Breeding.t.sol NN cases): `Breeding.breed` on the real
  stack (StackHarness = DeployStack + the RegisterStarters ceremony) crosses
  two NN Genesis starter pets into a kind-2 foal, charges 2 USDC, retires
  both parents, refuses mixed kinds (`KindMismatch`, no fee), and the foal's
  weight words equal the twin's breedBrains for the same parents and seed
  (pinned through `vm.setBlockhash`).
- Sims profile (test/CampaignPathSim.t.sol, `PS_ROOT` = 1 same-line foal / 2
  cross-line foal): the foal-rooted W1 path on the deployed WorldCampaign for
  3 lines x 2 held-out seeds, diffed line for line against the twin's log.

## 1. Results (twin; the on-chain confirmation is §2)

Harness: scratch `af/breed_study.js` on `w26/lib.js` (W1 = TURNS, J3, GOO, the
shipped gate) with `QROOT` = this lane's tree; summaries `af/bs_sum.py`,
`af/bs_boot.py`. Every root is NN kind 2.

### 1.1 Calibration (s = 800-819, 20 per arm)

| arm | certified | median races (certified) | untrained Trial pass |
|---|---|---|---|
| STARTER ladder / ring / balanced | 20 / 20 / 19 | 616 / 280 / 1,120 | 0 / 480 |
| FOAL-SAME ladder / ring / balanced | 20 / 20 / 19 | 424 / 240 / 1,136 | 0 / 480 |
| FOAL-CROSS ladder x ring / ladder x bal / ring x bal | 20 / 20 / 20 | 480 / 784 / 712 | 4 / 480 |
| BLANK | 20 / 20 | 816 | 0 / 160 |

Harness check PASSED: STARTER pooled 59/60 (98.3%), within 10 pp of
campaign-trials.md §11's 97-100%. On calibration H1-H3 all read PASS
(FOAL-SAME median 432 vs BLANK 816).

### 1.2 Held-out (s = 900-959, 60 per arm): the reported numbers

| arm | certified | cert % | median races (certified) | p90 | untrained Trial pass |
|---|---|---|---|---|---|
| STARTER ladder | 58/60 | 96.7 | 640 | 1,840 | 0/480 |
| STARTER ring | 60/60 | 100.0 | 272 | 512 | 0/480 |
| STARTER balanced | 58/60 | 96.7 | 1,296 | 2,464 | 0/480 |
| FOAL-SAME ladder | 60/60 | 100.0 | 672 | 1,392 | 0/480 |
| FOAL-SAME ring | 59/60 | 98.3 | 288 | 400 | 0/480 |
| FOAL-SAME balanced | 58/60 | 96.7 | 1,272 | 3,136 | 0/480 |
| FOAL-CROSS ladder x ring | 59/60 | 98.3 | 400 | 1,632 | 0/480 |
| FOAL-CROSS ladder x balanced | 60/60 | 100.0 | 760 | 2,128 | 0/480 |
| FOAL-CROSS ring x balanced | 59/60 | 98.3 | 608 | 1,840 | 0/480 |
| BLANK | 58/60 | 96.7 | 472 | 1,744 | 0/480 |

Pooled medians, with a 2,000-resample bootstrap 95% interval of the median:
STARTER 600 [464, 744] (176/180 certified); FOAL-SAME 592 [464, 704]
(177/180); FOAL-CROSS 584 [512, 696] (178/180); BLANK 472 [368, 672] (58/60).

### 1.3 Verdicts (the pre-registered rules of §0.4)

- **H1 viability: PASS.** Same-line foals certify W1 at 100 / 98.3 / 96.7%
  per line (bar 90%), the same as the starters they came from.
- **H2 cross-line: PASS.** 98.3 / 100 / 98.3% per pair. The predicted damage
  from mixing hidden units of independently trained networks does not show
  on the W1 path: the curriculum retrains it away. The prediction is refuted.
- **H3 inheritance carries value: FAIL.** FOAL-SAME's pooled median (592) is
  not <= 0.75 x BLANK's (472), and its certification (98.3%) is not BLANK
  + 20 pp (96.7%). OWNER FLAG (pre-registered): a foal is no better than a
  random brain as a W1 root. Calibration (n = 20 BLANK) read the opposite
  (432 vs 816). The held-out intervals overlap, so the honest reading is NO
  MEASURABLE training-cost difference either way.
- **C1 controls:** BLANK certifies 96.7%. No root of any arm passes the W1
  Trial untrained (0 of 4,800 attempts on held-out; 4 of 1,600 on
  calibration, all cross-line).

Not pre-registered, reported because it bears on H3: the STARTER arm has the
same property (pooled median 600 vs BLANK 472, overlapping intervals). On the
gated W1 curriculum an NN root's inherited weights buy neither certification
nor fewer training races. W1 teaches its skill from scratch.

## 2. On-chain confirmation (§0.5)

- **Foal-rooted W1 path on the deployed WorldCampaign** (test/CampaignPathSim.t.sol,
  sims profile, `PS_ROOT` 1 / 2, held-out seeds 900-901): same-line foals of
  all three lines and the three cross-line pairs, 12 buds. **12/12 certify
  on chain**, and the chain log equals the twin log line for line: same-line
  269/269, ladder x ring 167/167, ladder x balanced 119/119, ring x balanced
  192/192 (747/747 PROBE / LIFE / TRIAL lines; scratch `af/diff_chain.py`).
  Gas: probe max 22.77M, Trial max 21.64M (under the 24M per-call budget).
- **The real Breeding contract** (test/BreedingNN.t.sol, default suite, on the
  StackHarness = DeployStack + the RegisterStarters ceremony): two NN Genesis
  starters (minted through Genesis, 3 USDC each) breed through
  `Breeding.breed` into a kind-2 foal whose weight words equal the twin's
  (`scripts/nn-foal-fixture.js`, ladder x ladder and ladder x ring, the
  breed seed pinned with `vm.setBlockhash`); the 2 USDC fee lands in the
  Treasury; both parents retire (health grade 4); a tabular x NN pair
  reverts `KindMismatch` with no fee, no retirement and no mint; tabular
  parents still make a tabular foal; the NN stud market pays the stud fee;
  the foal buds into a campaign world and trains.

## 3. Owner flags

1. **H3: inheritance buys nothing on W1.** A foal (and, not pre-registered,
   a starter) is no cheaper to raise through the gated W1 curriculum than a
   random NN brain (§1.3). Breeding has value only if later worlds or other
   venues reward inherited weights; that is unmeasured. Consider what the
   2 USDC breed fee (and the 3 USDC starter) is selling.
2. **Cross-line breeding is allowed** (the chain cannot tell lines apart; the
   rule is kind match only) and measured harmless on W1 (H2 PASS).
3. **Kinds must match exactly.** kind 2 x kind 3 (or tabular x NN) is
   refused. PetNFT pets are kind 0 or 2 today (promotion to kind 3 happens
   only in campaign buds), so this is moot until a kind-3 pet exists.
4. **NN foals are not born graduated** (only Genesis starters are), so a
   foal can train in PocketGP on the cooled schedule. Every post-
   certification TD regime measured destroyed a CERTIFIED brain's transfer
   (finding #18/#19); a foal is not certified, so this is not the same
   risk, but it is unmeasured.

## 4. Declared deviations

1. No single-rung memorizer or off-world arms (declared in §0.2): the study
   asks how good a ROOT is; every foal-rooted bud meets the unchanged W1
   gate, whose memorizer / off-world numbers are campaign-trials.md §10-§11.
2. Starters in the twin and in CampaignPathSim use the PathSim genesis seed
   (keccak("PathSim.genesis", line, s)), as every earlier campaign study
   does, not Genesis.mintStarter's (keccak("Genesis.starter", player, id,
   line)). The real Genesis + Breeding seeds are covered by
   test/BreedingNN.t.sol's twin pins.
3. The on-chain path sim builds the foal with the engine ops Breeding.breed
   runs (setBrainKind + breedBrains(stud, dam, foal, seed, 15, 40)) rather
   than through the Breeding contract (CampaignPathSim deploys no PocketGP);
   the contract path is pinned to the same twin in test/BreedingNN.t.sol.
4. H3's calibration and held-out reads disagree (PASS on 20 BLANK seeds,
   FAIL on 60); the held-out read is the pre-registered verdict.
