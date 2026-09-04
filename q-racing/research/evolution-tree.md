# The Evolution Tree — branching lineages (draft, 2026-09-04)

Owner ruling: two-parent breeding per skill is an exponential capital
grind (2 full pets per skill, no skill, no fun). Replace progression
breeding with EVOLUTIONARY BRANCHING: your pet, when it encounters a
new world, branches — pops out new versions of itself that can learn
the new world's skills. Branch as many times as you want; storage-limit
the SAVED branches (e.g. keep 3 per world). All within the campaign;
the open/permissionless version comes after.

## Mechanics (all shipped or measured)

- **Branch = asexual bud**: `breedBrains(parent, parent, child, seed,
  mutatePct, 100)` — self-cross with mutation. One pet suffices; the
  parent is untouched (frozen adult). No second-parent grind.
- **Stake-in-world flow**: staking a certified pet in a world mints N
  branch newborns (distinct seeds); the player raises them through
  that world's curriculum (its own rung ladder + daily + Ghost,
  movement-curriculum.md pattern). Branches that beat the world's
  Ghost become certified adults of that world — and can themselves be
  staked in further worlds. The lineage is a TREE, one skill-world per
  edge.
- **Why raising a branch works while retraining never does** (finding
  #19): a branch is a NEW pet starting a fresh youth arc — full TD from
  rookie is its youth, not post-convergence retraining. Inherited
  weights act as favorable init: branch newborns graduate 3-10x faster
  (160-1120 races vs 1500-3000 fresh). The parent's generalization is
  not "carried through training" (impossible, the plasticity law) —
  it is re-expressed as learning SPEED and re-earned at the new
  world's Ghost.
- **Storage limits**: player elects up to K (proposed 3) saved branches
  per world; unsaved branches are discarded (their races still
  happened; only weights are pruned). On-chain cost per NN brain is 78
  words — 3/world is cheap and forces a real choice.
- **Gate experiments MEASURED 2026-09-04 (finding #20)**: (a) frozen
  self-branch inheritance ~LOSSLESS — 28/28 in the parent's strong band
  across mutatePct 0/15/30 (vs 2-parent 4/12); (b) raise speed flows
  from the PARENT'S GENERALITY: branch-of-certified-star 480 races vs
  fresh 1520, but gen3 branch-of-conqueror 1760 (no advantage) —
  **evolution flows through Ghosts**: branch from Ghost-certified nodes
  only; world-conquerors are leaves. Shortcut arcs (no mid rungs) fail
  even good blood — every world carries its full rung ladder.

## Campaign shape

World 1 (movement) -> stake -> World 2 branches (e.g. shooting, P3
action columns; nnHeadOnly is the substrate lever for new action heads)
-> stake -> World 3... Each world: rung ladder + escalating daily +
Ghost boss. The campaign tree IS the player's collection: every saved
branch is a world-specialist adult.

## After the campaign: the open environment (v2, not now)

- **What is a World?** The evolution gate needs a registrable identity.
  Proposal: a World = Workshop-published bundle of (track family
  generator params or track set, extension-plane/appearance data, a
  curriculum manifest of rung probes, a Ghost spec). Registration gives
  it a worldId; staking a pet against a worldId is the branch trigger.
  Permissionless creation rides the existing Workshop publish gates.
- Competitions: more pets per instance, same engine — 8-pet races
  (fields exist), 8-pet deathmatch (P3 ladder), co-op modes scored by
  world-state (e.g. team farming via mutable extension-plane tiles —
  P2 contact-interaction generalized; team with most crops wins).
  These are world TYPES in the manifest, not new engine planes.

## Open questions

1. mutatePct for branching: 15 measured well 2-parent; sweep 0/15/30
   for self-branch (0 = pure clone likely wrong for divergence — the
   point of a branch is variation).
2. K saved branches per world: 3 proposed; validate against realistic
   storage/gas budgets at Workshop scale.
3. Does branch-of-branch (generation 3+) preserve the learning-speed
   advantage, or does it decay down the tree? Needs a depth-3 run.
4. World-2 skills with new ACTIONS (shooting): raise branches with
   nnHeadOnly on the new columns, or full TD as fresh youth? Decide
   when P3 lands.
