# Isolated indexed-fold model candidate — not executed

TRANSFORMATIONS.json records exact old/new source lines, replacement text, rationale and model hashes. Candidate removes dynamic generated index ranges; domains/constants, State, init/Record/Tick/step, safety composition, comparison, uint premises and capacity filters are unchanged. No physical/history/trace cap was introduced. Binary searches retain exactly physical length+1 iterations.

Equivalence scope: list-bound prefix/active rewrites rely on the existing represented reachable-state condition 0<=head<=tail<=lots.length. They are not total-function equivalence over malformed arbitrary records: original out-of-range access can be undefined where a filtered list fold is defined. This is not an added transition assumption; representation is established initially and preserved by the unchanged source-linked transitions. Parent should independently review this reachable-state argument before adopting. No backend compatibility is claimed until execution.

Suggested parent controls before a symbolic retry (not executed here):
1. Pin/review the diff and exact unchanged constants/actions/properties; typecheck candidate with the pinned Quint CLI.
2. Run all seven existing directed runs in both models and compare outcomes; add isolated temporary pure-function checks against the original for represented finite states (head/tail prefix incl empty, inactive backing, partial truncation, merge, length+1 binary search).
3. Run contemporaneous TS simulator safety baselines with equal recorded seeds/budgets for original and candidate. Run matched negative controls (omit candidate reset, wrong event value, grace reset, physical deletion) and require the same named directed failure on both representations. Never count type/backend errors as detected controls.
4. Only after parent review/controls, bind candidate hash into a fresh symbolic invocation using the reviewed sampled-deadline/resource/signal guard and cached tools. Preserve depth3 and domains; inspect logs, and classify unsupported operations/timeouts as inconclusive.

Only Python text manipulation/hashing performed. No canonical/published source edits and no Node/Java/Forge/toolchain execution.
