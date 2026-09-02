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
