# CS-3 φ and curator APR implementation

Work proceeds sequentially: φ, then APR payment and depth-weighted discovery.
Integration base: containment commit `3f6dc4a9`. The original φ and rate
worktrees are preserved. This record covers implementation verification, not a
whole-system audit.

## φ: redemption fee

The engine reads the Transmuter's live utilization fee once per walk, with a
30,000-gas cap. Its curve base is bounded to 50–500 bp; a failed quote uses
50 bp. Applying the 50 bp minimum to the **base** is the implementation
interpretation of T9/T13/T16 that preserves the ruled continuous linear taper:
`base × max(0, 1 − queueRate / avoidanceRate)`. There is no new fee setter.

The vault receives less CDT for the USDC actually delivered. Partial fills
prorate the withheld amount and round the fee down. The lender receives the
full served amount; unserved CDT remains reserved for its claim. A single
aggregated CDT transfer replenishes the Transmuter reserve, as required by T17.
It does not increase `undistributedFees` or tranche claims, and is not credited
to the curator's rate or discovery weight.

This paragraph records the completed φ checkpoint. The APR/depth stage below
subsequently changed `queueRate`, queue ordering, and φ to the same canonical
`declaredRate` key.

### Verification, 2026-09-08

The parent independently ran the focused suites: **91 passed, 0 failed,
0 skipped**. The final engine suite also passed with **10,000 fee-fuzz cases**.
Selector conformance, spec drift, and the local full-system deployment
simulation passed. A separate Sol reviewer checked the actual implementation.
The production-only size build compiled successfully and exited 1 solely for
the existing Cdp/LtvDisco/Transmuter EIP-170 failures. CuratorVault is 20,475
runtime bytes; RedemptionEngine is 7,198 bytes. No size override was added.

```sh
forge test --match-contract '^(RedemptionEngineTest|RedemptionEngineIntegrationTest|CuratorVaultTest|RealCuratorRevenueWiringTest)$' --threads 1 -vv
forge test --match-contract RedemptionEngineTest --fuzz-runs 10000 --threads 1 -vv
python3 scripts/check-selector-conformance.py --advisory
DRIFT_BASE=3f6dc4a9 bash specs/scripts/check_drift.sh
forge script script/DeployFullSystem.s.sol --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
```

The negative control copied the worktree to a disposable directory and restored
only the old `CuratorVault.serveRedemption` receipt rule:

```diff
- cdtKeep = served - floor(requestedFee * served / requested)
+ cdtKeep = min(served, cdtIn)
```

`test_Phi_PartialFillProratesWithholdingOnActualService` then failed with
300 CDT retained instead of the required 285 CDT (500 requested, 300 served,
5% fee). The negative run exited 1 with one failed test. Canonical source was
not mutated. The detector runs in ordinary `forge test`.

The cold real-Transmuter test covers its zero-utilization quote; it also checks
the actual reserve balance change and unchanged fee ledger. The broader
utilization curve is not reverified by this integration case. This work does
not claim full formal verification or close unrelated redemption gas defects.

Tracked-AUM routing increased `CuratorVault` creation bytecode enough for the
inheriting `RuleVaultFactory` runtime to reach 25,954 bytes. The factory now
creates one immutable init-code store in its constructor and copies the exact
stored bytes when deploying a vault. CREATE2 still executes from the factory,
so existing prediction, event, recognition, and deployed-code semantics remain
unchanged. Tests pin the store length and hash to
`type(CuratorVault).creationCode`, both factory runtimes below 24,576 bytes,
and factory initcode below 49,152 bytes. The measured production sizes are:
store 23,906 bytes; base factory 1,495-byte runtime / 25,600-byte initcode;
Rule factory 2,194-byte runtime / 26,393-byte initcode.

## APR/depth stage

The registry now orders each bounded bucket exactly by `(declaredRate,address)`;
both the redemption queue and φ read that declared APR key. The avoidance rate
is the floor-rounded, tracked-AUM-weighted average over the cheapest 9% of
redemption-exposed AUM, including a partial final vault. Divmod accumulation
retains multiplication remainders, and an inconsistent or zero fill holds the
last valid avoidance rate.

Each vault has a time-segmented APR allowance. The registry checkpoints before
declared-rate and tracked-AUM changes with denominator `1e18 * 365 days`, carries
the exact division remainder, and saturates at `uint256.max` without evaluating
an overflowing intermediate. A permissionless settlement checkpoints before
testing gain or arrears, so zero-gain and arrears-only calls preserve the elapsed
allowance horizon. `VaultLens.pendingProtocolPayment` displays arrears plus the
lesser of current gain and the live accrued allowance.

Owner ruling 2026-09-08: unused allowance carries forward after a positive-gain
settlement. Settlement consumes exactly `min(checkpointed allowance, gain)` when
that gain is recognized, before gathering liquidity. Any unfunded part becomes
`owedProtocol`, so the same allowance cannot be charged twice. The exact
division remainder is unchanged. Zero-gain and arrears-only calls consume no
allowance, and an outer transaction revert rolls consumption back atomically.
The lens uses the same arrears-plus-capped-gain expression as execution.
