# Fresh independent refutation

## Verdict

A fresh read-only Sol reviewer found no remaining Critical, Major, Minor, or
Advisory issue in the Intermediate authenticated-share derivation. The reviewer
did not author the implementation, focused proof, mutation runner, or evidence
report and did not run a compiler.

## Independently reproduced

- normalized child and factory ABI equality, including retention of
  `ShareInvariantMismatch(uint256,uint256)`;
- removal of the former slot 5 mirror and the exact shift of `requestEpoch`
  through `nativeRequestUsed` from slots 6–13 to 5–12;
- the frozen source delta: the getter derives `totalSupply()`, paired
  deposit/request mirror writes and redundant equality guards are absent, only
  deposit mint and request burn change supply, and physical backing remains
  independent;
- trace witnesses proving no deposit write to shifted slot 5, exactly one
  request-epoch write to slot 5 with persisted value `1`, and all required
  commits before terminal announcements;
- 92 unique runner controls in the same order as 92 unique result IDs, a hard
  `92/92/0/0` persistence gate, and no obsolete mirror-equality controls;
- byte-identical raw and persisted `results.tsv` and `run-meta.txt`, including
  current source, test, runner, dependency-tree, layout, size, and result pins;
- the reported focused and adjacent suite counts, selected-address gas, child
  and factory sizes, and dormant-boundary evidence;
- reachability equivalence of the two excluded zero-clear mutations on both
  claim and conversion settlement paths; and
- fresh-deployment-only, arbitrary-storage/future-writer, diagnostic-gas,
  dormancy, and no-activation/no-wiring/no-deployment/no-economic-decision
  limits across the report and four documentation surfaces.

One stale documentation sentence saying post-mutation proof was still required
was corrected during review. The reviewer rechecked the correction and found no
remaining documentation contradiction.

## Residual limit

This refutation is a static fresh-eyes review of the frozen artifacts. It does
not replace the parent-run Forge suites and 92-control mutation campaign
recorded in `REPORT.md` and `run-meta.txt`.
