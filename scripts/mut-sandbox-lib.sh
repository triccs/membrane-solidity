#!/usr/bin/env bash
# Shared helpers for the targeted-mut-*.sh campaigns (money-paths-2 model).
#
# Why a sparse sandbox: with via_ir=true, mutating one organ under the full
# `test/` tree recompiles ~190 files (~7 min/mutant measured 2026-10-28 on a
# shared 2-core box). Instead each campaign mirrors ONLY its kill suites (and
# their test-local imports) into `.mutsbx-<name>/` at the same depth as
# `test/`, so `../contracts/...` imports resolve unchanged, and runs forge with
# FOUNDRY_SRC/TEST/SCRIPT/OUT/CACHE_PATH pointed at the sandbox. Compile set
# drops to the target's dependency cone (~20-60 files).
#
# Safety model is the same as scripts/targeted-mut-w3.sh: back the canonical
# file up, apply ONE mutant in place, run, ALWAYS restore (trap EXIT), and
# assert `git diff --quiet -- <file>` after every restore.
#
# CRITICAL (found 2026-10-29, forge 1.3.5): with foundry.toml's
# `dynamic_test_linking = true`, an incremental rebuild after an in-place
# mutation recompiles ONLY the mutated contract ("Compiling 1 files") and the
# test runs against the STALE linked bytecode -- every mutant falsely
# SURVIVES. Probe: Transmuter `fee = (amount * uf)` -> `(amount + uf)` passed
# test_transmute_pairedToCdt_chargesUsageFee with linking on, failed (100 !=
# 1e18) with it off. We therefore force it OFF here.
# The optimizer is also turned off: semantics-preserving, ~4x faster via_ir.
set -u
export PATH="$HOME/.foundry/bin:$PATH"
export FOUNDRY_DYNAMIC_TEST_LINKING=false
export FOUNDRY_OPTIMIZER=false

# sbx_init <name> <test files relative to repo root...>
sbx_init () {
  SBX_NAME="$1"; shift
  SBX=".mutsbx-$SBX_NAME"
  rm -rf "$SBX"; mkdir -p "$SBX/_empty"
  local queue=("$@") seen="" f rel dir imp
  while [ ${#queue[@]} -gt 0 ]; do
    f="${queue[0]}"; queue=("${queue[@]:1}")
    case " $seen " in *" $f "*) continue;; esac
    [ -f "$f" ] || { echo "sbx_init: skip missing $f" >&2; continue; }
    seen="$seen $f"
    rel="${f#test/}"
    mkdir -p "$SBX/$(dirname "$rel")"
    cp "$f" "$SBX/$rel"
    dir="$(dirname "$f")"
    # follow imports that stay inside test/
    for imp in $(grep -oE '^import[^"]*"[^"]+"' "$f" | grep -oE '"[^"]+"' | tr -d '"'); do
      case "$imp" in ./*|../*) ;; *) continue;; esac
      local p; p="$(realpath -m --relative-to=. "$dir/$imp")"
      case "$p" in test/*) queue+=("$p");; esac
    done
  done
  export FOUNDRY_SRC="$SBX/_empty" FOUNDRY_TEST="$SBX" FOUNDRY_SCRIPT="$SBX/_empty"
  export FOUNDRY_OUT="${MUT_OUT_ROOT:-/tmp}/mutsbx-out-$SBX_NAME"
  export FOUNDRY_CACHE_PATH="${MUT_OUT_ROOT:-/tmp}/mutsbx-cache-$SBX_NAME"
}

apply () { python3 - "$1" "$2" "$3" <<'PY'
import sys
f,find,repl=sys.argv[1],sys.argv[2],sys.argv[3]
s=open(f).read()
n=s.count(find)
assert n==1, "%s in %s (need exactly 1): %r"%("NOT FOUND" if n==0 else "AMBIGUOUS x%d"%n,f,find)
open(f,'w').write(s.replace(find,repl,1))
PY
}

KILLS=0; SURV=0; SETUPF=0
MUT_FORGE_ARGS=()  # extra forge args applied to baseline + every mutant

# baseline [forge match args...] -- the UNMUTATED sandbox suite must be green,
# or every mutant reads as KILLED. Found 2026-10-29: with the optimizer off, a
# gas-threshold test (LiqQueue D15 DrawAfterFold, `> 100000` gas) goes red on
# canonical code. Campaigns exclude such tests with --no-match-test.
baseline () {
  [ -n "${MUT_DRYRUN:-}" ] && return 0
  if ! forge test --offline -j "${MUT_THREADS:-1}" "${MUT_FORGE_ARGS[@]}" "$@" >"${MUT_LOG:-/tmp}/baseline.log" 2>&1; then
    echo "BASELINE RED -- refusing to mutate. See ${MUT_LOG:-/tmp}/baseline.log"
    grep -E '^\[FAIL' "${MUT_LOG:-/tmp}/baseline.log" | head -5
    exit 3
  fi
  echo "baseline green: $(grep -E 'Ran [0-9]+ test suites' "${MUT_LOG:-/tmp}/baseline.log" | tail -1)"
}
# run_mut <id> <file> <find> <repl> [forge match args...]
run_mut () {
  local id="$1" file="$2" find="$3" repl="$4"; shift 4
  # MUT_ONLY=<ERE> re-runs a subset (e.g. the survivors after adding kill tests).
  if [ -n "${MUT_ONLY:-}" ] && ! [[ "$id" =~ ^(${MUT_ONLY})$ ]]; then return; fi
  restore
  if ! apply "$file" "$find" "$repl" 2>"${MUT_LOG:-/tmp}/setup_$id.txt"; then
    echo "SETUP-FAIL $id :: $(tail -1 "${MUT_LOG:-/tmp}/setup_$id.txt")"; SETUPF=$((SETUPF+1)); return
  fi
  if [ -n "${MUT_DRYRUN:-}" ]; then echo "DRYRUN-OK $id"; restore; return; fi
  if forge test --offline -j "${MUT_THREADS:-1}" "${MUT_FORGE_ARGS[@]}" "$@" >"${MUT_LOG:-/tmp}/mut_$id.log" 2>&1; then
    echo "SURVIVED  $id"; SURV=$((SURV+1))
  else
    if grep -q "Compiler run failed\|Error ([0-9]*):" "${MUT_LOG:-/tmp}/mut_$id.log"; then
      echo "COMPILE-ERR $id (counts as stillborn, not a kill)"; SETUPF=$((SETUPF+1))
    else
      local who; who="$(grep -E '^\[FAIL' "${MUT_LOG:-/tmp}/mut_$id.log" | sed -E 's/.*\] ([A-Za-z0-9_]+)\(.*/\1/' | sort -u | head -3 | tr '\n' ' ')"
      echo "KILLED    $id  by: $who"; KILLS=$((KILLS+1))
    fi
  fi
  restore
}
