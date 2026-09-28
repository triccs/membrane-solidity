#!/usr/bin/env bash
# Pocket GP: start anvil, deploy + train rivals on-chain, serve both builds.
#
#   ./run.sh              # reuse an existing world if one is deployed
#   REDEPLOY=1 ./run.sh   # wipe and build a fresh world
#
# Serves the q-racing root so both builds work from one server:
#   /demo/  — no chain, no wallet (local engine + localStorage)
#   /ui/    — the on-chain build, talking to anvil
set -euo pipefail
cd "$(dirname "$0")"
PORT_RPC=8547
PORT_UI=8933
RPC="http://127.0.0.1:$PORT_RPC"

rpc_up() {
  curl -sf -X POST -H 'content-type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$RPC" >/dev/null 2>&1
}

if ! rpc_up; then
  echo ">> starting anvil on :$PORT_RPC"
  # nohup + disown so the node outlives this script's process group
  nohup anvil --port "$PORT_RPC" --gas-limit 2000000000 --silent \
    > /tmp/anvil-qracing.log 2>&1 &
  disown
  for _ in $(seq 1 30); do rpc_up && break; sleep 0.5; done
  rpc_up || { echo "!! anvil failed to start; see /tmp/anvil-qracing.log"; exit 1; }
fi

# A deployment.json is only trustworthy if its contracts still have code — a
# restarted anvil silently invalidates the addresses from a previous run.
NEED_DEPLOY=1
if [ "${REDEPLOY:-0}" != "1" ] && [ -f ui/deployment.json ]; then
  GAME=$(python3 -c "import json;print(json.load(open('ui/deployment.json'))['game'])" 2>/dev/null || echo "")
  if [ -n "$GAME" ] && [ "$(cast code "$GAME" --rpc-url "$RPC" 2>/dev/null | wc -c | tr -d ' ')" -gt 3 ]; then
    echo ">> reusing deployed world at $GAME"
    NEED_DEPLOY=0
  else
    echo ">> deployment.json is stale (no code on chain) — redeploying"
  fi
fi

if [ "$NEED_DEPLOY" = "1" ]; then
  echo ">> deploying contracts"
  rm -f ui/deployment.json
  # --slow: wait for each receipt (a batched unlocked broadcast was seen to
  # drop one tx on anvil, leaving a nonce gap and a half-deployed stack)
  forge script script/Deploy.s.sol --rpc-url "$RPC" --broadcast --slow \
    --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
  rm -f ui/.rivals-trained

  # Campaign content for the WORLDS tab (runbook deploy steps 2-4): W1..W6 +
  # the M5 chapter + 8-pet venues, the three Genesis starter lines, and local
  # world dailies / world ghosts. Same deploying key (owner-gated).
  J() { python3 -c "import json;print(json.load(open('ui/deployment.json'))['$1'])"; }
  echo ">> registering worlds (W1..W6, M5 chapter, venues, daily-maze styles)"
  TRACK_MANAGER=$(J trackManager) WORLD_CAMPAIGN=$(J worldCampaign) \
  MIRROR_CHAPTER=$(J mirrorChapter) WAGER_ESCROW=$(J wagerEscrow) WORLD_LOOPS=$(J worldLoops) \
    forge script script/RegisterWorlds.s.sol:RegisterWorlds --rpc-url "$RPC" --broadcast --slow \
    --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 >/dev/null
  echo ">> registering the Genesis starter lines"
  ENGINE=$(J engine) GENESIS=$(J genesis) \
    forge script script/RegisterStarters.s.sol:RegisterStarters --rpc-url "$RPC" --broadcast --slow \
    --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 >/dev/null
  scripts/register-local-loops.sh

  # ---- WRAP-VAULT LAUNCH GATES (printed on every fresh deploy on purpose) ----
  # The hosted wrap vault (membrane-app /api/game/wrap -> Neon pet_wraps) is
  # wired to a deployment's identifiers, so a fresh deploy is exactly when
  # these go stale. Memory: pgp-wrap-launch-gates. For a REAL (non-anvil)
  # launch, all three must happen; for local anvil this is informational.
  #   1. PGP_NFT_ADDRESS (membrane-app server env, e.g. Vercel) -> the new
  #      PetNFT address, so publishing becomes ownerOf-gated (unset = dev
  #      mode: signature-only, anyone with a key can dress any token id).
  #   2. window.WRAP_API -> the production app origin. The in-code default is
  #      http://localhost:3005/api/game/wrap (membrane-app dev port) and is
  #      WRONG for any hosted build of this game.
  #   3. Re-run membrane-app/scripts/apply-pet-wraps-ddl.mjs against the PROD
  #      Neon branch (additive + idempotent; it re-prints this checklist).
  #   4. Token ids restart on a contract redeploy: pet_wraps is keyed by
  #      (chain_id, token_id), so redeploying the NFT on the SAME chain
  #      orphans/mismatches published wraps — truncate or migrate pet_wraps
  #      when pets are reminted.
  echo ""
  echo ">> WRAP VAULT: fresh deploy = new addresses & token ids. Real launch?"
  echo ">>   1) set PGP_NFT_ADDRESS on membrane-app  2) point window.WRAP_API"
  echo ">>   at prod  3) re-run apply-pet-wraps-ddl.mjs on prod Neon."
  echo ">>   (details in the comment above this echo, and in memory: pgp-wrap-launch-gates)"
fi

# Rival training is separate from the deploy on purpose (see the script header):
# thousands of races in one forge simulation gets killed part-way and leaves a
# deployment.json whose addresses have no code.
echo ">> training rival brains on-chain (incremental, resumable)"
scripts/train-rivals.sh

echo
echo ">> demo (no chain):  http://127.0.0.1:$PORT_UI/demo/"
echo ">> on-chain build:   http://127.0.0.1:$PORT_UI/ui/"
echo
exec python3 -m http.server "$PORT_UI"
