# CS-3 Carry empty-child probe — rejected experiment

2026-10-15. **Retired; do not integrate.** No gas architecture target improved.
The corrected candidate passed its 10 focused checks, but the unchanged original
harness remained 19 passed / 6 failed, with the same six baseline failures.
Passing two-call empty-head service became 209,390 gas more expensive.

The [retained patch](experiments/carry-empty-probe-retired.patch) is inert,
noncompiled patch text outside the Solidity build inputs. It preserves the exact
candidate production diff and corrected fixture; that code was compiled and
executed only in scratch. Neither the production change nor its test was
integrated. The prepared original-facet negative control was **NOT RUN**.
Patch encoding changed to zero-context unified diff to pass the documentation
whitespace gate; the candidate source and corrected test bytes are unchanged.
For reconstruction only, in an isolated copy of the base source with this artifact:

```bash
git apply --check --unidiff-zero docs/experiments/carry-empty-probe-retired.patch
git apply --unidiff-zero docs/experiments/carry-empty-probe-retired.patch
```

Base: `163a73755c93e553887ed6a9ac4904ad101c2eb5`. The candidate kept maxWithdraw
first and added a 10,000-gas, fixed-32-byte balanceOf probe only for zero liquidity
and zero tracked venue principal. Accounted principal, occupied claims, and
failed/malformed probes retained the measured fallback. Existing reserves stayed
180,000 tail + 60,000 journal base + 300,000 per fact, with 15,000 call margin and
50,000 failure/cursor allowance. The 80,000 view / 200,000 venue / 1,200,000 service
caps, 12-hour retry duration, gas thresholds, and original harness assertions were
unchanged. The candidate intentionally added an empty-head cursor/recovery path.

Reproduction commands used the isolated cached closure and Solc 0.8.28, via IR,
optimizer 200, with dynamic test linking (configuration hash below). The parent
ran them through its guard wrapper, preserving `--offline -j1`:

```bash
forge test --root /private/tmp/carry-scalar-candidate --offline -j1 --match-path test/CarryEmptyChildProbe.t.sol --match-contract CarryEmptyChildProbeTest -vv
forge test --root /private/tmp/carry-scalar-candidate --offline -j1 --match-path test/CarryRedemptionGasHarness.t.sol -vv
```

The first command passed 10/10, zero skipped: real empty-head admission, expired
retry recovery, reverting/short/oversized/gas-heavy balance views, raw nonzero and
worthless donated claims, and accounted-principal protection against gas-dependent
zero responses. This demonstrates the targeted checks, not an architectural win.

Measured helper gas, baseline → candidate (not whole-test gas):

| Scenario | Baseline | Candidate | Change / outcome |
|---|---:|---:|---|
| Empty heads, 1,200,000 service stipend | 1,045,007 | 1,254,397 | +209,390; two calls in both |
| Empty heads, 450,000 stipend | 1,002,040 | 1,046,242 | +44,202; ten calls, zero service in both |
| Correlated nine-failure ceiling case | 917,025 | 917,803 | +778; both exceed 600,000 |
| Correlated correctness control | 917,019 | 917,797 | +778; two calls in both |
| Healthy one child, first engine call | 1,344,544 | 1,344,642 | +98; both exceed 525,000 |
| Healthy five children, first engine call | 1,642,178 | 1,642,377 | +199; only one child served initially |
| Healthy ten children, first engine call | 1,662,131 | 1,662,330 | +199; only one child served initially |
| Ten-child idle route | 957,144 | 957,144 | unchanged; both exceed 300,000 |
| Gain-bearing five-fact journal | 2,346,231 | 2,346,723 | +492; existing ceiling still passes |

Sources: `/private/tmp/carry-scalar-direct-core.log:281-457` and
`/private/tmp/carry-empty-probe-original-harness.log:3-195`; focused results are
`/private/tmp/carry-empty-probe-corrected-parent.log:269-282` (hashes below).
The six unchanged failing test names are:

- `test_CorrelatedRealChildren_RevertMalformedAndZeroProgressAreVenueLocal`
- `test_GasTailCursor_RealEmptyHeadsEventuallyReachHealthyTail`
- `test_Gas_HealthyOneRealOwnerlessChild`
- `test_Gas_HealthyFiveRealOwnerlessChildren`
- `test_Gas_HealthyTenRealOwnerlessChildren`
- `test_Gas_TenChildrenIdleLiquidityServesWithoutVenueDrain`

The probe still pays the existing nested maxWithdraw read and adds a principal
read plus probe. The first possible journal-fact reservation remains 805,000 gas,
so skipping empty claims does not make healthy service fit 450,000. These are
source-level observations, not a decomposition of the measured increase:
**trace-level attribution was not established.** The experiment was discarded
without weakening any threshold or declaring the architecture gate green.

SHA256 evidence (full files; log hashes include their compiler output):

| Artifact | SHA256 |
|---|---|
| Original facet / canonical production | `d56dd5132002f308b71ae3fcd018c9321d8b712d122938df03ad956e7a23fc5a` |
| Retired candidate facet | `2a90c669de3da8dee7c7e76badc690ead9c47cdec05e6bc41c3a902e614ead8d` |
| Corrected `CarryEmptyChildProbe.t.sol` | `cb9c4c7d3176db9616accac45c0f9bfef01924b780dd215a0ff85506e256b40e` |
| Unchanged `CarryRedemptionGasHarness.t.sol` | `2192bc44167d47026e47ff09951fdde26ae48bf0bd0b7c624164141b84173141` |
| Scratch `foundry.toml` | `5ff25b6ad7d4d11a53cd02ac37a49dda3a0d592b108d8c9e450952d5694b68bd` |
| Baseline `carry-scalar-direct-core.log` | `d3d2612fa927ddceef09cc83f5f80c2f1a659a16c7c66e775081ce88436288d4` |
| Candidate `carry-empty-probe-original-harness.log` | `44c0ed031743400d56363140092712c1186162f99c44f68cba9333399b18ecda` |
| Focused `carry-empty-probe-corrected-parent.log` | `4a2786edb304c215c7f45af96024bd67f5fc0882b115cd6abe2e77aa45e4829d` |
| Retained `carry-empty-probe-retired.patch` | `9b9ca56c2591e374c928a665d62f8bc671334a7a6156b4349249c293ada98055` |
