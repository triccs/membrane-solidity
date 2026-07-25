#!/usr/bin/env bash
# check-sizes.sh — EIP-170 regression gate.
#
# WHY THIS EXISTS
# `forge build --sizes --skip test` ALWAYS exits 1 in this repo because the known-red trio
# (Cdp, LtvDisco, Transmuter) is over the 24,576-byte runtime limit by design
# (see the launch campaign). A permanently-red step carries no signal: a NEW
# over-limit contract, or silent growth inside the trio, is invisible in the
# noise. This script turns that into a NAMED regression gate.
#
# It fails on:
#   (a) any contract NOT on the known-red allowlist exceeding EIP-170;
#   (b) any contract exceeding its recorded baseline — including the trio, so
#       Transmuter creeping further up fails loudly instead of hiding;
#   (c) nothing else. Shrinking is always allowed (and should be baselined in).
#
# It WARNS when a non-allowlisted contract's margin drops under MARGIN_WARN.
# LiqQueue is the live canary: it is held under the limit by an anti-inline
# guard in `_move` (LiqQueue.sol) that leans on the Yul inliner never inlining a
# recursive function. That is optimizer behaviour, NOT a language guarantee — a
# solc bump could silently defeat it and add ~1.3 kB. This gate is what catches
# that.
#
# Usage:
#   scripts/check-sizes.sh                  # gate (CI)
#   scripts/check-sizes.sh --update         # rewrite the baseline from current
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BASELINE="audit/size-baseline.txt"
LIMIT=24576
MARGIN_WARN=300

# Contracts that are over EIP-170 BY DESIGN. They still get baseline-checked;
# they are only exempt from the hard-limit check.
KNOWN_RED="Cdp LtvDisco Transmuter"

command -v forge >/dev/null 2>&1 || { echo "check-sizes: forge not on PATH"; exit 127; }

# `--sizes` exits 1 on the known-red trio; capture output regardless.
RAW="$(forge build --sizes --skip test 2>&1)" || true

# Parse "| Name | runtime | initcode | margin | initmargin |" into "Name<TAB>runtime".
CURRENT="$(printf '%s\n' "$RAW" \
  | awk -F'|' '/^\|/ {
      gsub(/^[ \t]+|[ \t]+$/, "", $2);
      gsub(/^[ \t]+|[ \t]+$/, "", $3);
      gsub(/,/, "", $3);
      if ($2 != "" && $2 !~ /Contract/ && $3 ~ /^[0-9]+$/) printf "%s\t%s\n", $2, $3;
    }' | sort -u)"

[ -n "$CURRENT" ] || { echo "check-sizes: could not parse any sizes from 'forge build --sizes'"; exit 1; }

if [ "${1:-}" = "--update" ]; then
  mkdir -p "$(dirname "$BASELINE")"
  {
    echo "# EIP-170 size baseline — regenerate with: scripts/check-sizes.sh --update"
    echo "# <contract>\t<max allowed runtime bytes>. Growth beyond these FAILS CI."
    printf '%s\n' "$CURRENT"
  } > "$BASELINE"
  echo "check-sizes: baseline written to $BASELINE ($(printf '%s\n' "$CURRENT" | wc -l | tr -d ' ') contracts)"
  exit 0
fi

[ -f "$BASELINE" ] || { echo "check-sizes: missing $BASELINE — run: scripts/check-sizes.sh --update"; exit 1; }

fail=0
warn=0

while IFS=$'\t' read -r name size; do
  [ -n "${name:-}" ] || continue

  is_red=0
  for r in $KNOWN_RED; do [ "$name" = "$r" ] && is_red=1; done

  # (a) hard EIP-170 limit for everything not known-red.
  if [ "$is_red" -eq 0 ] && [ "$size" -gt "$LIMIT" ]; then
    over=$((size - LIMIT))
    echo "FAIL  $name  $size B  — ${over} B OVER the EIP-170 limit ($LIMIT), and it is not on the known-red allowlist."
    if [ "$name" = "LiqQueue" ]; then
      echo "      LiqQueue is held under the limit by the ANTI-INLINE GUARD in _move (contracts/LiqQueue.sol)."
      echo "      A solc/Yul change that inlines it again costs ~1.3 kB. Check that guard first."
    fi
    fail=1
  fi

  # (b) baseline regression, applies to EVERY contract incl. the known-red trio.
  base="$(awk -F'\t' -v n="$name" '$1 == n {print $2}' "$BASELINE" | head -1)"
  if [ -n "$base" ] && [ "$size" -gt "$base" ]; then
    echo "FAIL  $name  $size B  — grew ${size}-${base} = $((size - base)) B beyond its baseline."
    echo "      If intentional: scripts/check-sizes.sh --update (and justify it in the PR)."
    fail=1
  fi

  # margin warning for contracts approaching the ceiling.
  if [ "$is_red" -eq 0 ] && [ "$size" -le "$LIMIT" ]; then
    margin=$((LIMIT - size))
    if [ "$margin" -lt "$MARGIN_WARN" ]; then
      echo "WARN  $name  $size B  — only ${margin} B of EIP-170 headroom (< $MARGIN_WARN)."
      warn=1
    fi
  fi
done <<< "$CURRENT"

if [ "$fail" -ne 0 ]; then
  echo ""
  echo "check-sizes: FAILED — a contract is over EIP-170 or grew past its baseline."
  exit 1
fi

if [ "$warn" -ne 0 ]; then
  echo ""
  echo "check-sizes: passed with warnings (tight headroom above)."
else
  echo "check-sizes: OK — no contract over EIP-170 (outside the known-red trio) and none above baseline."
fi
exit 0
