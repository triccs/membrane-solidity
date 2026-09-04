# Training as Experiment — the lever board (draft, 2026-09-04)

Owner direction: training must be an EXPERIMENT the player conducts,
with levers to pull — never "run this path 5000 times." The good news:
every lever below already exists in the engine/tutor config surface,
and every one has a MEASURED effect from the findings campaign
(neural-brain-v1.md #1-#21). The player's game is literally the
research loop that produced those findings.

Risk classes: SAFE (affects speed/quality, cannot brick),
GUARDED (real stakes, protected by the shipped probe-and-freeze /
Graduated guard), DANGEROUS (bricks brains — never player-exposed).

| Lever | What the player chooses | Measured effect | Risk |
|-------|------------------------|-----------------|------|
| Alpha (teaching intensity) | calm vs frantic | 0.1 -> DNF, 0.0125 -> optimal (finding #5); 12.5k churns where 6.25k converges at Q8.8 (#12) | SAFE (bad = slow/churny, recoverable by re-imprint) |
| Exploration schedule | bold vs cautious eps arc | eps-90 restart on a converged brain = instant destruction (#19); floor-15 is the shipped arc | GUARDED (only live pre-graduation) |
| Probe cadence | how often to check for graduation | [10,8,6,4] is what the tutor SELLS today; late probes miss the wander-through (#7) | SAFE |
| Re-imprint timing | when to give up on an imprint | rung speed near-perfectly predicts success (#12) — a READABLE signal; quick rungs = keep, slow = re-imprint | SAFE (the skill-expression lever) |
| Curriculum composition | which rung families, what order | breadth vs depth measured (#17: P=3/6/12); shortcut arcs fail (#20); coverage buys generality (#16) | GUARDED (arc is one-way; bad curricula waste races, guards prevent bricking) |
| Training pool breadth | few tracks deep vs many shallow | P=6 + strict gate made the star; P=12 spread thin (#17) | SAFE |
| Gate strictness | sentinels vs all-pool | all-pool gate produced the tabular-band star (#17) | SAFE |
| Senses on/off | nnExtInputs per arc | Tier A costs convergence UNLESS the track needs it (Tier A measurement) — matching senses to world is a real decision | SAFE |
| Mutation dial | 0-30 per bud | inheritance ~lossless across the range (#20); higher = more sibling spread | SAFE |
| Which buds to keep | read probe results, pick 9 | siblings genuinely differ at mut 15-30 | SAFE |
| Ghost timing | when to attempt | free, eval-only, unlimited (#17 probes never mutate) | SAFE |
| Post-graduation training | — | destroys, all 7 regimes (#19) | DANGEROUS — hard-blocked (PetGraduated guard ships) |

Design principles that fall out:

1. **The skill is READING YOUR PET, not grinding.** The load-bearing
   signals are visible and cheap: rung speed (predicts the imprint),
   probe scores (predict the Ghost), sibling spread (predicts which bud
   to keep). UI job: surface these as first-class readouts.
2. **Bad experiments cost time, never the pet.** Re-imprint and
   delete-and-rebirth are always available; the only irreversible act
   (post-graduation training) is hard-blocked by the shipped guard.
   Stakes come from race budgets spent, not from destruction.
3. **The curriculum lever is the deep one** — and its danger is already
   fenced: rung advancement is probe-gated (can't out-level skill),
   arcs are one-way (can't retrain), so curriculum choices express as
   speed and final quality, exactly the safe kind of consequence.
4. **The inverted-Ghost mode is this table, weaponized**: posting a
   Ghost and competing on curriculum design makes the GUARDED levers
   the whole meta (see evolution-tree.md).

Open: which levers the tutor SELLS vs which are free (economy pass);
lever presets ("teaching styles") as starter UX before full manual
control.
