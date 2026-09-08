# Economy Inputs for NN Brains — design memo (2026-09-03)

**This is a memo only.** No implementation exists; per the staging plan
(research/neural-brain-spike.md), Tier D economy inputs await a protocol-owner
ruling on the open questions below before any handler is written.

## Proposal

Give NN brains one venue-level economic sense: a **stake bucket** — how much
CDT is at risk in this race — as a new observation input, so brains can learn
risk-sensitive racecraft (conservative lines when the purse is rich,
aggressive contention in freerolls).

### Wiring sketch (no storage changes)

```
PocketGP venue code                    QRaceEngine                 QBrainLib
──────────────────                     ───────────                 ─────────
entry/purse/wager stake ──bucket──►  RaceCfg.stakeBucket ──►  encoder columns
   (log-scale, 0-7;                  (uint8, new field,       (input layout v3:
    0 = training/free)                venue-level — same       +8 one-hot cols,
                                      value for every car)     APPENDED after the
                                                               reserved world
                                                               channels, which
                                                               stay realm-owned)
```

- **NN-only sense.** Tabular brains cannot afford it (an 8-way input would
  multiply the 2401-state space); this would be the first NN-exclusive sense
  and a deliberate product differentiator for NN brains.
- **Layout discipline:** cols 28..35 remain the realms' world channels
  (research/neural-brain-spike.md staging); stake columns append as 36..43
  under an input-layout version bump (brains carry their layout version;
  older brains zero-fill).

## Fairness analysis

- **No information asymmetry:** the bucket is venue state, identical for all
  cars in the race, and public before commit. The Ghost commit-reveal and
  `brainCommitted` weight freeze are unaffected — weights are frozen, inputs
  are public.
- **No capital-loss surface:** the field influences behavior, not payouts;
  purse/entry/burn accounting stays untouched in PocketGP.

## Risks / open questions for the owner ruling

1. **Should play style depend on stakes at all?** A brain that sandbags
   freerolls and sweats money races is emergent strategy to some players and
   a rigged-feeling meta to others. This is a game-design call, not an
   engineering one.
2. **Learnability requires stake variation in training.** Venues have fixed
   stakes, so a brain trained at one venue never sees the input vary — the
   column would train to dead weight. Either the trainer randomizes the
   bucket during training races (cheap, but trains on counterfactual stakes)
   or the sense only differentiates brains that train across venues.
3. **Bucket scale:** log-scale 0-7 proposed (0 = free, 7 = max wager cap);
   exact breakpoints need the live CDT stake distribution once venues run.

## Verdict

**Owner ruling 2026-09-03: DEFERRED** — explicitly because the NNs
themselves are not yet optimized; economy senses wait until the NN-first
direction (see research/neural-brain-v1.md, post-ship rulings) has proven
out. Revisit alongside the capability-gap milestone, with live venue stake
distributions for the bucket scale.
