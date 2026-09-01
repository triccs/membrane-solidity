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
  forge script script/Deploy.s.sol --rpc-url "$RPC" --broadcast \
    --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
  rm -f ui/.rivals-trained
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
