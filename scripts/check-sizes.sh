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
#
# HISTORY (2026-07-25): LiqQueue used to be the live canary at 24,362 B / 214 B
# of headroom, held under the limit ONLY by an anti-inline guard in `_move` that
# leaned on the Yul inliner never inlining a recursive function — optimizer
# behaviour, NOT a language guarantee, so a solc bump could have silently
# defeated it and added ~1.4 kB. That guard is GONE. The HP-50 leg book (7,672 B
# measured) moved into `LqProfileRegistry`, which is where it belonged anyway,
# and LiqQueue now sits at 21,203 B with 3,373 B of STRUCTURAL headroom that no
# optimizer decision can take away. The gate below is what keeps it that way.
#
# HISTORY (2026-11-18, Q93): the canonical merge (Q89) put the Q68 grid, work
# cap and pay-as-bid plan on top of the D15 queue and LiqQueue reached 25,770 B,
# 1,194 B OVER the limit. It is 24,130 B now (446 B of headroom), with no ABI
# and no behaviour change. Three code-shape changes did it, and all three work
# by NOT giving the optimizer a literal argument to specialise a helper on:
#   - the plan bounds of `_reach` travel in the `_VirtualWalk` struct, so
#     `liquidate` and `liquidationReach` share one compiled copy of the plan;
#   - `_removeBid` calls `_syncTierBitAfterPop` with literal flags, which drops
#     the generic third copy of that helper;
#   - 1e18 is read from an immutable in three `mulDiv` calls, which drops two
#     specialised copies of the 512-bit `mulDiv`.
# BE HONEST ABOUT WHAT THIS IS: unlike the 2026-07-25 move, this headroom is
# optimizer-shaped, not structural. solc is pinned (0.8.28) and this gate
# fails on any growth, so a compiler change cannot erode it SILENTLY. The
# structural option that remains is to move the registry pass-through views
# (`virtualBidSupply`, `physicalBidSupply`, `virtualDepthAt`, `virtualBidCount`,
# `legDepthOf`, `biddingPrincipal`, `biddingEscrowTotal`: about 1,100 B) to a
# lens. That changes the queue's ABI, so it was not done here.
# MEASURED ON THE SAME BRANCH, as a warning about how soft these numbers are:
# `CuratorIncentiveFacet` went 20,318 -> 20,916 B (+598) although neither its
# file nor any file it imports changed. Under via-IR the optimizer's choices
# depend on the whole compilation, so an edit in one contract can move the
# size of another. Read every size from a CLEAN `forge build --sizes --skip
# test`, never from a build cache that test runs have written to.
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
    if [ "$name" = "LiqQueue" ] || [ "$name" = "LqProfileRegistry" ]; then
      echo "      These two split the liquidation-queue logic: LiqQueue holds the escrowed-bid P/S"
      echo "      machinery + orchestration, LqProfileRegistry holds the HP-50 per-user leg book."
      echo "      If one is over, move surface across the seam rather than byte-shaving either."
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
