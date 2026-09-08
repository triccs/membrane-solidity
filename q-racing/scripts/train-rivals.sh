#!/usr/bin/env bash
# Train every rival brain on-chain, in small independent transactions.
#
# Why not in Deploy.s.sol: that is ~8,000 training races. Folding them into one
# forge script produces a single enormous simulation + broadcast that gets
# killed part-way — and because vm.writeJson runs during *simulation*,
# deployment.json still appears, pointing at addresses that have no code. Small
# per-batch `cast send` calls fail loudly, land incrementally, and can resume.
#
#   scripts/train-rivals.sh            # train whatever is missing
#   FORCE=1 scripts/train-rivals.sh    # retrain even if already marked done
set -euo pipefail
cd "$(dirname "$0")/.."
RPC="${RPC:-http://127.0.0.1:8547}"
SENDER="${SENDER:-0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266}"
BATCH=10          # races per tx — keeps each tx well inside the block gas limit
EPS=90            # rivals train with the same 90% initial exploration as pets

# NOTE: do not send other transactions from $SENDER while this runs — concurrent
# txs from the same account collide on nonces. Transient RPC failures are
# retried, and each (tier,slot) records completion so a killed run resumes
# instead of restarting (restarting would double-train earlier tiers and skew
# the balance those budgets were tuned for).
send_batch() {
  local tier=$1 slot=$2 n=$3 seed=$4 try
  for try in 1 2 3 4 5; do
    if cast send "$GAME" "trainRival(uint8,uint8,uint16,uint32,uint8)" \
         "$tier" "$slot" "$n" "$seed" "$EPS" \
         --rpc-url "$RPC" --unlocked --from "$SENDER" --gas-limit 900000000 >/dev/null 2>&1; then
      return 0
    fi
    sleep $(( try ))
  done
  echo; echo "!! trainRival failed after retries (tier $tier slot $slot)"; return 1
}

GAME=$(python3 -c "import json;print(json.load(open('ui/deployment.json'))['game'])")
ENGINE=$(python3 -c "import json;print(json.load(open('ui/deployment.json'))['engine'])")
MARKER="ui/.rivals-trained"
PROGRESS="ui/.rivals-progress"
mkdir -p "$PROGRESS"

if [ "${FORCE:-0}" != "1" ] && [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$GAME" ]; then
  echo ">> rivals already trained for $GAME"
  exit 0
fi

# peer strength: 0.6x / 1.0x / 1.4x the player's intended budget for that tier.
# Tiers 3/4 now run QMGOO / QMFORK15 (owner-blessed 2026-08-30); their player
# budgets are the TrackForge-measured converging budgets (QMGOO 480 -> 6/6,
# QMFORK15 560 -> 5/6). Tier 4 was already 560, tier 3 lifted 400 -> 480.
BUDGETS=(
  "96 160 224"      # rookie   (player 160)
  "144 240 336"     # street   (player 240)
  "192 320 448"     # pro      (player 320)
  "288 480 672"     # qmgoo    (player 480, TrackForge 6/6)
  "336 560 784"     # qmfork15 (player 560, TrackForge 5/6)
)
TIER_NAMES=(rookie street pro qmgoo qmfork15)

for tier in 0 1 2 3 4; do
  read -r -a slots <<< "${BUDGETS[$tier]}"
  for slot in 0 1 2; do
    total="${slots[$slot]}"
    stamp="$PROGRESS/$GAME-$tier-$slot"
    if [ "${FORCE:-0}" != "1" ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$total" ]; then
      printf "   %-7s slot %d: already trained (%d races)\n" "${TIER_NAMES[$tier]}" "$slot" "$total"
      continue
    fi
    # a partial slot resumes from however many races already landed
    done_n=0; [ -f "$stamp" ] && done_n=$(cat "$stamp")
    seed=$(( ((tier * 7919 + slot * 104729) + done_n * 137) % 4000000000 ))
    while [ "$done_n" -lt "$total" ]; do
      n=$(( total - done_n )); [ "$n" -gt "$BATCH" ] && n=$BATCH
      send_batch "$tier" "$slot" "$n" "$seed" || exit 1
      done_n=$(( done_n + n ))
      echo "$done_n" > "$stamp"
      seed=$(( (seed + n * 137) % 4000000000 ))
      printf "\r   %-7s slot %d: %4d/%-4d races" "${TIER_NAMES[$tier]}" "$slot" "$done_n" "$total"
    done
    # report what the brain actually learned, so a silent no-op is visible
    id=$(( 0xA000 + tier * 16 + slot ))
    stats=$(cast call "$ENGINE" "brainStats(uint256)(uint32,uint32,uint32)" "$id" --rpc-url "$RPC" | tr '\n' ' ')
    printf "\r   %-7s slot %d: %4d races -> states/conf/wallHabits: %s\n" \
      "${TIER_NAMES[$tier]}" "$slot" "$total" "$stats"
  done
done

echo "$GAME" > "$MARKER"
echo ">> rival training complete"
