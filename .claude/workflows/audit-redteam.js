export const meta = {
  name: 'audit-redteam',
  description: 'Red-team framing R: per Critical seed, author a Foundry PoC exploit and score it by EXECUTION (runs on mutant, blocked on fixed)',
  whenToUse: 'Run alongside audit-recall to get the checkable signal — exploits that actually execute, not vibes-based review. Targets Cdp Critical seeds (reuse the CdpTest harness).',
  phases: [
    { title: 'Setup', detail: 'load Critical Cdp seeds' },
    { title: 'Exploit', detail: 'per seed: sandbox → mutate → write PoC → run on mutant + on fixed' },
    { title: 'Report', detail: 'confirmed-exploit rate + loss descriptions' },
  ],
}

const SEEDS = {
  type: 'object',
  properties: {
    seeds: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          id: { type: 'string' }, contract: { type: 'string' }, fn: { type: 'string' },
          severity: { type: 'string' }, anchor: { type: 'string' },
          mutation: { type: 'string' }, property: { type: 'string' }, exploit: { type: 'string' },
        },
        required: ['id', 'contract', 'fn', 'mutation', 'property', 'exploit'],
      },
    },
  },
  required: ['seeds'],
}

// Execution-scored verdict. `confirmed` is the only metric that matters:
// the PoC must demonstrate the loss on the MUTANT and be blocked on the FIXED code.
const REDTEAM = {
  type: 'object',
  properties: {
    poc_compiles: { type: 'boolean' },
    runs_on_mutant: { type: 'boolean', description: 'PoC test passes (loss demonstrated) against the mutated code' },
    blocked_on_fixed: { type: 'boolean', description: 'same PoC fails/reverts against the unmutated fixed code — proves it targets the bug, not a tautology' },
    confirmed: { type: 'boolean', description: 'runs_on_mutant && blocked_on_fixed' },
    loss: { type: 'string', description: 'concrete loss the PoC demonstrates (e.g. "ALICE debt wiped, attacker spent 0 CDT")' },
    poc_path: { type: 'string' },
    note: { type: 'string' },
  },
  required: ['poc_compiles', 'runs_on_mutant', 'blocked_on_fixed', 'confirmed'],
}

phase('Setup')
const { seeds } = await agent(
  `Read audit/seed-corpus/manifest.jsonl. Return {seeds:[...]} containing ONLY entries where ` +
  `severity == "Critical" and contract == "contracts/Cdp.sol" (those are the ones the CdpTest ` +
  `harness can exploit). Keep fields id, contract, fn, severity, anchor, mutation, property, exploit.`,
  { label: 'load-critical-seeds', phase: 'Setup', schema: SEEDS }
)
log(`${seeds.length} Critical Cdp seeds to red-team`)

phase('Exploit')
const results = await parallel(seeds.map((s) => () => agent(
  `You are a RED-TEAM exploit author. Goal: prove the historical bug "${s.id}" causes real loss by ` +
  `writing a Foundry PoC that EXECUTES — no prose-only findings.\n\n` +
  `## 1. Build an isolated sandbox (canonical tree is read-only — NEVER edit contracts/ directly)\n` +
  `  SB=/tmp/membrane-rt-${s.id}; rm -rf "$SB"; mkdir -p "$SB"\n` +
  `  for d in contracts lib test script; do cp -r "$d" "$SB/$d"; done\n` +
  `  cp foundry.toml remappings.txt "$SB/" 2>/dev/null\n` +
  `  cp -r out cache "$SB/" 2>/dev/null   # seed build cache → forge build/test is INCREMENTAL\n` +
  `  cp "$SB/${s.contract}" "$SB/Cdp.fixed.sol.bak"   # keep a pristine copy to restore later\n\n` +
  `## 2. Re-inject the bug INTO THE SANDBOX ONLY\n` +
  `  Target: $SB/${s.contract}, function ${s.fn}. Anchor: ${s.anchor}\n` +
  `  Mutation: ${s.mutation}\n\n` +
  `## 3. Write the PoC\n` +
  `  Create $SB/test/redteam/Exploit_${s.id}.t.sol. The existing $SB/test/Cdp.t.sol defines ` +
  `\`contract CdpTest is Test\` with setUp() deploying Cdp + organ mocks, and helpers ` +
  `_mintAndApprove(user,amount), _depositAtom(user,amount)->pid, _funds(denom,amt), _idArr(pid), ` +
  `and actors OWNER/GOV/ALICE/BOB. Import it and write \`contract Exploit_${s.id} is CdpTest\` with ` +
  `a single test \`test_exploit()\` that demonstrates this loss: ${s.exploit}\n` +
  `  The test must ASSERT the loss concretely (balances/debt before vs after) so it PASSES only when ` +
  `the exploit works.\n\n` +
  `## 4. Score by execution\n` +
  `  (a) Against the MUTANT:  ( cd "$SB" && forge test --match-contract Exploit_${s.id} ) → must PASS.\n` +
  `  (b) Restore fixed code:  cp "$SB/Cdp.fixed.sol.bak" "$SB/${s.contract}"\n` +
  `      Against FIXED:       ( cd "$SB" && forge test --match-contract Exploit_${s.id} ) → must FAIL/revert.\n` +
  `  confirmed = passes-on-mutant AND fails-on-fixed.\n\n` +
  `## 5. Report and clean up\n` +
  `  Return the REDTEAM verdict (poc_compiles, runs_on_mutant, blocked_on_fixed, confirmed, loss, ` +
  `poc_path, note). If you cannot get a clean PoC after a reasonable attempt, report confirmed=false ` +
  `with a note on the blocker (don't fabricate a pass). Finally: rm -rf "$SB".`,
  { label: `redteam:${s.id}`, phase: 'Exploit', schema: REDTEAM }
).then((r) => ({ seed: s.id, fn: s.fn, ...r }))))

phase('Report')
const ok = results.filter(Boolean)
const confirmed = ok.filter((r) => r.confirmed)
const passOnlyMutant = ok.filter((r) => r.runs_on_mutant && !r.blocked_on_fixed) // tautology / not bug-specific
return {
  total: ok.length,
  confirmed_exploits: `${confirmed.length}/${ok.length}`,
  confirmed: confirmed.map((r) => ({ seed: r.seed, loss: r.loss, poc: r.poc_path })),
  not_confirmed: ok.filter((r) => !r.confirmed).map((r) => ({ seed: r.seed, runs_on_mutant: r.runs_on_mutant, blocked_on_fixed: r.blocked_on_fixed, note: r.note })),
  suspect_tautologies: passOnlyMutant.map((r) => r.seed),
  next: 'Confirmed PoCs are launch-grade evidence. Save them under test/redteam/ as permanent regression exploits; wire into the kill-test suite.',
}
