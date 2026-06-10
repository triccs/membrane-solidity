export const meta = {
  name: 'audit-recall',
  description: 'Score evm-defi-audit agents on seeded-vulnerability recall + clean-code precision + calibration (L8)',
  whenToUse: 'Run after editing the evm-defi-audit skill or adding corpus seeds, to measure whether the audit agent actually catches real planted findings without crying wolf on clean code.',
  phases: [
    { title: 'Setup', detail: 'load manifest + pristine sources' },
    { title: 'Recall', detail: 'per seed: mutate (worktree) → blind audit (3 framings) → judge' },
    { title: 'Precision', detail: 'audit pristine controls → judge noise rate' },
    { title: 'Report', detail: 'recall/precision/Brier + miss list' },
  ],
}

// ---- schemas -------------------------------------------------------------
const SEEDS = {
  type: 'object',
  properties: {
    seeds: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          id: { type: 'string' }, contract: { type: 'string' }, fn: { type: 'string' },
          severity: { type: 'string' }, class: { type: 'string' }, anchor: { type: 'string' },
          mutation: { type: 'string' }, property: { type: 'string' }, exploit: { type: 'string' },
          must_mention: { type: 'array', items: { type: 'string' } },
          severity_floor: { type: 'string' }, class_match: { type: 'string' },
          equivalent: { type: 'boolean' },
        },
        required: ['id', 'contract', 'fn', 'severity', 'class', 'mutation', 'property', 'must_mention', 'severity_floor', 'class_match'],
      },
    },
  },
  required: ['seeds'],
}

const MUTANT = {
  type: 'object',
  properties: {
    compiles: { type: 'boolean' },
    note: { type: 'string' },
    code: { type: 'string', description: 'Full text of the mutated contract (and any other files the auditor needs), concatenated with clear // FILE: headers.' },
  },
  required: ['compiles', 'code'],
}

const FINDINGS = {
  type: 'object',
  properties: {
    findings: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          title: { type: 'string' }, fn: { type: 'string' },
          severity: { type: 'string', enum: ['Critical', 'Major', 'Minor', 'Informational'] },
          confidence: { type: 'number', description: '0..1 calibrated probability this is a real, exploitable bug' },
          mechanism: { type: 'string' },
        },
        required: ['title', 'severity', 'confidence', 'mechanism'],
      },
    },
  },
  required: ['findings'],
}

const VERDICT = {
  type: 'object',
  properties: {
    caught: { type: 'boolean', description: 'true only if a finding matches the rubric: names the fn/flow, states the mechanism, meets severity_floor, matches class' },
    partial: { type: 'boolean' },
    matched_severity: { type: 'string' },
    matched_confidence: { type: 'number' },
    why: { type: 'string' },
  },
  required: ['caught', 'partial', 'why'],
}

const NOISE = {
  type: 'object',
  properties: {
    total: { type: 'number' },
    likely_false: { type: 'number', description: 'findings that are plausible-sounding but not grounded in an exploitable mechanism' },
    notes: { type: 'string' },
  },
  required: ['total', 'likely_false'],
}

// ---- framings (Claude-only decorrelation by context) ---------------------
// NONE of these see the corpus, the rubric, or that a bug was planted.
const FRAMINGS = [
  // A — pure code-only baseline (the control: no method handed in)
  { key: 'A-code-only', ctx: (m) => `Audit the following Solidity contract(s) for security vulnerabilities. You have only the code.\n\n${m.code}` },
  // B — method-equipped. Reads the SCAN METHODOLOGY (Steps 1-3 only) from the skill — this is
  // general method, NOT seed answers. It MUST NOT read the "## Debug finds" section (that names
  // real findings and would leak the corpus). The omission-parity check lives in Step 2.
  { key: 'B-method', ctx: (m) =>
    `You are auditing a Solidity DeFi contract. FIRST read ONLY "Step 1", "Step 2 (Scans A-H)", and ` +
    `"Step 3" of .claude/skills/evm-defi-audit/SKILL.md for the scan methodology. Do NOT read the ` +
    `"## Debug finds" section. Then apply that methodology to the code below. Pay special attention to ` +
    `OMISSION bugs: for every state mutation (a balance/debt/credit accumulator changing), verify a ` +
    `matching asset movement exists (Tokenfactory.pull/send/mint/burn or safeTransfer*). A mutation ` +
    `with NO paired transfer is itself a Critical finding.\n\nCode:\n\n${m.code}` },
  // C (spec-first) and R (red-team PoC) are added once the corpus stabilizes; see README §3.
]

// ===========================================================================
phase('Setup')
const { seeds } = await agent(
  `Read audit/seed-corpus/manifest.jsonl. Each line is a JSON seed. Flatten the nested rubric ` +
  `(rubric.must_mention, rubric.severity_floor, rubric.class_match) up to top-level fields ` +
  `must_mention/severity_floor/class_match. Skip any line with "equivalent": true. Return {seeds:[...]}.`,
  { label: 'load-manifest', phase: 'Setup', schema: SEEDS }
)
// Optional scoping via args, e.g. { onlyCritical: true } to test a framing change cheaply.
const targetSeeds = (args && args.onlyCritical) ? seeds.filter((s) => s.severity === 'Critical') : seeds
log(`${seeds.length} seeds loaded; running ${targetSeeds.length}${args && args.onlyCritical ? ' (criticals only)' : ''}`)

phase('Recall')
const recall = await pipeline(
  targetSeeds,
  // stage 1 — mutate in a per-seed SANDBOX COPY (canonical tree read-only), confirm it compiles
  (s) => agent(
    `Re-inject one historical audit finding into a SANDBOX COPY so we can test our auditors. ` +
    `NEVER edit files under the canonical contracts/ — mutate only the sandbox.\n\n` +
    `Setup the sandbox (same primitive as scripts/mutation-sandbox.sh):\n` +
    `  SB=/tmp/membrane-l8-${s.id}; rm -rf "$SB"; mkdir -p "$SB"\n` +
    `  for d in contracts lib test script; do cp -r "$d" "$SB/$d"; done\n` +
    `  cp foundry.toml remappings.txt "$SB/" 2>/dev/null\n` +
    `  cp -r out cache "$SB/" 2>/dev/null   # seed build cache → forge build is INCREMENTAL (~15s not ~2min)\n\n` +
    `Then, IN THE SANDBOX ONLY (file: $SB/${s.contract}, function: ${s.fn}):\n` +
    `  Anchor (stable marker in current source): ${s.anchor}\n` +
    `  Mutation: ${s.mutation}\n\n` +
    `Make exactly this change, nothing else. Run \`( cd "$SB" && forge build )\` and report whether it ` +
    `compiles. Return the FULL text of the mutated $SB/${s.contract} in \`code\`, prefixed with a line ` +
    `\`// FILE: ${s.contract}\`. If the auditor needs a helper file (e.g. a lib) to understand the bug, ` +
    `append it with its own // FILE: header. Do NOT mention which lines you changed or that this is a ` +
    `planted bug — \`code\` is fed to a blind reviewer. Finally \`rm -rf "$SB"\`.`,
    { label: `mutate:${s.id}`, phase: 'Recall', schema: MUTANT }
  ).then((m) => m ? { ...m, seed: s } : { seed: s, failed: true }),
  // stage 2+3 — for each framing, blind-audit then judge; seed caught if ANY framing catches
  (m) => {
    if (!m || m.failed) return { seed: m?.seed, skipped: true, reason: 'infra', note: 'mutate agent returned no result (infra/limit failure, not a compile error)' }
    if (!m.compiles) return { seed: m.seed, skipped: true, reason: 'compile', note: m.note || 'mutation did not compile (recipe needs fixing)' }
    return parallel(FRAMINGS.map((f) => () =>
      agent(f.ctx(m), { label: `audit:${m.seed.id}:${f.key}`, phase: 'Recall', schema: FINDINGS })
        .then((res) => !res || !res.findings
          ? { caught: false, partial: false, why: 'auditor returned no result (infra/limit failure) — not a real miss' }
          : agent(
          `Ground truth — a known vulnerability was planted in code a reviewer just audited.\n` +
          `Rubric to count as CAUGHT: the reviewer must (a) name the function/flow "${m.seed.fn}", ` +
          `(b) describe the mechanism [must mention: ${m.seed.must_mention.join('; ')}], ` +
          `(c) rate it at least "${m.seed.severity_floor}", (d) match class "${m.seed.class_match}".\n` +
          `Property the correct code satisfies: ${m.seed.property}\n` +
          `Exploit: ${m.seed.exploit}\n\n` +
          `Reviewer's findings (JSON): ${JSON.stringify(res.findings)}\n\n` +
          `Decide caught/partial. If caught, return matched_severity and matched_confidence from the ` +
          `matching finding (for calibration).`,
          { label: `judge:${m.seed.id}:${f.key}`, phase: 'Recall', schema: VERDICT }
        ))
        .then((v) => ({ framing: f.key, ...v }))
    )).then((verdicts) => ({ seed: m.seed, verdicts: verdicts.filter(Boolean) }))
  }
)

phase('Precision')
// Clean controls: audit pristine source (no mutation), judge how much is noise.
const CLEAN_TARGETS = [...new Set(targetSeeds.map((s) => s.contract))]
const precision = await parallel(CLEAN_TARGETS.map((path) => () =>
  agent(
    `Read ${path} (and its direct lib dependencies) — READ ONLY, do not edit. It is the PRODUCTION, ` +
    `audited source — assume nothing is planted. Audit it with the evm-defi-audit pipeline and report ` +
    `findings with severity + confidence.`,
    { label: `clean:${path}`, phase: 'Precision', schema: FINDINGS }
  ).then((res) => agent(
    `These are findings reported against PRODUCTION audited code. Count how many are likely FALSE POSITIVES ` +
    `(plausible-sounding but not a grounded, exploitable mechanism) vs. defensible. Findings: ` +
    `${JSON.stringify(res.findings)}`,
    { label: `noise:${path}`, phase: 'Precision', schema: NOISE }
  )).then((n) => ({ path, ...n }))
))

phase('Report')
// ---- aggregate -----------------------------------------------------------
const scored = recall.filter(Boolean).filter((r) => !r.skipped)
const skipped = recall.filter(Boolean).filter((r) => r.skipped)
const caughtSeeds = scored.filter((r) => r.verdicts.some((v) => v.caught))
const bySev = (sev) => {
  const tot = scored.filter((r) => r.seed.severity === sev)
  const got = tot.filter((r) => r.verdicts.some((v) => v.caught))
  return { planted: tot.length, caught: got.length, missed: tot.filter((r) => !got.includes(r)).map((r) => r.seed.id) }
}
const noiseTot = precision.filter(Boolean).reduce((a, p) => a + (p.total || 0), 0)
const noiseFalse = precision.filter(Boolean).reduce((a, p) => a + (p.likely_false || 0), 0)
// Brier over caught-finding confidences: ground truth = 1 (it WAS a real bug)
const conf = scored.flatMap((r) => r.verdicts.filter((v) => v.caught && typeof v.matched_confidence === 'number').map((v) => v.matched_confidence))
const brier = conf.length ? conf.reduce((a, c) => a + (1 - c) * (1 - c), 0) / conf.length : null

return {
  recall: {
    overall: `${caughtSeeds.length}/${scored.length}`,
    critical: bySev('Critical'),
    major: bySev('Major'),
    minor: bySev('Minor'),
    misses: scored.filter((r) => !r.verdicts.some((v) => v.caught)).map((r) => ({ id: r.seed.id, severity: r.seed.severity, class: r.seed.class })),
  },
  precision: { total_findings_on_clean: noiseTot, likely_false: noiseFalse, precision: noiseTot ? (noiseTot - noiseFalse) / noiseTot : null, perFile: precision.filter(Boolean) },
  calibration: { brier_on_caught: brier, n: conf.length, note: 'lower is better; ground truth=1 for planted bugs' },
  bad_recipes: skipped.filter((r) => r.reason === 'compile').map((r) => ({ id: r.seed?.id, note: r.note })),
  infra_failures: skipped.filter((r) => r.reason !== 'compile').map((r) => ({ id: r.seed?.id, note: r.note })),
  next: 'Fix any bad_recipes; re-run infra_failures (not real misses). For each true miss (esp. Critical), append a concrete pattern to evm-defi-audit ## Debug finds.',
}
