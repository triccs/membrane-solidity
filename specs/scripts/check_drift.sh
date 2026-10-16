#!/usr/bin/env bash
# specs/scripts/check_drift.sh
#
# Drift check: for every row in specs/SPEC_MAP.md, verify that the Rust
# source file referenced has not changed since the `Last synced commit`
# unless the spec was also updated in the same commit.
#
# Fails only when (a) the Rust source has drifted AND (b) the currently
# staged/PR'd changes touch the referenced lines. This keeps CI cheap
# and deterministic.
#
# Exit codes: 0 clean, 1 drift detected, 2 malformed row.

set -euo pipefail

# Quote-safe whitespace trim. The previous `echo "$x" | xargs` trim treated the
# cell as a shell word-list, so an apostrophe in a note/source cell (e.g.
# "every organ's safety") raised `xargs: unterminated quote` and, under
# `set -e`, killed the whole gate. This trims leading/trailing whitespace via
# pure parameter expansion — no quote interpretation.
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

REPO_ROOT="$(git rev-parse --show-toplevel)"
SPEC_MAP="${REPO_ROOT}/specs/SPEC_MAP.md"

if [[ ! -f "${SPEC_MAP}" ]]; then
  echo "SPEC_MAP.md not found at ${SPEC_MAP}" >&2
  exit 2
fi

# Base ref for PR diff detection. Override with DRIFT_BASE=<ref>.
# Default is origin/master (this repo's default branch). The prior default
# `origin/main` names a branch that does not exist here, so the diff in the
# Part-1 drift gate (line 73) resolved against a missing ref and, under
# `git diff ... | grep`, silently matched nothing — every real drift was a
# no-op. The Solidity-existence pass (Part 2) still ran, but the Rust-drift
# gate was effectively disabled. Override with DRIFT_BASE=<ref>.
BASE_REF="${DRIFT_BASE:-origin/master}"

drift_count=0

# SPEC_MAP rows look like:
# | TR.inv_foo | organs/transmuter.qnt:inv_foo | contracts/.../file.rs:10-20 | <sha> | notes |
# Extract "file:lines" and the recorded sha.
# Keep the loop in this shell: a piped while would discard drift_count, making
# real DRIFT and missing-file diagnostics exit green (R44).
# A standalone assignment preserves grep's nonzero status under set -e for
# empty/nonmatching maps (1) and read failures (2); process substitution would
# silently discard those extraction failures.
map_rows="$(grep -E '^\| [A-Z]+\.' "${SPEC_MAP}")"
while IFS='|' read -r _ _id _qloc rust sha _notes _; do
  rust="$(trim "${rust}")"
  sha="$(trim "${sha}")"
  # Markdown code spans are presentation only; retain exact full-SHA matching.
  # Accept exactly one paired wrapper, without evaluating the cell as shell code.
  if [[ "${sha}" =~ ^\`([0-9a-f]{40})\`$ ]]; then
    sha="${BASH_REMATCH[1]}"
  fi

  if [[ -z "${rust}" || "${rust}" == "—" || "${rust}" == "-" ]]; then
    continue
  fi
  if [[ "${sha}" == "<pending-init-sync>" || "${sha}" == "—" ]]; then
    # Allow unsynced rows before first review pass; CI warns but does not fail.
    continue
  fi

  # rust may be semicolon-separated list of file:lines — check each.
  IFS=';' read -ra refs <<< "${rust}"
  for ref in "${refs[@]}"; do
    ref="$(trim "${ref}")"
    file="$(echo "${ref}" | awk -F: '{print $1}')"
    if [[ -z "${file}" ]]; then continue; fi
    if [[ ! -f "${REPO_ROOT}/${file}" ]]; then
      echo "SPEC_MAP row '${_id}' references missing file: ${file}" >&2
      drift_count=$((drift_count + 1))
      continue
    fi
    # Get the last-modifying commit for the file.
    last_commit="$(git -C "${REPO_ROOT}" log -1 --format=%H -- "${file}" 2>/dev/null || true)"
    if [[ -z "${last_commit}" ]]; then continue; fi
    if [[ "${last_commit}" == "${sha}" ]]; then continue; fi

    # Drift detected. Only report if this PR touched the referenced file.
    if git -C "${REPO_ROOT}" diff --name-only "${BASE_REF}"...HEAD | grep -Fxq "${file}"; then
      echo "DRIFT: ${_id} — ${file} last changed in ${last_commit}, SPEC_MAP records ${sha}"
      drift_count=$((drift_count + 1))
    fi
  done
done <<< "${map_rows}"

if (( drift_count > 0 )); then
  echo ""
  echo "Found ${drift_count} drift row(s). Update SPEC_MAP.md and the"
  echo "corresponding .qnt/.lean files in this PR before merging." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Solidity-source existence check.
#
# For every SPEC_MAP row whose source column references a .sol file, verify:
#   1. The file exists at the cited path.
#   2. The cited line range (if any) lies within the file's current line
#      count — catches contracts/functions that have been deleted, renamed,
#      or substantially shortened since the SHA was recorded.
#
# Accepted forms:
#   contracts/Foo.sol
#   contracts/Foo.sol:42
#   contracts/Foo.sol:42-99
#   contracts/Foo.sol:42,77            (comma-separated single lines)
# Multiple refs may be ;-separated within the same cell.
# ---------------------------------------------------------------------------

sol_missing=0

# shellcheck disable=SC2034
while IFS='|' read -r _ _id _qloc src _sha _notes _; do
  src="$(trim "${src}")"
  _id="$(trim "${_id}")"
  if [[ -z "${src}" || "${src}" == "—" || "${src}" == "-" ]]; then
    continue
  fi

  IFS=';' read -ra refs <<< "${src}"
  for ref in "${refs[@]}"; do
    ref="$(trim "${ref}")"
    file="$(echo "${ref}" | awk -F: '{print $1}')"
    locspec="$(echo "${ref}" | awk -F: '{print $2}')"
    [[ "${file}" == *.sol ]] || continue

    if [[ ! -f "${REPO_ROOT}/${file}" ]]; then
      echo "SOLIDITY MISSING: row '${_id}' references non-existent file: ${file}" >&2
      sol_missing=$((sol_missing + 1))
      continue
    fi

    [[ -z "${locspec}" ]] && continue

    file_lines="$(wc -l < "${REPO_ROOT}/${file}" | tr -d ' ')"

    # Split locspec on commas; each token is a single line or "a-b" range.
    IFS=',' read -ra parts <<< "${locspec}"
    for part in "${parts[@]}"; do
      part="$(trim "${part}")"
      [[ -z "${part}" ]] && continue
      if [[ "${part}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        lo="${BASH_REMATCH[1]}"
        hi="${BASH_REMATCH[2]}"
      elif [[ "${part}" =~ ^([0-9]+)$ ]]; then
        lo="${BASH_REMATCH[1]}"
        hi="${BASH_REMATCH[1]}"
      else
        # Non-numeric token (e.g. function name) — skip; existence already checked.
        continue
      fi
      if (( hi > file_lines )); then
        echo "SOLIDITY OUT-OF-RANGE: row '${_id}' cites ${file}:${part} but file has only ${file_lines} lines" >&2
        sol_missing=$((sol_missing + 1))
      fi
    done
  done
done < <(grep -E '^\| [A-Z]+\.' "${SPEC_MAP}")

if (( sol_missing > 0 )); then
  echo ""
  echo "Found ${sol_missing} stale Solidity reference(s) in SPEC_MAP.md." >&2
  echo "A contract or function was renamed/deleted; update the row(s)." >&2
  exit 1
fi

echo "check_drift: clean"
exit 0
