#!/usr/bin/env bash
# Local-dev WorldLoops content (runbook "Deploy sequence" step 4), run by run.sh
# after RegisterWorlds + RegisterStarters so the on-chain UI's world dailies and
# world ghosts are live on anvil:
#   - registerDaily(worldId, 40 BYTES, live) for every campaign world (W5/W6
#     EVENT_COUNT dailies are supported: claimDaily is mode-aware);
#   - registerDailyGhost(worldId, ghostCarId, true) for W1-W4: the daily ghost
#     WAGER's opponent (the only ghost wager; owner ruling 2026-10-04 retired
#     the trial-track wager). Ghost stock = the Genesis founder brains (the
#     certified ghosts are RegisterGhosts.s.sol's job; here the ladder star
#     haunts W1/W3/W4 and the ring star haunts W2, the venturi world). W5/W6
#     get no ghost locally (no wager there; the solo daily still runs).
# Dailies v2: RegisterWorlds (WORLD_LOOPS set by run.sh) already registered each
# world's daily-maze style.
# Economics are placeholders for local play, not a launch ruling.
set -euo pipefail
cd "$(dirname "$0")/.."
RPC="${RPC:-http://127.0.0.1:8547}"
SENDER="${SENDER:-0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266}"
J() { python3 -c "import json;print(json.load(open('ui/deployment.json'))['$1'])"; }
WL=$(J worldLoops); WC=$(J worldCampaign)
N=$(cast call "$WC" "worldCount()(uint32)" --rpc-url "$RPC")
send() { cast send "$@" --rpc-url "$RPC" --unlocked --from "$SENDER" >/dev/null; }
for w in $(seq 1 "$N"); do
  send "$WL" "registerDaily(uint32,uint256,bool)" "$w" 40 true
done
LADDER=$((0x57A00001)); RING=$((0x57A00002))
for w in 1 3 4; do [ "$w" -le "$N" ] && send "$WL" "registerDailyGhost(uint32,uint256,bool)" "$w" "$LADDER" true; done
[ 2 -le "$N" ] && send "$WL" "registerDailyGhost(uint32,uint256,bool)" 2 "$RING" true
echo ">> world dailies live on W1..W$N; daily-wager ghosts on W1-W4"
