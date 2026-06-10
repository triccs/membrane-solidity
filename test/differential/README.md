# Differential testing: Quint trace replay

This suite is the strongest "the Solidity port matches the Quint formal-verification
spec" claim we have. It works in two phases:

1. **Generate traces from Quint.** For each `run` in
   `membrane-core/specs/quint/tests/*.qnt`, we run
   `quint run --mbt --out-itf=...` to emit an ITF (Informal Trace Format) JSON
   file. With `--mbt`, every state in the trace carries
   `mbt::actionTaken` (which Quint action fired) and `mbt::nondetPicks`
   (the parameters that were chosen).

2. **Replay each trace against the Solidity port.** A Foundry test reads the
   ITF JSON, walks the state sequence, calls the matching Solidity function for
   each action, then asserts that a `keccak256(abi.encode(...))` digest of the
   contract's post-state equals the same digest computed from the trace's
   post-state. Any divergence — wrong arithmetic, wrong rounding, wrong state
   transition — is caught at the exact step it happens.

The invariant: **every post-state hash matches**. If the Solidity port and the
Quint spec agree on every state transition the spec exercises, the port faithfully
implements the spec.

## Workflow

### Generate traces

```bash
bash /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh
```

This walks each `*_test.qnt` file, extracts every `run <name> = ...`
declaration, and writes
`test/differential/traces/<organ>_<scenario>.itf.json` for each one. Failures
on individual scenarios are reported but don't abort the run — the script
prints a `<generated>/<total>` summary at the end.

`SOLIDITY_ROOT` (env var) overrides the default output root.

### Run the differential tests

```bash
cd /Users/EBmic/membrane-solidity
forge test --match-path 'test/differential/*' -vv
```

Each scenario test reads its fixture from `test/differential/traces/`. If the
fixture is missing (e.g. quint failed to generate it), the test logs
`differential trace missing (skipped)` and passes — this lets the harness
land before all upstream Quint specs are clean.

## Layout

| Path                                              | Role |
| ------------------------------------------------- | ---- |
| `TraceReplay.t.sol`                               | Abstract base. Reads the ITF JSON, walks `states[]`, and calls subclass hooks for action dispatch + state-hash comparison. |
| `CdpTraceReplay.t.sol`                            | Concrete subclass for the `cdp` organ. One Solidity test per Quint `run`. |
| `LtvDiscoTraceReplay.t.sol`                       | Concrete subclass for `ltv_disco`. |
| `interfaces/`                                     | Stub interfaces (`ICdp`, `ILtvDisco`, ...) that the eventual ported contracts must satisfy. Keep in sync with `organs/*.qnt`. |
| `traces/`                                         | Generated ITF JSON fixtures. `.gitignore`d in CI; regenerated via `gen_traces.sh`. |

## Adding a new organ

1. Add a stub interface in `test/differential/interfaces/I<Organ>.sol` mirroring
   the action surface declared in `specs/quint/organs/<organ>.qnt`.
2. Add `test/differential/<Organ>TraceReplay.t.sol` extending `TraceReplay`:
   - Implement `_applyAction(string action, string sel)` to dispatch each
     Quint action name to the equivalent Solidity call. Use
     `_readUint(sel + ".\"mbt::nondetPicks\".<field>")` to pull params.
   - Implement `_stateHash()` to return a `keccak256(abi.encode(...))` over
     every state var the trace actually references.
   - Implement `_expectedStateHash(string sel)` to read the same vars from
     the trace state and hash them in the **identical** shape.
   - Add one `test_replay_<scenario>()` per `run` in the test file.
3. Append a `<test_file>.qnt:<organ_slug>` line to the `PAIRS` heredoc in
   `gen_traces.sh`.

## Notes

- ITF maps are encoded as `{"#map": [[k, v], ...]}` and bigints as
  `{"#bigint": "..."}` — when reading these with `vm.parseJson*`, you may need
  to probe by index rather than by key.
- Quint addresses are bare strings (`"alice"`, `"governance"`); the harness
  derives Solidity addresses via
  `address(uint160(uint256(keccak256(bytes(label)))))` to match the convention
  used in `test/invariants/*Invariants.t.sol`.
- `_stateHash` is allowed to ignore fields the trace doesn't reference; the
  invariant only requires that *what the trace constrains* matches.
