# World 4 — Jumping (design draft, 2026-09-05)

The second new-verb world. Substrate: S2.1 (hurdle tile 0xE0, jump
crosses hurdles only, jump-aware BFS/progress edges, legality mask —
building now). Every choice applies a measured law or an owner ruling.

## The skill

JUMP (action 8): cross the hurdle directly ahead (2-cell hop along
heading; walls stay absolute — owner ruling 2026-09-05). The skill is
WHEN AND WHERE to jump: lining up heading with a hurdle (facing is
part of the verb — jump is heading-relative and only legal when the
intermediate cell is a hurdle), and choosing hurdle shortcuts vs open
detours. Legality masking makes discovery tractable: jump is only
offered when it can do something, so exploration concentrates and the
mask itself signals "a hurdle is ahead".

## Track families

- **H1 "hurdle gates"** (jump-ADVANTAGED): ladder idiom, hurdles
  gating the fast side's mouth (the crate-gate mirror). A detour
  always exists — tabular/kind-2 pets can still race. Early rungs +
  mixed-venue content.
- **H2 "hurdle rows"** (jump-advantaged): full-width CRATE rows were
  the pre-S2.1 stand-in; post-S2.1 these become hurdle rows with ONE
  open lane — jumpers hop straight, others weave. Mid rungs.
- **H3 "hop gauntlets"** (jump-REQUIRED): full hurdle rows, no
  detour — only a jumping brain finishes. VALIDATES only under the
  S2.1 jump-aware BFS. The world's signature content and its Trial
  family. Capability-gated at venues (movement-only pets cannot
  finish by construction).

## Curriculum (per the laws)

- R0: single hurdle, heading-aligned, point blank (discover the verb;
  legality mask means the option only appears at the hurdle).
- R1: hurdle gates (H1) — jump-vs-detour choice.
- R2: hurdle rows (H2) — repeated hops under momentum.
- R3: hop-gauntlet pool (H3 x4, keccak-varied, LAW-2-funded).
- Gates: H3 rungs can use plain all-finish gates (LAW 3 does NOT
  demand quality gates here — the blind strategy CANNOT pass a
  jump-required track at all; finishing IS the discrimination).
  H1/H2 rungs are time-scored (a detour-everything pet finishes but
  slower).
- Trial: fresh H3 draw, never trained; bar via the #21/#32 protocol
  (fixed-seed calibration, then 40-attempt grind hardening).
- Probe cadence 40-80 (the thrice-confirmed wander lesson).
- W4 raising mask: 0x100 (jump column only), on promoted kind-3 buds
  (post-#34: with legality masking, plain-track behavior is the
  frozen movement policy by construction).

## Why W4 may be the EASIEST world to learn

The jump credit assignment is the cleanest yet: the action is only
offered at hurdles (legality mask), the reward gradient beyond a
hurdle exists (jump-aware progress map), and a single frozen-feature
column learns "offered jump + progress beyond -> take it". Prediction:
near-certain arising, better than fire (whose cone/positioning
interplay is subtler). If measured true, W4 is the gentle introduction
to new-verb worlds and SHOOTING (W3) is the deeper one — consider
ordering the campaign W4 before W3 despite the numbering.

## Open

- S2.1 lands -> rerun JumpSim (hurdle harness pre-adapted to 0xE0).
- Hop-gauntlet par/Trial calibration once content exists.
- Whether H3 venues need a capability gate flag at the venue layer or
  simply rely on "movement pets DNF" economically (they'd lose entry
  fees — gate probably kinder).

## 2026-10-02 update: shipped as World 3 "Jumping", v2 hurdle families

The shipped hurdle world is **W3**. Its content now comes from
`FlowTracks` kinds `hrun` / `hjunc` / `hjog` / `htrial2`. Every hurdle row
spans the route, so there is no detour.
- **Lessons:** R0 + `hjunc` 0 + `hjog` 1.
- **Trial:** 16 `htrial2` draws (1,053 layouts).
- **Held-out results:** certification 68 / 75 / 59% per line (learner-level
  JUMP head, §6.2); untrained, blank and Genesis controls 0.

See research/campaign-trials.md §17.
