#!/usr/bin/env bash
# test-chunked.sh — run the whole Foundry suite in sequential CHUNKS.
#
# WHY THIS EXISTS
# A monolithic `forge test` is not runnable here. It dies with SIGKILL (exit
# 137) under memory pressure — observed at 52 suites and again at 106 suites,
# both times with "0 failed" up to the kill. That is the worst possible failure
# mode: the run looks green right until it vanishes, so "0 failed" was being
# read as a pass when the suite had never finished. Until this script, there was
# no trustworthy full-suite number on this branch.
#
# The fix is process-level. Every chunk is its OWN `forge test` process, so the
# OS reclaims memory between chunks and peak RSS is bounded by the largest
# single chunk instead of the whole tree.
#
# MEASURED ROOT CAUSE (2026-07-25, 8 GB M-series box, forge 1.5.1)
# The tree is not uniformly heavy — ONE suite is. Running each of the 118 test
# files as its own process:
#   * 114 files pass. Peak RSS 257-419 MB each, 3,066 tests, ~273 s summed
#     (most of which is the ~1 s/process forge startup).
#   * test/invariants/CuratorRegistryInvariants.t.sol is the outlier and the
#     reason the monolith dies. Alone, with -j 1, it SIGKILLs after ~270 s at
#     2.75 GB max RSS / 21 GB peak memory footprint.
#     It is superlinear in invariant DEPTH, not in runs:
#       depth 10 -> 0.25 s, 210 MB, 12 tests pass
#       depth 20 -> OOM,  19.5 GB peak   (runs reduced to 4: still OOM)
#       depth 50 (foundry.toml default) -> OOM, 21 GB peak
#     Cutting `runs` from 256 to 4 does NOT help, so it is one sequence blowing
#     up, not the number of sequences. That suite therefore gets its own chunk
#     and is EXPECTED to report INCOMPLETE here until it is fixed. Isolating it
#     is the whole point: the other 117 files now yield a real result instead of
#     being taken down with it.
#
# CONTROL EXPERIMENT — worth knowing before you tune anything here.
# A SINGLE monolithic `forge test` with ONLY those four files excluded (the OOM
# suite + the three fork-only ones) completes on this same 8 GB box:
#   Ran 114 test suites in 142.85s: 3066 passed, 0 failed, 0 skipped
#   552 MB max RSS, -j 8
# Identical totals to the chunked sweep. So chunking is NOT load-bearing for
# memory once that one suite is out; what it buys is (a) the incomplete-vs-pass
# distinction that made the historical 137s so misleading, (b) parallel CI
# runners with survivable timeouts, and (c) blast-radius containment when the
# NEXT suite goes pathological. Keep the chunks.
#
# MEASURED CHUNK BEHAVIOUR (same box, warm build cache; wall at THREADS=0,
# max RSS sampled at THREADS=4)
#   chunk  1 inv-a               4f   54 s   251 MB max RSS
#   chunk  2 inv-b              12f   47 s   247 MB
#   chunk  3 inv-lqprofile       4f   13 s   264 MB
#   chunk  4 dv-regr-diff       19f    1 s   251 MB
#   chunk  5 stream-1-4         20f    1 s   245 MB
#   chunk  6 slow-units          5f   50 s   263 MB
#   chunk  7 root-a             11f    1 s   241 MB
#   chunk  8 root-b             15f    2 s   404 MB   <- heaviest completing chunk
#   chunk  9 root-c             12f    0 s   251 MB
#   chunk 10 root-d             12f    1 s   251 MB
#   chunk 11 inv-curatorregistry 1f  ~235 s  2.75 GB  -> SIGKILL, see above
#   Full sweep: 6m46s wall (3m51s of which is the doomed chunk 11), 114 suites,
#   3,066 passed, 0 failed, 0 skipped.
#   Every completing chunk stays under ~0.4 GB. The suite is not "too big" —
#   ONE file is, and chunking is what makes that visible instead of fatal.
#
# HONESTY CONTRACT — this is the point of the script, do not weaken it:
#   * A chunk killed by a signal (exit >= 128) is INCOMPLETE, never a pass.
#   * A chunk that produced no forge summary line is INCOMPLETE (compile error,
#     OOM, hang-kill), never a pass.
#   * Any INCOMPLETE chunk forces a non-zero exit and a RED final verdict, even
#     if every test that DID run passed. The counts are then explicitly labelled
#     a floor, not a suite result.
#   * Chunk assignment is TOTAL: it is derived from `find test -name '*.t.sol'`
#     at runtime and the last rule is a catch-all, so a newly added test file
#     can never silently belong to no chunk. The script asserts the count.
#
# Usage:
#   scripts/test-chunked.sh                 # full suite, fork-only suites excluded
#   scripts/test-chunked.sh --list          # print the chunk plan and exit
#   scripts/test-chunked.sh --chunk 3       # run only chunk 3 (the CI matrix uses this)
#   scripts/test-chunked.sh --ci-matrix     # emit GITHUB_OUTPUT lines for the CI matrix
#   scripts/test-chunked.sh --with-fork     # also run the fork-only suites (needs FORK_URL)
#   scripts/test-chunked.sh --allow-known-oom   # known-OOM chunk warns instead of failing
#   scripts/test-chunked.sh -- -vvv         # everything after `--` goes to `forge test`
#
# Env:
#   FORGE       forge binary (default: forge from PATH)
#   THREADS     forge -j value (default 0 = all logical cores; lower it if a
#               chunk ever OOMs, it is the cheapest knob before splitting)
#   LOG_DIR     where per-chunk logs land (default: .chunk-logs)
#
# Compatibility: macOS bash 3.2 — no associative arrays, no `mapfile`, and BSD
# awk (no `\s` in regexes, so the summary parser scans fields instead).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

FORGE="${FORGE:-forge}"
# 0 = all logical cores. Safe: with the one pathological suite isolated into its
# own chunk, the ENTIRE rest of the tree peaks at 552 MB in a single -j 8 process
# (measured), so parallelism is not what was killing the monolith.
THREADS="${THREADS:-0}"
LOG_DIR="${LOG_DIR:-.chunk-logs}"
LC_ALL=C
export LC_ALL

# ---------------------------------------------------------------------------
# Fork-only suites: setUp() forks mainnet, so without a live RPC they hang or
# fail. Excluded by default; --with-fork opts them back in (FORK_URL required).
# ---------------------------------------------------------------------------
FORK_ONLY_FILES="test/OracleAdapters.t.sol test/DeploymentVault/L0Conformance.t.sol test/Stream1/RouteHealth.t.sol"

# Chunks known to OOM on an 8 GB box (see MEASURED ROOT CAUSE above). They still
# run and are still reported INCOMPLETE; --allow-known-oom only downgrades them
# from "fails the run" to "warns", for the case where you want the rest of the
# suite's verdict without the known red masking it. It NEVER reports them green.
KNOWN_OOM_CHUNKS="inv-curatorregistry"

WITH_FORK=0
LIST_ONLY=0
CI_MATRIX=0
ALLOW_KNOWN_OOM=0
ONLY_CHUNK=""
FORGE_EXTRA=""

while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST_ONLY=1; shift;;
    --ci-matrix) CI_MATRIX=1; shift;;
    --with-fork) WITH_FORK=1; shift;;
    --allow-known-oom) ALLOW_KNOWN_OOM=1; shift;;
    --chunk) ONLY_CHUNK="${2:-}"; shift 2;;
    --chunk=*) ONLY_CHUNK="${1#--chunk=}"; shift;;
    --) shift; FORGE_EXTRA="$*"; break;;
    -h|--help) sed -n '/^# Usage:/,/^# Compatibility/p' "$0" | sed '$d'; exit 0;;
    *) echo "unknown option: $1" >&2; exit 2;;
  esac
done

if [ "$WITH_FORK" = 1 ] && [ -z "${FORK_URL:-}" ]; then
  echo "ERROR: --with-fork requires FORK_URL to be set." >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# CHUNK PLAN
#
# Ordered rules, FIRST MATCH WINS; the last rule is a catch-all `*` so the
# partition is total by construction. Boundaries come from the per-file
# measurement in the header, not from guesswork.
#
# Format: "<name>|<include case-globs>|<optional exclude case-globs>"
#
# ORDERING IS LOAD-BEARING: a shell `case` glob's `*` matches `/` too, so
# `test/D*.t.sol` would otherwise swallow `test/DeploymentVault/Core.t.sol`.
# Every subdirectory rule is therefore placed BEFORE the `test/[A-Z]*` root
# ranges. Do not reorder without re-checking `--list`.
#
# The root ranges are alphabetical rather than an explicit file list on purpose:
# a newly added root test lands in a range automatically instead of being
# forgotten.
# ---------------------------------------------------------------------------
PLAN_SPEC="
inv-a|test/invariants/Hp50SharedPrincipalInvariants.t.sol test/invariants/GovernanceInvariants.t.sol test/invariants/LqVirtualBidInvariants.t.sol test/invariants/DeploymentVaultInvariants.t.sol|
inv-b|test/invariants/*.t.sol|test/invariants/CuratorRegistryInvariants.t.sol
inv-lqprofile|test/LqProfile/*.t.sol|
integration|test/integration/*.t.sol|
dv-regr-diff|test/DeploymentVault/*.t.sol test/regression/*.t.sol test/differential/*.t.sol|
stream-1-4|test/Stream1/*.t.sol test/Stream4/*.t.sol|
slow-units|test/CapController.t.sol test/Stream3/*.t.sol|
root-a|test/[A-C]*.t.sol|
root-b|test/[D-L]*.t.sol|
root-c|test/[M-R]*.t.sol|
root-d|test/[S-Z]*.t.sol|
inv-curatorregistry|test/invariants/CuratorRegistryInvariants.t.sol|
misc|*|
"

# --- enumerate + partition -------------------------------------------------
ALL_FILES="$(find test -name '*.t.sol' | sort)"

is_fork_only() {
  for _ff in $FORK_ONLY_FILES; do
    [ "$_ff" = "$1" ] && return 0
  done
  return 1
}

is_known_oom() {
  for _kk in $KNOWN_OOM_CHUNKS; do
    [ "$_kk" = "$1" ] && return 0
  done
  return 1
}

CANDIDATES=""
TOTAL_FILES=0
EXCLUDED_FILES=0
for f in $ALL_FILES; do
  if is_fork_only "$f" && [ "$WITH_FORK" != 1 ]; then
    EXCLUDED_FILES=$((EXCLUDED_FILES + 1))
    continue
  fi
  CANDIDATES="$CANDIDATES $f"
  TOTAL_FILES=$((TOTAL_FILES + 1))
done

CHUNK_NAMES=""
while IFS= read -r line; do
  [ -z "$line" ] && continue
  CHUNK_NAMES="$CHUNK_NAMES ${line%%|*}"
done <<EOF
$PLAN_SPEC
EOF

rule_field() {
  # $1 = chunk name, $2 = 2 (include) or 3 (exclude)
  printf '%s\n' "$PLAN_SPEC" | awk -F'|' -v n="$1" -v k="$2" '$1 == n {print $k; exit}'
}

# Assign each candidate to the first chunk whose include matches and whose
# exclude does not. bash 3.2 has no associative arrays, hence the eval'd
# CHUNK_FILES_<idx> / CHUNK_COUNT_<idx> variables.
i=0
for name in $CHUNK_NAMES; do
  i=$((i + 1))
  eval "CHUNK_FILES_$i=''"
  eval "CHUNK_COUNT_$i=0"
done

# NOTE: `set -f` is load-bearing. Below, `for p in $inc` needs WORD SPLITTING
# but must NOT pathname-expand: the `misc|*|` catch-all's include pattern is a
# literal `*`, which the shell would otherwise expand to the repo's top-level
# entries (contracts, script, ...), matching no test path and making the
# catch-all silently dead. That is not hypothetical — it fired the first time a
# file (test/integration/) missed every explicit rule. `case` pattern matching
# is unaffected by -f, so the globs in the plan still work as intended.
set -f
for f in $CANDIDATES; do
  placed=0
  i=0
  for name in $CHUNK_NAMES; do
    i=$((i + 1))
    inc="$(rule_field "$name" 2)"
    exc="$(rule_field "$name" 3)"
    hit=0
    for p in $inc; do
      # shellcheck disable=SC2254
      case "$f" in $p) hit=1; break;; esac
    done
    [ "$hit" = 0 ] && continue
    for p in $exc; do
      # shellcheck disable=SC2254
      case "$f" in $p) hit=0; break;; esac
    done
    [ "$hit" = 0 ] && continue
    eval "CHUNK_FILES_$i=\"\$CHUNK_FILES_$i \$f\""
    eval "CHUNK_COUNT_$i=\$((CHUNK_COUNT_$i + 1))"
    placed=1
    break
  done
  if [ "$placed" != 1 ]; then
    echo "INTERNAL ERROR: '$f' matched no chunk rule (catch-all missing?)" >&2
    exit 2
  fi
done
set +f

# TOTALITY ASSERTION — the partition must cover every candidate exactly once.
ASSIGNED=0
i=0
for name in $CHUNK_NAMES; do
  i=$((i + 1))
  eval "c=\$CHUNK_COUNT_$i"
  ASSIGNED=$((ASSIGNED + c))
done
if [ "$ASSIGNED" != "$TOTAL_FILES" ]; then
  echo "INTERNAL ERROR: partition covers $ASSIGNED files but there are $TOTAL_FILES candidates." >&2
  exit 2
fi

# Drop empty chunks so --chunk N indices stay dense and CI never runs a no-op.
LIVE_N=0
i=0
for name in $CHUNK_NAMES; do
  i=$((i + 1))
  eval "c=\$CHUNK_COUNT_$i"
  if [ "$c" -gt 0 ]; then
    LIVE_N=$((LIVE_N + 1))
    eval "LIVE_SRC_$LIVE_N=$i"
    eval "LIVE_NAME_$LIVE_N=$name"
  fi
done

chunk_name()  { eval "echo \$LIVE_NAME_$1"; }
chunk_files() { eval "s=\$LIVE_SRC_$1"; eval "echo \$CHUNK_FILES_$s"; }
chunk_count() { eval "s=\$LIVE_SRC_$1"; eval "echo \$CHUNK_COUNT_$s"; }

# `forge --match-path` takes ONE glob, but globset supports brace alternation,
# so a chunk becomes `{path,path,...}`. A single-file chunk must NOT be braced.
chunk_glob() {
  _n=0
  _joined=""
  for _f in $(chunk_files "$1"); do
    _n=$((_n + 1))
    if [ -z "$_joined" ]; then _joined="$_f"; else _joined="$_joined,$_f"; fi
  done
  if [ "$_n" = 1 ]; then echo "$_joined"; else echo "{$_joined}"; fi
}

# --- --ci-matrix -----------------------------------------------------------
# Emits `key=value` lines for $GITHUB_OUTPUT so the workflow's matrix is DERIVED
# from this plan rather than hardcoded. Without this, adding a chunk here and
# forgetting to widen the matrix in the YAML would silently stop running it —
# the same "gate that does not actually gate" failure this script exists to end.
if [ "$CI_MATRIX" = 1 ]; then
  blocking=""
  quarantine=""
  n=1
  while [ "$n" -le "$LIVE_N" ]; do
    if is_known_oom "$(chunk_name "$n")"; then
      [ -n "$quarantine" ] && quarantine="$quarantine,"
      quarantine="$quarantine$n"
    else
      [ -n "$blocking" ] && blocking="$blocking,"
      blocking="$blocking$n"
    fi
    n=$((n + 1))
  done
  echo "blocking=[$blocking]"
  echo "quarantine=[$quarantine]"
  echo "total=$LIVE_N"
  exit 0
fi

# --- --list ----------------------------------------------------------------
if [ "$LIST_ONLY" = 1 ]; then
  echo "chunk plan: $LIVE_N chunks, $TOTAL_FILES test files ($EXCLUDED_FILES fork-only excluded)"
  echo
  n=1
  while [ "$n" -le "$LIVE_N" ]; do
    cn="$(chunk_name "$n")"
    note=""
    is_known_oom "$cn" && note="   [KNOWN OOM - expected INCOMPLETE on an 8 GB box]"
    printf '  chunk %2d  %-20s %3d files%s\n' "$n" "$cn" "$(chunk_count "$n")" "$note"
    for f in $(chunk_files "$n"); do echo "                $f"; done
    n=$((n + 1))
  done
  echo
  if [ "$WITH_FORK" != 1 ]; then
    echo "excluded (fork-only; re-enable with --with-fork + FORK_URL):"
    for f in $FORK_ONLY_FILES; do echo "  $f"; done
    echo
  fi
  printf 'CI matrix indices: ['
  n=1
  while [ "$n" -le "$LIVE_N" ]; do
    printf '%d' "$n"
    [ "$n" -lt "$LIVE_N" ] && printf ', '
    n=$((n + 1))
  done
  printf ']\n'
  exit 0
fi

# --- run -------------------------------------------------------------------
mkdir -p "$LOG_DIR"

FIRST=1
LAST="$LIVE_N"
if [ -n "$ONLY_CHUNK" ]; then
  case "$ONLY_CHUNK" in
    ''|*[!0-9]*) echo "ERROR: --chunk needs a positive integer" >&2; exit 2;;
  esac
  if [ "$ONLY_CHUNK" -lt 1 ] || [ "$ONLY_CHUNK" -gt "$LIVE_N" ]; then
    echo "ERROR: --chunk $ONLY_CHUNK out of range (1..$LIVE_N)" >&2
    exit 2
  fi
  FIRST="$ONLY_CHUNK"
  LAST="$ONLY_CHUNK"
fi

TOT_PASS=0
TOT_FAIL=0
TOT_SKIP=0
TOT_SUITES=0
N_INCOMPLETE=0
N_INCOMPLETE_KNOWN=0
N_REDCHUNK=0
INCOMPLETE_NAMES=""
FAILED_NAMES=""
RUN_START=$(date +%s)

echo "== chunked forge test =="
echo "   chunks:  $FIRST..$LAST of $LIVE_N"
echo "   files:   $TOTAL_FILES (fork-only excluded: $EXCLUDED_FILES)"
echo "   forge:   $($FORGE --version 2>/dev/null | head -1)"
echo "   threads: $THREADS"
echo "   logs:    $LOG_DIR"
echo

n="$FIRST"
while [ "$n" -le "$LAST" ]; do
  cname="$(chunk_name "$n")"
  cfiles="$(chunk_count "$n")"
  cglob="$(chunk_glob "$n")"
  clog="$LOG_DIR/chunk-$n-$cname.log"

  printf -- '-- chunk %d/%d  %-20s (%s files)\n' "$n" "$LIVE_N" "$cname" "$cfiles"
  t0=$(date +%s)
  # shellcheck disable=SC2086
  "$FORGE" test --mp "$cglob" -j "$THREADS" $FORGE_EXTRA > "$clog" 2>&1
  rc=$?
  t1=$(date +%s)
  secs=$((t1 - t0))

  # forge's terminal line:
  #   Ran N test suites in 1.23s (...): 45 tests passed, 0 failed, 0 skipped (45 total tests)
  # Its ABSENCE is the tell that the process never got to the end.
  summary="$(grep -E '^Ran [0-9]+ test suites?' "$clog" | tail -1)"

  if [ "$rc" -ge 128 ] || [ -z "$summary" ]; then
    if [ "$rc" -ge 128 ]; then
      sig=$((rc - 128))
      why="killed by signal $sig (exit $rc)"
      [ "$sig" = 9 ] && why="$why -- SIGKILL, out of memory"
    else
      why="no forge summary line (exit $rc); last log line: $(tail -1 "$clog")"
    fi
    if is_known_oom "$cname"; then
      printf '   INCOMPLETE  %s  after %ds  [KNOWN OOM]  -- %s\n' "$why" "$secs" "$clog"
      N_INCOMPLETE_KNOWN=$((N_INCOMPLETE_KNOWN + 1))
    else
      printf '   INCOMPLETE  %s  after %ds  -- %s\n' "$why" "$secs" "$clog"
    fi
    N_INCOMPLETE=$((N_INCOMPLETE + 1))
    INCOMPLETE_NAMES="$INCOMPLETE_NAMES $n:$cname"
    n=$((n + 1))
    continue
  fi

  # Parse:
  #   Ran 4 test suites in 67.80s (197.04s CPU time): 45 tests passed, 0 failed, 0 skipped (...)
  # BSD awk has no `\s` and no non-greedy matching, so scan FIELDS. Note the
  # count does not always sit immediately before the keyword ("45 tests passed,"
  # puts a word in between), hence the backward walk to the nearest number.
  set -- $(echo "$summary" | awk '
  function num_before(k,   j) {
    for (j = k - 1; j >= 1; j--) if ($j ~ /^[0-9]+$/) return $j;
    return "x";
  }
  {
    p = "x"; f = "x"; s = "x"; su = "x";
    for (i = 1; i <= NF; i++) {
      if ($i == "Ran")                          su = $(i + 1);
      if ($i == "passed"  || $i == "passed,")   p  = num_before(i);
      if ($i == "failed"  || $i == "failed,")   f  = num_before(i);
      if ($i == "skipped" || $i == "skipped,")  s  = num_before(i);
    }
    print p, f, s, su;
  }')
  cpass="${1:-x}"; cfail="${2:-x}"; cskip="${3:-x}"; csuite="${4:-x}"

  # A summary we cannot parse is NOT a pass — refusing to guess is the whole
  # point of this script.
  case "$cpass$cfail$cskip$csuite" in
    *[!0-9]*)
      printf '   INCOMPLETE  unparseable forge summary  -- %s\n' "$clog"
      echo "               summary line: $summary"
      N_INCOMPLETE=$((N_INCOMPLETE + 1))
      INCOMPLETE_NAMES="$INCOMPLETE_NAMES $n:$cname(unparseable)"
      n=$((n + 1))
      continue;;
  esac

  TOT_PASS=$((TOT_PASS + cpass))
  TOT_FAIL=$((TOT_FAIL + cfail))
  TOT_SKIP=$((TOT_SKIP + cskip))
  TOT_SUITES=$((TOT_SUITES + csuite))

  if [ "$cfail" -gt 0 ] || [ "$rc" != 0 ]; then
    printf '   FAIL        %s suites, %s passed, %s failed, %s skipped in %ds  -- %s\n' \
      "$csuite" "$cpass" "$cfail" "$cskip" "$secs" "$clog"
    # forge prints each failure twice (inline, then in its trailing summary).
    grep -E '^\[FAIL' "$clog" | sort -u | sed 's/^/               /' | head -25
    N_REDCHUNK=$((N_REDCHUNK + 1))
    FAILED_NAMES="$FAILED_NAMES $n:$cname($cfail failed)"
  else
    printf '   ok          %s suites, %s passed, %s skipped in %ds\n' \
      "$csuite" "$cpass" "$cskip" "$secs"
  fi
  n=$((n + 1))
done

RUN_END=$(date +%s)
WALL=$((RUN_END - RUN_START))

echo
echo "======================================================================"
echo " AGGREGATE  (chunks $FIRST..$LAST of $LIVE_N)"
echo "----------------------------------------------------------------------"
printf ' suites run        : %d\n' "$TOT_SUITES"
printf ' tests passed      : %d\n' "$TOT_PASS"
printf ' tests failed      : %d\n' "$TOT_FAIL"
printf ' tests skipped     : %d\n' "$TOT_SKIP"
printf ' chunks red        : %d%s\n' "$N_REDCHUNK" "$FAILED_NAMES"
printf ' chunks INCOMPLETE : %d%s\n' "$N_INCOMPLETE" "$INCOMPLETE_NAMES"
printf ' wall clock        : %dm%02ds\n' "$((WALL / 60))" "$((WALL % 60))"
echo "----------------------------------------------------------------------"

UNEXPECTED_INCOMPLETE=$((N_INCOMPLETE - N_INCOMPLETE_KNOWN))
[ "$ALLOW_KNOWN_OOM" = 1 ] || UNEXPECTED_INCOMPLETE="$N_INCOMPLETE"

if [ "$UNEXPECTED_INCOMPLETE" -gt 0 ]; then
  echo " FINAL VERDICT: INCOMPLETE -- NOT A PASS."
  echo " $N_INCOMPLETE chunk(s) never finished, so the tests they contain have NO"
  echo " result. The counts above are a FLOOR, not a suite result."
  echo "======================================================================"
  exit 1
fi

if [ "$TOT_FAIL" -gt 0 ] || [ "$N_REDCHUNK" -gt 0 ]; then
  echo " FINAL VERDICT: FAIL -- $TOT_FAIL failing test(s) in $N_REDCHUNK chunk(s):$FAILED_NAMES"
  echo "======================================================================"
  exit 1
fi

if [ "$N_INCOMPLETE" -gt 0 ]; then
  echo " FINAL VERDICT: PASS WITH KNOWN GAP -- $TOT_PASS tests passed, but"
  echo " $N_INCOMPLETE known-OOM chunk(s) never ran to completion:$INCOMPLETE_NAMES"
  echo " Those tests have NO result. This is NOT a clean full-suite pass."
elif [ -n "$ONLY_CHUNK" ]; then
  echo " FINAL VERDICT: PASS (chunk $ONLY_CHUNK only -- not a full-suite result)."
else
  echo " FINAL VERDICT: PASS -- all $LIVE_N chunks completed, $TOT_PASS tests passed."
  [ "$WITH_FORK" != 1 ] && echo " (fork-only suites excluded: $FORK_ONLY_FILES)"
fi
echo "======================================================================"
exit 0
