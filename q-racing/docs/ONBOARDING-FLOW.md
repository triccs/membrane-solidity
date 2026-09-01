# Maze Runner — Demo, Story & Tutorial Flow

Spec for the first-session experience across both builds (`/ui/` on-chain, `/demo/` standalone).
Companion to the in-code `STORY` and `TUT` objects in `ui/app.js`. Governed by the veteran-UX
rule: **text decays on competence** — every beat below appears once, advances on real actions,
and never returns after completion or skip.

---

## 1. Story

One fiction, five beats, delivered diegetically (moodlines, modals in flow, one-liners) —
never as a lore wall.

| # | Beat | Where it lands |
|---|------|----------------|
| S1 | **The hatch.** Feral little race-cars hatch from stray eggs of code, somewhere in the machine. They cannot drive. At all. | Intro panel 1 / hatch modal |
| S2 | **The handler (you).** You never steer. You feed, train, and tune. A tiny on-chain Q-brain does the driving — every training run literally rewires it. | Intro panel 2 / hatch modal |
| S3 | **The League.** Five circuits — ROOKIE to LEGEND — run by rival crews. Winners eat BYTES. | First LEAGUE visit (tutorial step T4) |
| S4 | **The Ghost.** An old pack of four brains that never stopped evolving. It absorbs whatever beats it. The end-game boss. | Signpost card (T6) + first ARENA visit one-liner |
| S5 | **The Bloodline.** Great runners retire to breed. Instinct passes down. Your story is a lineage, not one pet. | First PARLOR visit one-liner |

**Voice rules**
- The pet's moodline is the primary story vehicle. During the tutorial it comments on progress
  ("I bonked 14 walls. I am proud of every one.").
- The Ghost gets exactly one ominous line, in ARENA: "It remembers every runner that beat it."
- No paragraph over 2 sentences. No text a veteran will see twice.

---

## 2. Tutorial (`TUT` state machine)

Persisted in `localStorage['pgp-tut']` (`{ step, done }`). Event-driven: steps advance on the
**real action**, not on a Next button (intro panels are the only click-through). A "Skip tour"
link sits on every coach mark; skip or finish sets `done` and the layer never mounts again.

Coach marks are spotlight tooltips: dim overlay with a box-shadow cutout around the anchor
element, short text, optional arrow. Non-relevant tabs are **dimmed, never locked** — clicking a
dimmed tab silently ends the on-rails tour (veteran rule: no hard gates).

| Step | Anchor | Content | Advances on |
|------|--------|---------|-------------|
| T0 intro | modal | S1 + S2 as 2 short panels, then name-and-hatch (existing hatch modal absorbs this on-chain; demo adds a **"Watch a race first"** fast path — see §3) | hatch tx / demo hatch |
| T1 meet | pet card | 3 sequential marks: moodline → FULLNESS bar → MAZE IQ + CONFID bars ("dips are learning, not damage"). Pet moodline reacts to each. | click-through ×3 |
| T2 feed | Feed btn | "Hungry runners drive with shaky paws. Feed it." | successful `feed` |
| T3 train | Train btn | "Training rewires the brain — run one session on ROOKIE." During the replay, one callout on the policy overlay: "Green arrows = what it just learned." After: toast `Maze IQ +N`. | training race completes |
| T4 race | LEAGUE ROOKIE card | S3 beat + "Enter your first race." Post-race branch: **win** → "BYTES earned — winners eat." **lose** → "Rivals trained longer. Train more, or race again — losing costs nothing but pride." | league race settles |
| T5 spend | GARAGE tab | "Spend your BYTES — a snack tier or a paint job." | any purchase (or skip link) |
| T6 signpost | modal | Goals board: ⭑ Reach STREET · ⭑ Beat the DAILY maze · ⭑ Peek at the GHOST in ARENA. Sets `done`. | click-through |

**First-visit one-liners** (post-tutorial, each fires once, stored as flags in `pgp-tut`):
PARLOR → S5 bloodline line · ARENA → S4 ghost line · BUILD → "Fairness gate is red until the
maze is provably fair. Fun levers are amber — they never block."

---

## 3. Demo flow (`/demo/`)

The demo build is the shareable, no-wallet, stranger-test surface.

1. **15-second payoff before commitment.** Intro panel 1 offers **"Watch a race first"** — an
   instant rival-vs-rival exhibition on ROOKIE using the shipped `demo/rivals.js` brains,
   rendered in the TRACK grandstand. Skippable mid-replay to the hatch step.
2. **Hatch is free** in demo. The fee beat reads: "Free here. On-chain it costs 3 CDT — a spam
   deterrent, paid to Membrane's revenue distributor, not the game."
3. **Same tutorial** (T0–T6) as the chain build — one code path, `window.NET_LABEL` only swaps
   the fee copy and the demo pill.
4. **Exit CTA** on the T6 signpost card (demo only): "Play it on-chain → `./run.sh`."

---

## 4. Implementation notes

- All UI changes in `ui/index.html` + `ui/app.js` only; `demo/index.html` is **generated** —
  rebuild with `python3 scripts/build-demo-html.py`, then run
  `python3 scripts/check-demo-parity.py`.
- Story copy lives in one `const STORY = {...}`; tutorial engine is one small `TUT` module
  (~120 lines): `tutShow(anchor, html, opts)`, `tutEvent(name, data)`, spotlight overlay.
- Hook points already in `ui/app.js`: `feedPet()` success → `tutEvent('feed')`; training race
  completion → `tutEvent('trained')`; league race settle → `tutEvent('raced', {won})`;
  `buyUpgrade`/`buyPaint` → `tutEvent('spent')`; `switchTab()` → first-visit one-liners.
- Zero console errors; no regressions to existing flows when `pgp-tut.done` is set.
