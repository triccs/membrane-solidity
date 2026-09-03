# NN Sensor ABI v1 (input layout) — 2026-09-03

The contract between a brain and any world that runs it. A brain is portable
to every venue/realm that (a) feeds these columns and (b) reads weights via
`getNNBrain`. Kernels are column-modular (QBrainLib): the encoder activates a
subset of columns per observation; inactive columns contribute nothing.
**This layout is sized for the full staging up front** — columns for senses
that ship later are reserved now, because unused zero-weight columns are
free while retrofitting width onto trained brains is a migration.

## Column map (N_IN = 72)

| cols   | group             | meaning                                              | active when |
|--------|-------------------|------------------------------------------------------|-------------|
| 0-27   | canonical flags   | dir*7 + flag; dirs U D L R; flags Wall0 Sticky1 Boost2 Finish3 Normal4 Opponent5 Paint6 | always (exactly 4 hot, decoded from the 4-nibble state hash) |
| 28-35  | world channels    | dir*2 + k, k∈{0,1}; realm extension-plane signal at the sensed cell | on-chain realms (ext plane byte k nonzero) |
| 36-51  | tile speed        | dir*4 + bucket; raw tile speed nibble at the sensed cell, buckets {1},{2},{3},{≥4} | Tier A enabled (RaceCfg.nnExtInputs) |
| 52-55  | own speed         | same 4 buckets of the car's current speed             | Tier A enabled |
| 56-71  | opponent speed    | dir*4 + bucket; the sensed opponent's current speed, same buckets | Tier C (cfg.opponentSense + nnExtInputs; only when that dir's flag is Opponent=5) |

## The ext observation word (uint32, per car per tick)

NN cars carry a second observation word beside the legacy 16-bit flag hash —
stored in `Car.histExt` / cache-keyed alongside `cacheHash` so states that
share flags but differ in extended senses never alias:

```
bits  0-7   Tier A: 4 dirs x 2-bit tile-speed bucket
bits  8-9   Tier A: own-speed bucket
bits 10-17  world channels: 4 dirs x 2 active bits
bits 18-25  Tier C: 4 dirs x 2-bit opponent-speed bucket
bits 26-31  spare
```

ext == 0 reproduces the v1-benchmark observation (flags only) bit-exactly.

## Brain kinds and sizes

| kind | shape                    | params | words |
|------|--------------------------|--------|-------|
| 1    | linear head Q(s,a)=b+ΣW  | 292    | 10    |
| 2    | MLP 72 -> 16 ReLU -> 4   | 1,236  | 39    |

Weights int8, packed 32/word, contiguous. Q-units = engine reward units x
QSCALE(16); action selection sees qUnits/16 clamped int8 (the engine's
Q-row convention, same bestTie/epsPick machinery as tabular).

## Portability rules

1. A world MUST feed cols 0-27 exactly as `stateHash`/`raceStateHash` define
   them (physics-true flags). Everything else is optional; absent senses stay
   inactive and the brain degrades gracefully to canonical senses.
2. World channels (28-35) are the ONLY author-defined columns. Their meaning
   is realm-local; brains trained in a realm learn that realm's semantics.
3. Money venues activate canonical + Tier A (+ Tier C where opponentSense is
   ruled on) — never world channels (money stays canonical, owner ruling
   2026-09-03).
4. Layout changes bump the ABI version (brains record theirs at mint via the
   engine's brain registry); v1 is frozen once the first production brain
   trains.
