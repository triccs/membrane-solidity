#!/bin/sh
# Full sensory game-loop run: regen the code graph, stand up the sandbox, run
# every hypothesis suite, tear down, summarize.
#
# This is the thing a schedule points at. It is safe to run unattended:
# read-mostly, local-anvil-only (chain 31337 enforced inside the tools), and it
# always tears the world down. Exit codes:
#   0  all suites green (or green + pending)
#   1  at least one reproducible failure  ← the signal worth waking someone for
#   2  infrastructure failure (regen/world/deploy) — sensor fault, not a finding
#
# Usage:
#   ./scheduled-run.sh                 # everything
#   ./scheduled-run.sh conversion-rate # one suite
#   SKIP_REGEN=1 ./scheduled-run.sh    # graph already fresh
#
# Cadence guidance (see CADENCE.md): the code graph is already automatic on
# every commit via the post-commit hook. THIS script is the expensive half
# (~9s world boot + suite runtime) and is what needs a schedule.
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT" || exit 2

# --- mutual exclusion -------------------------------------------------------
# Two concurrent runs share one anvil port and will kill each other's world
# (observed: a peer run's `pkill -f anvil.*8546` tore down a live deploy
# mid-flight). A half-torn world reports as a hypothesis failure, which is the
# exact sensor-fault-masquerading-as-a-finding this script exists to prevent.
# mkdir is atomic on every POSIX fs, so it works as a lock without flock.
LOCK="$ROOT/.run.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  OWNER="$(cat "$LOCK/pid" 2>/dev/null || echo unknown)"
  # Liveness alone is NOT enough to trust a lock. Observed in practice: the
  # recorded pid outlived the run (a wrapper shell that went on to `sleep 3000`)
  # and `kill -0` happily reported it alive, so a bogus lock blocked every
  # subsequent run for ~40 minutes. Verify the holder is actually THIS script,
  # not merely some living process that inherited the pid slot.
  OWNER_CMD="$(ps -o command= -p "$OWNER" 2>/dev/null || true)"
  ALIVE=0
  [ "$OWNER" != unknown ] && kill -0 "$OWNER" 2>/dev/null && ALIVE=1
  case "$OWNER_CMD" in
    *scheduled-run*) IS_OURS=1 ;;
    *)               IS_OURS=0 ;;
  esac
  if [ "$ALIVE" = 1 ] && [ "$IS_OURS" = 1 ]; then
    echo "[lock] another sensory run is active (pid $OWNER) — refusing to collide."
    echo "[lock] wait for it, or run a single suite by hand once it finishes."
    exit 2
  fi
  if [ "$ALIVE" = 1 ]; then
    echo "[lock] pid $OWNER is alive but is NOT a sensory run:"
    echo "[lock]   ${OWNER_CMD:-<unknown>}"
    echo "[lock] treating as stale and reclaiming (the run it guarded is gone)."
  else
    echo "[lock] stale lock from dead pid $OWNER — reclaiming"
  fi
  rm -rf "$LOCK" && mkdir "$LOCK" 2>/dev/null || { echo "[lock] could not reclaim"; exit 2; }
fi
echo $$ > "$LOCK/pid"
cleanup_lock() { rm -rf "$LOCK"; }
trap 'cleanup_lock' EXIT INT TERM

STAMP="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
LOG_DIR="$ROOT/hypothesis/runs"
mkdir -p "$LOG_DIR"
SUMMARY="$LOG_DIR/$STAMP-summary.txt"

log() { printf '%s\n' "$*" | tee -a "$SUMMARY"; }

log "sensory game-loop run $STAMP"
log "repo HEAD: $(git -C .. rev-parse --short HEAD 2>/dev/null || echo unknown)"

# --- 1. proprioception ------------------------------------------------------
if [ "${SKIP_REGEN:-0}" != "1" ]; then
  log "[regen] rebuilding code graph"
  if ! npm run --silent regen >>"$SUMMARY" 2>&1; then
    log "[regen] FAILED — sensor fault, aborting before any hypothesis runs"
    exit 2
  fi
fi

# --- 1b. warm the compiler cache BEFORE booting anvil -----------------------
# `forge script` compiles before it connects. On a cold cache that is ~4.5
# minutes during which the already-booted anvil sits idle — a window in which
# any peer running `pkill -f anvil.*8546` (or a reboot, or an OOM) kills it,
# and the deploy then dies on "Connection refused". Observed exactly that.
# Building first moves the compile outside the anvil lifetime, shrinking the
# vulnerable window from minutes to seconds.
log "[build] warming compiler cache (outside the anvil window)"
if ! forge build >>"$SUMMARY" 2>&1; then
  log "[build] FAILED — cannot deploy without a good build; sensor fault"
  exit 2
fi

# --- 2. world + control probe ----------------------------------------------
# initWorld runs the control probe itself and throws if it fails, so a
# successful boot already means the sensor is trustworthy this run.
log "[world] booting anvil + deploy + control probe"
if ! node --experimental-strip-types -e "
  const {initWorld} = await import('./sandbox/world.ts');
  const w = await initWorld();
  console.log('world up, chain', w.chainId ?? 31337);
" >>"$SUMMARY" 2>&1; then
  log "[world] FAILED to come up (deploy/probe) — sensor fault, no hypotheses run"
  log "[world] common causes: concurrent forge builds starving the deploy,"
  log "        disk exhaustion, or a stale anvil on :8546"
  exit 2
fi

# --- 3. hypothesis corpus ---------------------------------------------------
if [ "$#" -gt 0 ]; then
  SUITES="$*"
else
  SUITES="$(ls hypothesis/suites/*.json 2>/dev/null | sed 's|.*/||; s|\.json$||')"
fi

FAILED=""
for s in $SUITES; do
  f="hypothesis/suites/$s.json"
  [ -f "$f" ] || { log "[skip] no such suite: $s"; continue; }
  log "[suite] $s"
  if node --experimental-strip-types hypothesis/harness.ts "$f" >>"$SUMMARY" 2>&1; then
    log "[suite] $s — green"
  else
    log "[suite] $s — REPRODUCIBLE FAILURE(S)"
    FAILED="$FAILED $s"
  fi
done

# --- 4. teardown (always) ---------------------------------------------------
node --experimental-strip-types -e "
  const {teardownWorld} = await import('./sandbox/world.ts');
  await teardownWorld();
" >>"$SUMMARY" 2>&1 || log "[teardown] warning: world may still be up on :8546"

# --- 5. verdict -------------------------------------------------------------
log ""
if [ -n "$FAILED" ]; then
  log "VERDICT: failing suites —$FAILED"
  log "summary: $SUMMARY"
  log "next: read hypothesis/DIAGNOSES.md conventions, attribute each failure"
  log "      (expectation | environment | data | code) before editing anything"
  exit 1
fi
log "VERDICT: all suites green"
log "summary: $SUMMARY"
exit 0
