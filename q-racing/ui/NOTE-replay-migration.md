# UPDATE 2026-09-27 — RaceReplay gained a render-mode tail (topic0 CHANGED)

```
event RaceReplay(address indexed player, uint16 ticks, uint8 numCars, bytes pbp, bytes rps, uint8 modeFlags, uint8 ripenTicks)
```

- topic0 = `keccak256("RaceReplay(address,uint16,uint8,bytes,bytes,uint8,uint8)")`
  = `0x0dd803f4fd9ef31a6d189e284121a67cc427482d077f9475f74604cfbd8680bd`
  (verified with `cast keccak`). The old 5-field topic
  `0xea4d1c3a...4a91` is retired — any consumer filtering on it gets NO logs
  from a post-change engine.
- `modeFlags`: bit0 = carryEnabled, bit1 = ramEnabled, bit2 = draftEnabled,
  bits 3-7 reserved = 0 (bit3 earmarked for a plot/harvest cfg switch; plots
  are track-driven today, detect them from the 0xD0 tile bytes).
- `ripenTicks`: the EFFECTIVE plot timer (cfg.ripenTicks, or the engine's
  DEFAULT_RIPEN_TICKS = 3 when cfg left it 0). Never 0 on a new log.
- UNCHANGED: `replayHash = keccak256(abi.encode(pbp, rps))` (the tail is off
  the commitment) and the `getLastRace` 9-tuple.
- `ui/app.js`: RACE_REPLAY_TOPIC updated; `chGetReplayBytes` decodes
  `(uint, uint, bytes, bytes, uint, uint)` on chain and reads pre-decoded
  `modeFlags`/`ripenTicks` off the demo log (defaults 0 / DEFAULT_RIPEN_TICKS);
  `chGetLastRace` passes them through on `lr`; `playReplay` sets
  `R.ripenTicks` from the replay and exposes `R.modeFlags` plus
  `R.carryMode`/`R.ramMode`/`R.draftMode` (true/false when flags != 0, null
  for flags == 0 legacy logs -> keep the tile/shove-signature inference).
- `demo/net-local.js` mirrors this: its RACE_REPLAY_TOPIC is now derived from
  `demo/engine.js` RACE_REPLAY_SIG = the new 7-field signature (checked
  2026-09-27). The synthesized demo log may carry `modeFlags` / `ripenTicks`
  pre-decoded; app.js defaults them when absent.
- Solidity tests: `test/ReplayLog.sol` decodes the 6-field data
  (`last` unchanged for callers; new `lastMode` returns the tail);
  `test/ReplayMode.t.sol` pins the packing, the effective-ripen default, and
  hash invariance.

---

# NOTE — replay retrieval changed (2026-09-01): MIGRATED 2026-09-02, both builds verified

**Status: DONE.** `chGetLastRace` (ui/app.js) now decodes the 9-tuple
(`replayHash` at slot 5, metadata shifted down one) and fetches `pbp`/`rps`
via `eth_getLogs` on the `RaceReplay` topic filtered by player
(`chGetReplayBytes`; topic0 verified with `cast keccak`). `demo/net-local.js`
mirrors the same surface: 9-tuple from `lastRaceTuple()`, replay bytes served
as a synthesized `RaceReplay` log with pre-decoded `pbp`/`rps` fields (the
no-`RPC.decode` branch, same convention as the stud logs). Verified live on
anvil (fresh deploy, training replay animates from event bytes) and in the
demo build, 2026-09-02. Hash verification against `replayHash` is still
skipped in-browser (no keccak by design) — the commitment is for off-chain
auditors. Original migration notes kept below for context.

`QRaceEngine.getLastRace` no longer returns the tick-by-tick replay bytes.
The 10-tuple `(..., bytes pbp, bytes rps, bytes rankIdx, ...)` became a
9-tuple: positions 5/6 (`pbp`, `rps`) were replaced by a single `bytes32
replayHash` at position 5. The replay bytes are now emitted per race as:

```
event RaceReplay(address indexed player, uint16 ticks, uint8 numCars, bytes pbp, bytes rps)
```

with `replayHash = keccak256(abi.encode(pbp, rps))` stored on-chain as a
tamper-evident commitment. Byte layouts of `pbp`/`rps` are UNCHANGED.

What breaks here:

- `ui/app.js` line ~142 (`getLastRace` decode): still decodes the old
  10-tuple, so `pbp`/`rps` come out garbled and the replay animator,
  RPS duel ticker and position tower will not render. Metadata consumers
  must also shift down one slot (`rankIdx` is now r[6], `steps` r[7],
  `finishedFlags` r[8]).
- `demo/net-local.js` mirrors the old RPC surface and needs the matching
  change, or the demo and on-chain builds diverge.

Migration path (not done here because it spans the demo mirror too):

1. After the race tx, read the receipt logs (`eth_getTransactionReceipt`)
   or `eth_getLogs` filtered by the RaceReplay topic0 =
   `keccak256("RaceReplay(address,uint16,uint8,bytes,bytes)")` and the
   player topic, take the latest entry, ABI-decode
   `(uint16, uint8, bytes, bytes)` from `data`.
2. Optionally verify `keccak256(abi.encode(pbp, rps))` against
   `getLastRace(...).replayHash`.
3. Renumber the remaining getLastRace tuple as above.
4. Apply the same shape to `demo/net-local.js` so the identical-surface
   invariant holds.

The Solidity tests already consume the event (see `test/ReplayLog.sol`);
membrane-app's `lib/qgame` + `hooks/useQGame.ts` never read replays and
need no change.
