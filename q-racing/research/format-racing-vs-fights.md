# Format memo: is racing the right game for on-chain Q-brains, or fights?

2026-08-29. Owner question: "look into if racing is even the correct format
for onchain brains, maybe we do fights instead." Grounded in this week's
measurements (`line-spread-tracks.md`, `scuffle-and-state-expansion.md`,
`photo-finish-live.md`).

## Verdict

**Keep racing as the primary format; let fights live INSIDE it (they already
do), and if a standalone fight product is wanted, build it as a cheap side
mode on the existing RPS brain — not as a replacement engine.** The evidence
that pushed toward "fights" (single-start races felt like scuffles, healthy-
vs-healthy was a coin flip) is measured and now measurably fixed at the
track-design and observation layers, without changing format.

## Why racing wins on the evidence

1. **Skill amortization.** A race is ~20 sequential decisions; a fight
   concentrates outcome into a few contested interactions. Measured: racing
   skill-tracking reached 76% (multi-line tracks), 87.7% (opponent-sense
   sparring), and 97% in the contact-learning pair — because many decisions
   per race let small per-decision edges compound. The engine's own fight
   primitive shows the opposite pole: a single RPS throw is 1/3-ish each; it
   only becomes skill through repetition. A fight format would have to
   rebuild racing's amortization (multi-round, positional) to match numbers
   racing already posts.
2. **The coin-flip problem was the track, not the format.** All converged
   brains found the one line because the observation is local texture and
   shaping follows BFS (`line-spread-tracks.md` §mechanism). Texture-distinct
   near-equal lines fixed it with zero engine changes and zero dud cost.
   Abandoning the format to escape a solved problem buys nothing.
3. **Fights already exist in-engine and are now learnable.** Collisions
   resolve through a per-car RPS bandit with its own Q-table, W/L record,
   and UI view (`rpsQ`, `getRpsBrain`). With D12 opponent sense + sparring,
   brains *choose* their relationship to combat: 2 of 3 measured pairs
   learned avoidance, 1 learned to seek contact and won 47/48 races after
   losing the start. That is a fight/flight metagame emerging inside racing —
   richer than either pure format, and it is per-brain personality that
   breeding (`breedBrains`) can propagate.
4. **Economy templates are racing-shaped.** The entire PFL research base —
   wagers, parimutuel spectator betting, entry-burn tournaments, claiming
   races, stimmies — maps onto races with a start, a finish, and a field
   (`photo-finish-live.md` §c). A fight format re-opens every one of those
   design questions (what does a spectator bet on mid-fight? what is "par"
   for certification?) with no proven template and no new revenue surface.
5. **Legibility and replay.** A race replay is a line on a map (pbp bytes
   already power this); "why did I lose" is visible. Fight outcomes hinge on
   hidden Q-rows at contested states — harder to read, harder to trust with
   money on it. Determinism + inspectable brains is our anti-tanking
   differentiator (photo-finish steal-list #15); racing keeps it legible.

## What a fight format WOULD offer, honestly

- Direct drama and simpler tracks (no maze authoring pipeline). But maze
  authoring is now a solved design rule, and MazeGen can be upgraded with
  texture striping (open item in `line-spread-tracks.md` rec-3).
- No start-geometry fairness questions. But D10 shuffle + equidistant starts
  + sparring already addressed the measured unfairness.
- A fresh metagame. But the contact/avoidance split IS a fresh metagame, and
  it shipped this week inside racing.

## Recommended fight surfaces (cheap, additive, reuse everything)

1. **Duel Pit (RPS best-of-N exhibition):** wager mode where two pets' RPS
   brains fight directly — best-of-9 throws via `rpsThrow`/`rpsLearn`, staked
   through the existing Wagers rails and commit-reveal seed hardening. Zero
   new engine; makes the hidden combat stat a first-class spectacle, and
   RPS records become scoutable form.
2. **Rivalry series, not an open contact league** (revised same day after
   the generalization arms in `scuffle-and-state-expansion.md` §3b: sparring
   skill does NOT transfer to unseen opponents — 53.9%/59.3% vs the 65.7%
   sense-off baseline). Sense-on racing works only between brains with a
   mutual training history, so sell exactly that: grudge/wager rematch
   series and pack-internal contests where both brains carry their book on
   each other (measured 87.7%). Open matchmaking keeps sense off.
3. **If a true arena battler is ever wanted**, spec it as a new observation
   alphabet on the same Q-machinery (4-dir flags + opponent + HP bucket),
   not a new contract stack — the D12 pattern (backward-compatible nibble
   alphabet growth) is the template. Gate: only pursue if the Duel Pit shows
   real demand for fight-shaped wagers.

## Open questions

- ~~Cross-pair sparring generalization~~ CLOSED same day: it fails (see
  `scuffle-and-state-expansion.md` §3b); rec 2 above already reflects it.
- Does the contact/avoidance split persist in 4-car fields (collision
  livelock dynamics under sense-on are unmeasured)?
- Duel Pit economics: RPS is learnable but shallow (4 states x 3 throws);
  does best-of-N hold interest at stake sizes that matter, or does it need
  the positional layer?
