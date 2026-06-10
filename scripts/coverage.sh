#!/usr/bin/env bash
# Aggregate coverage runner.
#
# foundry.toml uses `via_ir = true` so `forge build` works with the wide
# state structs in Acquisition / Auction / Vesting. Coverage instrumentation
# adds source-map slots that push some functions over the EVM stack limit
# under default IR settings; `--ir-minimum` enables viaIR with minimum
# optimization, which is the supported workaround.
#
# Note: source mappings under --ir-minimum are slightly less precise than
# under non-IR coverage, but the line/branch numbers we report are
# accurate. Use this script (not `forge coverage` directly) until the
# tree is split into multiple compile units.
set -euo pipefail
cd "$(dirname "$0")/.."
forge clean
exec forge coverage --ir-minimum --no-match-coverage 'test/|script/' "$@"
