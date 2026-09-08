#!/usr/bin/env bash
# check-swallowed-catch.sh — swallow-all `catch {}` regression gate.
#
# WHY THIS EXISTS (bug-to-hardening, class detector for Bug09)
# ------------------------------------------------------------
# `LtvDisco._bootstrapAsset` wrapped its oracle route push in
# `try IOracleForDisco(oracleContract).setRouteOracle(...) {} catch {}`
# (pre-fix LtvDisco.sol:3216). The swallow-all catch let a MULTI-STEP state
# transition half-complete: an asset ended `assetBootstrapped = true`,
# registered on Collateral (borrowable), with NO price route and NO retry
# path. Fixed under ruling R4 (docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md);
# instance regression: test/regression/Bug09.t.sol.
#
# BUG CLASS: a cross-organ call wrapped in an EMPTY catch block. An empty
# catch is indistinguishable from "reviewed and intentionally best-effort"
# at the callsite, so the class detector is an ALLOWLIST sweep:
#   (a) every empty catch body in contracts/ must be allowlisted by
#       file:function in scripts/swallowed-catch-allowlist.txt — a NEW one
#       fails this gate until it is reviewed and either given a non-empty
#       handler (flag, event, revert) or explicitly allowlisted;
#   (b) stale allowlist entries (no longer matching any site) WARN so the
#       list cannot quietly rot.
# Non-empty catches (set-a-flag, emit, revert, default-a-value) are the
# HANDLED pattern and are deliberately out of scope — e.g. the LtvDisco
# `_syncRouteToOracle` graceful `oracleSyncDiverged` path, the decimals
# probe defaults. Only a catch that observes NOTHING is the class signature.
#
# Detected shapes (deterministic, source-level):
#   } catch {}          catch {}          catch { }
#   catch Error(...) {} / catch Panic(...) {} / catch (bytes ...) {}
#   catch {             <- opening brace at EOL with ONLY `}` on the next
#   }                      non-blank line (multi-line empty body)
#
# Usage: scripts/check-swallowed-catch.sh   (exit 0 = clean, 1 = violations)

set -uo pipefail
cd "$(dirname "$0")/.."

ALLOWLIST="scripts/swallowed-catch-allowlist.txt"
if [[ ! -f "$ALLOWLIST" ]]; then
  echo "check-swallowed-catch: missing $ALLOWLIST" >&2
  exit 1
fi

# ---- sweep: emit "file:line:function" for every empty catch body ----
sweep() {
  local f
  while IFS= read -r f; do
    awk -v FILE="$f" '
      # Track the enclosing function (best-effort; falls back to <toplevel>).
      /^[ \t]*function[ \t]+[A-Za-z_]/ {
        if (match($0, /function[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
          fn = substr($0, RSTART, RLENGTH)
          sub(/^function[ \t]+/, "", fn)
        }
      }
      # Single-line empty catch, with or without a declared error param.
      /catch[ \t]*(Error[ \t]*\([^)]*\)|Panic[ \t]*\([^)]*\)|\([^)]*\))?[ \t]*\{[ \t]*\}/ {
        printf "%s:%d:%s\n", FILE, NR, (fn == "" ? "<toplevel>" : fn)
        next
      }
      # Multi-line empty catch: "catch ... {" at end of line...
      /catch[ \t]*(Error[ \t]*\([^)]*\)|Panic[ \t]*\([^)]*\)|\([^)]*\))?[ \t]*\{[ \t]*$/ {
        pendingLine = NR; pending = 1; next
      }
      pending == 1 {
        if ($0 ~ /^[ \t]*$/) next            # skip blank lines
        if ($0 ~ /^[ \t]*\}/) {              # ...closed by a bare "}"
          printf "%s:%d:%s\n", FILE, pendingLine, (fn == "" ? "<toplevel>" : fn)
        }
        pending = 0
      }
    ' "$f"
  done < <(find contracts -name '*.sol' -type f | sort)
}

HITS="$(sweep)"

# ---- allowlist compare (keyed file:function; line numbers drift free) ----
# Portable to bash 3.2 (macOS): no associative arrays — track seen keys in a
# newline-joined string and match with fixed-string grep.
violations=0
seen_keys=""
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  file="${hit%%:*}"
  rest="${hit#*:}"
  line="${rest%%:*}"
  func="${rest#*:}"
  key="${file}:${func}"
  seen_keys="${seen_keys}${key}
"
  if ! grep -qxF "$key" "$ALLOWLIST"; then
    echo "SWALLOWED CATCH (not allowlisted): ${file}:${line} in function ${func}()" >&2
    echo "  -> handle the failure (flag/event/revert) or, if reviewed as" >&2
    echo "     intentionally best-effort, add '${key}' to ${ALLOWLIST}" >&2
    violations=1
  fi
done <<< "$HITS"

# ---- stale-entry warning (list hygiene; never fails the gate) ----
while IFS= read -r entry; do
  [[ -z "$entry" || "$entry" == \#* ]] && continue
  if ! printf '%s' "$seen_keys" | grep -qxF "$entry"; then
    echo "check-swallowed-catch: WARN stale allowlist entry (no matching site): $entry" >&2
  fi
done < "$ALLOWLIST"

if [[ "$violations" -ne 0 ]]; then
  echo "check-swallowed-catch: FAIL — new swallow-all catch block(s) in contracts/ (Bug09 class)" >&2
  exit 1
fi
echo "check-swallowed-catch: OK ($(grep -cvE '^\s*(#|$)' "$ALLOWLIST") allowlisted sites, 0 new)"
