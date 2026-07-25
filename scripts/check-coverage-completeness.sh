#!/usr/bin/env bash
#
# Coverage COMPLETENESS gate.
#
# The percentage gate in .github/workflows/foundry.yml answers "of the code the
# report covers, how much is exercised?" It cannot answer "is every contract in
# the report at all?" — and a contract that no test references never appears in
# forge's output, so it lands in neither the numerator nor the denominator. A
# production contract with zero tests is therefore invisible to a 95% threshold
# rather than dragging it down. That is the blind spot this script closes.
#
# It fails when a coverable production contract is absent from the lcov report,
# independent of whatever percentage the other gate computed.
#
# Usage:
#   bash scripts/check-coverage-completeness.sh [lcov-file]
#
# Generate the input with:
#   forge coverage --ir-minimum --no-match-coverage 'test/|script/' --report lcov
#
# Known-uncoverable files may be listed one path per line in
# .ci/coverage-exempt.txt, each with a trailing "# reason". Exemptions are
# deliberately noisy to add: a growing list is the signal that coverage is being
# negotiated down rather than earned.

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

LCOV_FILE="${1:-lcov.info}"
EXEMPT_FILE=".ci/coverage-exempt.txt"

if [ ! -f "$LCOV_FILE" ]; then
  echo "FAIL: lcov report '$LCOV_FILE' not found." >&2
  echo "      Generate it with:" >&2
  echo "        forge coverage --ir-minimum --no-match-coverage 'test/|script/' --report lcov" >&2
  exit 2
fi

python3 - "$LCOV_FILE" "$EXEMPT_FILE" <<'PY'
import os
import re
import sys

lcov_path, exempt_path = sys.argv[1], sys.argv[2]

# --- files present in the coverage report -----------------------------------
covered = set()
with open(lcov_path, encoding="utf-8") as f:
    for line in f:
        if line.startswith("SF:"):
            covered.add(os.path.normpath(line[3:].strip()))

if not covered:
    print(f"FAIL: '{lcov_path}' contained no SF: records — the coverage run "
          f"produced no data at all.", file=sys.stderr)
    sys.exit(2)

# --- exemptions --------------------------------------------------------------
exempt = set()
if os.path.exists(exempt_path):
    with open(exempt_path, encoding="utf-8") as f:
        for line in f:
            path = line.split("#", 1)[0].strip()
            if path:
                exempt.add(os.path.normpath(path))

# --- production contracts that SHOULD appear ---------------------------------
# A file is coverable only if it BOTH declares a contract/library AND contains at
# least one function with a body. Interfaces carry no executable code, and
# constants-only libraries (contracts/lib/Constants.sol, DeploymentDefaults.sol)
# have nothing to execute either — forge legitimately omits all of them, so
# demanding a coverage record would just force a hand-maintained exempt list.
DECL = re.compile(r"^\s*(abstract\s+contract|contract|library)\s+\w+", re.MULTILINE)
COMMENTS = re.compile(r"//[^\n]*|/\*.*?\*/", re.DOTALL)

# Test scaffolding, not shipped code.
SKIP_DIRS = ("contracts/test-harness",)


def has_function_body(source: str) -> bool:
    """True if any `function`/`constructor` declaration ends in `{`, not `;`.

    Abstract and interface members end in `;` and generate no code; only a `{`
    means there is something for a test to execute. Constructors count — a
    constructor-only contract (e.g. PassiveVenue4626, which is just an ERC4626
    wrapper) still deploys real bytecode and still needs a test.
    """
    stripped = COMMENTS.sub("", source)
    for match in re.finditer(r"\b(function|constructor)\b", stripped):
        rest = stripped[match.end():]
        brace, semi = rest.find("{"), rest.find(";")
        if brace != -1 and (semi == -1 or brace < semi):
            return True
    return False


expected = []
for root, _dirs, files in os.walk("contracts"):
    if any(os.path.normpath(root).startswith(d) for d in SKIP_DIRS):
        continue
    for name in files:
        if not name.endswith(".sol"):
            continue
        path = os.path.normpath(os.path.join(root, name))
        try:
            with open(path, encoding="utf-8") as f:
                source = f.read()
        except OSError as exc:
            print(f"WARN: could not read {path}: {exc}", file=sys.stderr)
            continue
        if DECL.search(source) and has_function_body(source):
            expected.append(path)

missing = sorted(p for p in expected if p not in covered and p not in exempt)
exempted_hits = sorted(p for p in expected if p in exempt)

print(f"Coverable production contracts: {len(expected)}")
print(f"Present in {lcov_path}:          {len(expected) - len(missing) - len(exempted_hits)}")
print(f"Exempted:                        {len(exempted_hits)}")
print(f"Missing entirely:                {len(missing)}")

if exempted_hits:
    print("\nExempt (declared in .ci/coverage-exempt.txt):")
    for path in exempted_hits:
        print(f"  - {path}")

if missing:
    print("\nFAIL: these contracts have NO coverage record at all. They are not "
          "at 0% — they are absent, so the percentage gate cannot see them:",
          file=sys.stderr)
    for path in missing:
        print(f"  - {path}", file=sys.stderr)
    print("\nEither add a test that exercises them, or — if genuinely "
          "uncoverable — list them in .ci/coverage-exempt.txt with a reason.",
          file=sys.stderr)
    sys.exit(1)

print("\nPASS: every coverable production contract appears in the report.")
PY
