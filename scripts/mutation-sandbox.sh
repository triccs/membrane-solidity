#!/usr/bin/env bash
# Mutation campaign runner — ISOLATED COPY.
#
# Why this exists: slither-mutate rewrites the source file in place for each
# mutant. If the campaign is killed mid-cycle (Ctrl-C, OOM, timeout), the
# canonical source can be left in a mutated state. To make mutation testing
# safe-by-construction, we run inside a sandboxed copy of the project. The
# canonical tree is read-only from the mutator's POV.
#
# Usage:
#   bash scripts/mutation-sandbox.sh <target-file> <test-match-path> <name> [extra-slither-args...]
#
# Example:
#   bash scripts/mutation-sandbox.sh \
#     contracts/lib/CdpFixedRate.sol \
#     'test/Stream3/CdpFixedRate*.t.sol' \
#     CdpFixedRate \
#     --mutators-to-run AOR,ROR,LOR,UOR --timeout 120 -v
#
# After the campaign, mutation_campaign/<name>/ in the canonical tree contains
# the results (log + patches + report). The canonical source files are
# guaranteed untouched.

set -euo pipefail

TARGET="${1:?target file required, e.g. contracts/lib/CdpFixedRate.sol}"
TEST_MATCH="${2:?test match path required, e.g. 'test/Stream3/CdpFixedRate*.t.sol'}"
NAME="${3:?campaign name required, e.g. CdpFixedRate}"
shift 3

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SANDBOX="${MUTATION_SANDBOX:-/tmp/membrane-mut-sandbox-$NAME}"
SLITHER_BIN="${SLITHER_BIN:-$HOME/.venvs/slither/bin/slither-mutate}"

if [ ! -x "$SLITHER_BIN" ]; then
  echo "ERROR: slither-mutate not found at $SLITHER_BIN" >&2
  echo "Install: python3 -m venv ~/.venvs/slither && ~/.venvs/slither/bin/pip install slither-analyzer" >&2
  exit 1
fi

echo "==> Sandbox: $SANDBOX"
rm -rf "$SANDBOX"
mkdir -p "$SANDBOX"

# Copy only what the build needs. Skip out/, cache/, mutation_campaign/, node_modules.
echo "==> Cloning source into sandbox (cp -r)"
for dir in contracts test lib script; do
  if [ -d "$REPO_ROOT/$dir" ]; then
    cp -r "$REPO_ROOT/$dir" "$SANDBOX/$dir"
  fi
done
for f in foundry.toml remappings.txt .gitignore; do
  if [ -f "$REPO_ROOT/$f" ]; then
    cp "$REPO_ROOT/$f" "$SANDBOX/$f"
  fi
done

# Optional: copy halmos/ certora/ if they exist (they're not needed for the
# test run but make the sandbox feel complete).
for dir in halmos certora; do
  if [ -d "$REPO_ROOT/$dir" ]; then
    cp -r "$REPO_ROOT/$dir" "$SANDBOX/$dir"
  fi
done

cd "$SANDBOX"

# Sanity: target must exist in the sandbox at the same relative path.
if [ ! -f "$TARGET" ]; then
  echo "ERROR: target $TARGET not found in sandbox $SANDBOX" >&2
  exit 1
fi

# OPTIMIZATION (opt-in) — disable via_ir in the sandbox when the target's
# test set compiles without it. Each via_ir compile is 30-90s; without it the
# same files build in <10s. For lib-only campaigns set
# `MUTATION_DISABLE_VIA_IR=1` in the environment.
#
# Most organs (e.g. Cdp.sol) hit stack-too-deep without via_ir, so this is
# OFF by default. A pre-flight baseline test below will catch the bad case.
if [ "${MUTATION_DISABLE_VIA_IR:-0}" = "1" ]; then
  echo "==> Disabling via_ir in sandbox foundry.toml (canonical untouched)"
  if grep -q '^via_ir' "$SANDBOX/foundry.toml" 2>/dev/null; then
    sed -i.bak 's/^via_ir.*/via_ir = false/' "$SANDBOX/foundry.toml"
  elif grep -q '\[profile.default\]' "$SANDBOX/foundry.toml" 2>/dev/null; then
    sed -i.bak '/\[profile.default\]/a\
via_ir = false
' "$SANDBOX/foundry.toml"
  fi
fi

# Pre-warm the sandbox build cache. Subsequent mutant builds reuse cached
# artefacts for everything except the mutated file.
echo "==> Pre-warming sandbox compile cache"
forge build >/dev/null 2>&1 || true

# Baseline check — sandbox builds + tests pass before mutation begins.
echo "==> Sanity check: running baseline tests in sandbox"
if ! forge test --match-path "$TEST_MATCH" --no-match-test anvil >/dev/null 2>&1; then
  echo "ERROR: baseline tests fail in sandbox. Aborting." >&2
  exit 1
fi
echo "==> Baseline green; commencing campaign"

OUTPUT_DIR="mutation_campaign/$NAME"
mkdir -p "$OUTPUT_DIR"

# Run the campaign. Tee both stdout/stderr to a log inside the sandbox.
"$SLITHER_BIN" "$TARGET" \
  --test-cmd "forge test --match-path '$TEST_MATCH' --no-match-test anvil" \
  --output-dir "$OUTPUT_DIR" \
  "$@" 2>&1 | tee "$OUTPUT_DIR/campaign.log"

# Copy results back to the canonical tree.
echo "==> Copying results back to $REPO_ROOT/mutation_campaign/$NAME/"
mkdir -p "$REPO_ROOT/mutation_campaign/$NAME"
cp -r "$OUTPUT_DIR/." "$REPO_ROOT/mutation_campaign/$NAME/"

# Leave the sandbox in place for inspection of mutated files. Caller can
# `rm -rf $SANDBOX` when done.
echo "==> Campaign complete. Sandbox preserved at: $SANDBOX"
echo "==> Results in canonical tree at: $REPO_ROOT/mutation_campaign/$NAME/"
echo "==> The canonical source files were NOT modified by this campaign."
