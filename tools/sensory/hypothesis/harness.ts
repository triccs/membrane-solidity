// tools/sensory/hypothesis/harness.ts
//
// Agent E — hypothesis harness. Predicate runner over Agent D's sandbox action
// library. Mechanizes the sensory-systems loop (predict-first, attribution,
// no flake laundering) for the Membrane on-anvil sandbox.
//
// Ownership: this file + suites/*.json only. Imports D's action library by the
// signatures pinned in ../sandbox/CONTRACT-SANDBOX.md. The real module path is
// `../sandbox/actions.ts`; set SANDBOX_IMPL=<path> to point at a stub for
// harness self-testing (the module is loaded via dynamic import, so a missing
// real actions.ts does not break stub runs).
//
// Erasable-TS only (no enum/namespace/param-properties); ESM; node:sqlite.
//
// CLI:  node --experimental-strip-types harness.ts <suite.json> [--only id] [--list]
//
// Env overrides (used by the stub self-test; production leaves them unset):
//   SANDBOX_IMPL   path to an alternate action-library module
//   HYP_DB         path to the sqlite db          (default ../graph.db)
//   HYP_RUNS       path to the runs/ output dir    (default ./runs)
//   HYP_NO_DB=1    skip the db insert entirely
//   HYP_TRACE_FUZZ if set, print the generated fuzz sequence as JSON and exit
//                  (used to prove same-seed determinism)

import { DatabaseSync } from "node:sqlite";
import { readFileSync, mkdirSync, appendFileSync, existsSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { dirname, resolve, isAbsolute } from "node:path";

const HERE = dirname(fileURLToPath(import.meta.url));
const DEFAULT_OWNER =
  process.env.SANDBOX_OWNER ?? "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";

// ---------------------------------------------------------------------------
// Types (erasable)
// ---------------------------------------------------------------------------

type Json = any;

type ActionStep = { do: string; args: Json };

type Predicate = {
  path: string;
  op: "exists" | "absent" | "eq" | "lt" | "gt" | "approx" | "reverts";
  value?: string;
  rel?: number; // for approx; default 1e-6
};

type FuzzTemplate = { do: string; args: Json; weight?: number };
type FuzzSpec = { seed: number; steps: number; actions: FuzzTemplate[] };

type Hypothesis = {
  id: string;
  predict: string;
  basis?: string;
  pending?: string;
  actions?: ActionStep[];
  predicates?: Predicate[];
  positionRef?: { positionId: string; owner?: string };
  fuzz?: FuzzSpec;
};

type Suite = { suite: string; hypotheses: Hypothesis[] };

// ---------------------------------------------------------------------------
// Ne18 shorthand normalization
// ---------------------------------------------------------------------------
// "10e18" -> "10000000000000000000", "83.2e16" -> "832000000000000000".
// Plain strings ("WETH", "0xabc…") pass through untouched.

const NE_RE = /^(\d+)(?:\.(\d+))?e(\d+)$/i;

function normNe(s: string): string {
  const m = NE_RE.exec(s.trim());
  if (!m) return s;
  const intPart = m[1];
  const fracPart = m[2] ?? "";
  const exp = parseInt(m[3], 10);
  const digits = intPart + fracPart;
  const shift = exp - fracPart.length;
  const v = BigInt(digits.replace(/^0+(?=\d)/, ""));
  if (shift >= 0) return (v * 10n ** BigInt(shift)).toString();
  const div = 10n ** BigInt(-shift);
  if (v % div !== 0n)
    throw new Error(`Ne18 normalization yields a non-integer for "${s}"`);
  return (v / div).toString();
}

// ---------------------------------------------------------------------------
// Path evaluation:  $4.events[?name=X].args  /  positionState.collateral[0].amount
// ---------------------------------------------------------------------------

type Seg =
  | { t: "key"; k: string }
  | { t: "idx"; i: number }
  | { t: "filter"; k: string; v: string };

function parsePath(p: string): Seg[] {
  const segs: Seg[] = [];
  const re =
    /(\$[\w]+|[A-Za-z_][\w]*)|\[(\d+)\]|\[\?([^=\]]+)=([^\]]*)\]|\./g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(p)) !== null) {
    if (m[1] !== undefined) segs.push({ t: "key", k: m[1] });
    else if (m[2] !== undefined) segs.push({ t: "idx", i: parseInt(m[2], 10) });
    else if (m[3] !== undefined)
      segs.push({ t: "filter", k: m[3].trim(), v: m[4].trim() });
    // "." matches -> separator, nothing to push
  }
  return segs;
}

function getField(el: Json, dotted: string): Json {
  let cur = el;
  for (const part of dotted.split(".")) {
    if (cur == null) return undefined;
    cur = cur[part];
  }
  return cur;
}

function evalPath(ctx: Json, p: string): Json {
  const segs = parsePath(p);
  let cur: Json = ctx;
  for (const s of segs) {
    if (cur == null) return undefined;
    if (s.t === "key") {
      const key = s.k.startsWith("$") ? s.k.slice(1) : s.k;
      cur = cur[key];
    } else if (s.t === "idx") {
      cur = Array.isArray(cur) ? cur[s.i] : undefined;
    } else if (s.t === "filter") {
      if (!Array.isArray(cur)) return undefined;
      cur = cur.filter((e: Json) => String(getField(e, s.k)) === s.v);
    }
  }
  return cur;
}

// ---------------------------------------------------------------------------
// Reference + Ne resolution over action args
// ---------------------------------------------------------------------------

function resolveValue(v: Json, stepsCtx: Json): Json {
  if (typeof v === "string") {
    if (v.startsWith("$")) return evalPath(stepsCtx, v);
    return normNe(v);
  }
  if (Array.isArray(v)) return v.map((x) => resolveValue(x, stepsCtx));
  if (v && typeof v === "object") {
    const out: Json = {};
    for (const k of Object.keys(v)) out[k] = resolveValue(v[k], stepsCtx);
    return out;
  }
  return v;
}

// ---------------------------------------------------------------------------
// Predicate comparison helpers
// ---------------------------------------------------------------------------

function isNumericStr(s: Json): boolean {
  return typeof s === "string" ? /^-?\d+$/.test(s) : typeof s === "number";
}

function toBig(x: Json): bigint {
  return typeof x === "bigint" ? x : BigInt(String(x));
}

function reprOf(v: Json): string {
  if (v === undefined) return "undefined";
  if (v === null) return "null";
  if (Array.isArray(v)) return `[len=${v.length}]`;
  if (typeof v === "object") {
    if ("revert" in v) return `{revert:${v.revert}}`;
    return JSON.stringify(v).slice(0, 120);
  }
  return String(v);
}

function absBig(a: bigint): bigint {
  return a < 0n ? -a : a;
}

function evalPredicate(
  pred: Predicate,
  ctx: Json,
): { pass: boolean; observed: string } {
  // reverts: resolve the target, accept a raw revert string or an object with .revert
  if (pred.op === "reverts") {
    let obs = pred.path ? evalPath(ctx, pred.path) : ctx.revert;
    if (obs && typeof obs === "object" && "revert" in obs) obs = obs.revert;
    const revStr = obs == null ? null : String(obs);
    const want = pred.value ?? "";
    const name = revStr ? revStr.split("(")[0].trim() : "";
    const pass =
      revStr != null &&
      (name === want || revStr === want || revStr.includes(want));
    return { pass, observed: revStr == null ? "no-revert" : revStr };
  }

  const obs = evalPath(ctx, pred.path);

  if (pred.op === "exists") {
    const pass = Array.isArray(obs) ? obs.length > 0 : obs != null;
    return { pass, observed: reprOf(obs) };
  }
  if (pred.op === "absent") {
    const pass = Array.isArray(obs) ? obs.length === 0 : obs == null;
    return { pass, observed: reprOf(obs) };
  }

  // Resolve the comparison target. A `$N.field` value is resolved against the
  // same step context as `path`, so cross-step comparisons — before/after
  // conservation, round-trip zero-drift, "fee scaled but debt-cleared flat" —
  // work. A literal is Ne-normalized as before. (reverts handles its own value
  // above; this governs eq/lt/gt/approx only.)
  let want: Json;
  if (pred.value === undefined) {
    want = undefined;
  } else if (typeof pred.value === "string" && pred.value.startsWith("$")) {
    const resolved = evalPath(ctx, pred.value);
    want = resolved == null ? resolved : normNe(String(resolved));
  } else {
    want = normNe(String(pred.value));
  }

  if (pred.op === "eq") {
    let pass: boolean;
    if (isNumericStr(obs) && isNumericStr(want)) pass = toBig(obs) === toBig(want);
    else pass = String(obs) === String(want);
    return { pass, observed: reprOf(obs) };
  }
  if (pred.op === "lt" || pred.op === "gt") {
    if (!isNumericStr(obs) || !isNumericStr(want))
      return { pass: false, observed: `${reprOf(obs)} (non-numeric)` };
    const a = toBig(obs);
    const b = toBig(want);
    return { pass: pred.op === "lt" ? a < b : a > b, observed: reprOf(obs) };
  }
  if (pred.op === "approx") {
    if (!isNumericStr(obs) || !isNumericStr(want))
      return { pass: false, observed: `${reprOf(obs)} (non-numeric)` };
    const a = toBig(obs);
    const b = toBig(want);
    const rel = pred.rel ?? 1e-6;
    // allowed = |b| * rel ; scale rel by 1e9 to stay in integer land
    const relScaled = BigInt(Math.max(1, Math.round(rel * 1e9)));
    const allowed = (absBig(b) * relScaled) / 1_000_000_000n;
    const pass = absBig(a - b) <= allowed;
    return { pass, observed: `${reprOf(obs)} (±${allowed} of ${b})` };
  }
  return { pass: false, observed: `unknown-op:${pred.op}` };
}

// ---------------------------------------------------------------------------
// Deterministic PRNG (mulberry32) + fuzz sequence generation
// ---------------------------------------------------------------------------

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return function () {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randBig(lo: string, hi: string, rng: () => number): string {
  let l = BigInt(normNe(lo));
  let h = BigInt(normNe(hi));
  if (h <= l) return l.toString();
  const span = h - l + 1n;
  const hiw = BigInt(Math.floor(rng() * 0x100000000));
  const low = BigInt(Math.floor(rng() * 0x100000000));
  const r = (hiw << 32n) | low;
  return (l + (r % span)).toString();
}

function weightedPick(pool: FuzzTemplate[], rng: () => number): number {
  const weights = pool.map((t) => (t.weight && t.weight > 0 ? t.weight : 1));
  const total = weights.reduce((a, b) => a + b, 0);
  let r = rng() * total;
  for (let i = 0; i < pool.length; i++) {
    r -= weights[i];
    if (r < 0) return i;
  }
  return pool.length - 1;
}

// A generated step carries `do`, concrete `args`, and a symbolic position index
// (`posIndex`) when the template referenced "$pos"; the executor maps posIndex
// to a real position id created earlier in the run.
type GenStep = { do: string; args: Json; posIndex: number | null };

function needsPosition(doName: string): boolean {
  return (
    doName === "borrow" ||
    doName === "repay" ||
    doName === "withdraw" ||
    doName === "runLiquidation"
  );
}

function instantiateArgs(
  raw: Json,
  rng: () => number,
  posCount: number,
): { args: Json; posIndex: number | null } {
  let posIndex: number | null = null;
  function walk(v: Json): Json {
    if (typeof v === "string") {
      if (v === "$pos") {
        posIndex = posCount > 0 ? Math.floor(rng() * posCount) : 0;
        return { __pos: posIndex };
      }
      return normNe(v);
    }
    if (Array.isArray(v)) return v.map(walk);
    if (v && typeof v === "object") {
      if (Array.isArray(v.rand) && v.rand.length === 2)
        return randBig(String(v.rand[0]), String(v.rand[1]), rng);
      const out: Json = {};
      for (const k of Object.keys(v)) out[k] = walk(v[k]);
      return out;
    }
    return v;
  }
  const args = walk(raw);
  return { args, posIndex };
}

function genFuzz(fuzz: FuzzSpec): GenStep[] {
  const rng = mulberry32(fuzz.seed >>> 0);
  const pool = fuzz.actions;
  const depositIdx = pool.findIndex((t) => t.do === "deposit");
  const seq: GenStep[] = [];
  let posCount = 0;
  for (let step = 0; step < fuzz.steps; step++) {
    let pick = weightedPick(pool, rng);
    // Bootstrap / repair: if no position exists yet but the chosen action needs
    // one, force a deposit (deterministically, no extra rng draw).
    if (posCount === 0 && (needsPosition(pool[pick].do) || step === 0)) {
      if (depositIdx >= 0) pick = depositIdx;
    }
    const tmpl = pool[pick];
    const { args, posIndex } = instantiateArgs(tmpl.args, rng, posCount);
    if (tmpl.do === "deposit") posCount++;
    seq.push({ do: tmpl.do, args, posIndex });
  }
  return seq;
}

// ---------------------------------------------------------------------------
// Named invariant checkers (fuzz suites reference them via  path "inv:<name>")
// ---------------------------------------------------------------------------
// Each takes the collected fuzz world snapshot and returns pass + a short
// observed string. Only invariants the protocol actually claims live here
// (basis is cited in the suite JSON, not in code).

type PosSnap = { id: string; owner: string; state: Json };
type FuzzWorld = {
  positions: PosSnap[];
  cdtSupply: string | null;
  lastAction: string;
  lastPos: PosSnap | null;
  lastBorrowAmount: string | null;
  supplyBefore: string | null;
};

function invSolvencyAfterBorrow(w: FuzzWorld): { pass: boolean; observed: string } {
  // Cdp.sol:1488 / :4086-4088: a SUCCESSFUL increaseDebt|withdraw leaves the
  // position solvent (currentLtv <= avgMaxLtv). Price moves & warps may break
  // it legitimately, so only assert right after a borrow/withdraw.
  if (
    (w.lastAction !== "borrow" && w.lastAction !== "withdraw") ||
    !w.lastPos
  )
    return { pass: true, observed: "n/a (last action not borrow/withdraw)" };
  const s = w.lastPos.state;
  if (!s) return { pass: true, observed: "n/a (no state)" };
  if (s.timer && s.timer.active)
    return { pass: true, observed: "n/a (timer active)" };
  const cur = s.currentLtv;
  const max = s.avgMaxLtv;
  if (cur == null || max == null)
    return { pass: true, observed: "n/a (ltv unobservable)" };
  const pass = toBig(cur) <= toBig(max);
  return { pass, observed: `currentLtv=${cur} avgMaxLtv=${max}` };
}

function invMintParity(w: FuzzWorld): { pass: boolean; observed: string } {
  // Debt.sol:283/286 + Cdp.sol:1508: a successful borrow mints exactly `amount`
  // CDT (totalSupply delta == amount). Principal-only; interest mints nothing.
  if (w.lastAction !== "borrow" || w.lastBorrowAmount == null)
    return { pass: true, observed: "n/a (last action not borrow)" };
  if (w.cdtSupply == null || w.supplyBefore == null)
    return { pass: true, observed: "unobservable (no CDT totalSupply sensor)" };
  const delta = toBig(w.cdtSupply) - toBig(w.supplyBefore);
  const pass = delta === toBig(w.lastBorrowAmount);
  return {
    pass,
    observed: `supplyDelta=${delta} borrowAmount=${w.lastBorrowAmount}`,
  };
}

function invNoDebtWithoutCollateral(w: FuzzWorld): {
  pass: boolean;
  observed: string;
} {
  // A solvent (healthy) position with debt > 0 must hold some collateral
  // (follows from Cdp.sol:4078-4086 collateral-backed solvency). Positions in a
  // post-wipeout bad-debt state are unhealthy by construction and excluded —
  // debt-without-collateral is exactly the bad-debt waterfall's domain.
  for (const p of w.positions) {
    const s = p.state;
    if (!s || s.debt == null) continue;
    if (s.healthy === false) continue;
    if (toBig(s.debt) > 0n) {
      const col = Array.isArray(s.collateral) ? s.collateral : [];
      const anyPositive = col.some(
        (c: Json) => c && c.amount != null && toBig(c.amount) > 0n,
      );
      if (!anyPositive)
        return {
          pass: false,
          observed: `position ${p.id} has debt=${s.debt} with zero collateral`,
        };
    }
  }
  return { pass: true, observed: `${w.positions.length} positions ok` };
}

const INVARIANTS: Record<
  string,
  (w: FuzzWorld) => { pass: boolean; observed: string }
> = {
  solvency: invSolvencyAfterBorrow,
  "mint-parity": invMintParity,
  "no-debt-without-collateral": invNoDebtWithoutCollateral,
};

// ---------------------------------------------------------------------------
// Impl loading
// ---------------------------------------------------------------------------

// Read-only view observations. These live in ../sandbox/observe.ts and are NOT
// re-exported by actions.ts, so they are routed to a separately-loaded
// observation module (OBS_IMPL). A `{"do":"<observation>"}` step runs the
// observation and its result is addressable as `$N` exactly like an action
// result; observations never mutate, so the runner does not snapshot around
// them (the outer per-hypothesis snapshot/revert already brackets the whole run).
const OBSERVATIONS = new Set([
  "debtBasket",
  "tokenTotalSupply",
  "tokenBalanceOf",
  "oracleGetPrice",
  "oracleIsPriceSafe",
  "viewCall",
]);

// Set in main() once the impl is loaded. When SANDBOX_IMPL is set, the override
// module carries the observations too (OBS_IMPL === impl); otherwise the real
// observe.ts module is imported.
let OBS_IMPL: Json = null;

async function loadImpl(): Promise<Json> {
  const override = process.env.SANDBOX_IMPL;
  const target = override
    ? isAbsolute(override)
      ? override
      : resolve(process.cwd(), override)
    : resolve(HERE, "../sandbox/actions.ts");
  const mod = await import(pathToFileURL(target).href);
  return mod.default ?? mod;
}

async function loadObsImpl(impl: Json): Promise<Json> {
  // Stubbable: with SANDBOX_IMPL set, observations resolve from the same
  // override module the actions came from.
  if (process.env.SANDBOX_IMPL) return impl;
  const target = resolve(HERE, "../sandbox/observe.ts");
  const mod = await import(pathToFileURL(target).href);
  return mod.default ?? mod;
}

async function callAction(impl: Json, doName: string, args: Json): Promise<Json> {
  const src = OBSERVATIONS.has(doName) ? OBS_IMPL ?? impl : impl;
  const fn = src[doName];
  if (typeof fn !== "function")
    throw new Error(`action library exports no "${doName}"`);
  return await fn(args);
}

async function tryPositionState(
  impl: Json,
  positionId: string,
  owner: string,
): Promise<Json> {
  if (typeof impl.positionState !== "function") return null;
  try {
    return await impl.positionState({ positionId, owner });
  } catch {
    return null;
  }
}

async function tryCdtSupply(impl: Json): Promise<string | null> {
  if (typeof impl.readStorage !== "function") return null;
  try {
    const r = await impl.readStorage({ contract: "CDT", slotOrVar: "totalSupply" });
    return r && r.value != null ? String(r.value) : null;
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// Single (non-fuzz) hypothesis run
// ---------------------------------------------------------------------------

type RunResult = {
  pass: boolean;
  observed: string;
  delta: string;
  txHashes: string[];
  revert: string | null;
};

function isRevert(res: Json): boolean {
  return (
    res &&
    typeof res === "object" &&
    (res.ok === false || (res.threw === true)) &&
    ("revert" in res || res.threw)
  );
}

async function runOnce(impl: Json, hyp: Hypothesis): Promise<RunResult> {
  const snap = await impl.snapshot();
  const stepsCtx: Json = {};
  const txHashes: string[] = [];
  const stepTrace: Json[] = [];
  let firstRevert: string | null = null;
  let lastPositionId: string | null = null;
  let lastOwner: string | null = null;

  try {
    const steps = hyp.actions ?? [];
    for (let i = 0; i < steps.length; i++) {
      const step = steps[i];
      const args = resolveValue(step.args, stepsCtx);
      // track position/owner for the trailing positionState fetch
      if (args && typeof args === "object") {
        if (args.owner) lastOwner = String(args.owner);
        if (args.positionId && String(args.positionId) !== "0")
          lastPositionId = String(args.positionId);
      }
      let res: Json;
      try {
        res = await callAction(impl, step.do, args);
      } catch (e) {
        res = { ok: false, threw: true, revert: String((e as Error).message ?? e) };
      }
      // Record the per-step outcome. Without this a truncated sequence is
      // undiagnosable after the fact: a predicate reads `$8.debt => undefined`
      // and there is no way to tell whether step 8 never ran, ran and returned
      // the wrong shape, or the protocol reverted at step 6 — three different
      // attributions (harness / authoring / code) that look identical in the
      // ledger. Observed exactly that on conversion-rate/h3.
      stepTrace.push({
        n: i + 1,
        do: String(step.do),
        ok: !(res && typeof res === "object" && (res.ok === false || res.threw)),
        ...(res && typeof res === "object" && res.revert
          ? { revert: String(res.revert).slice(0, 200) }
          : {}),
      });
      stepsCtx[String(i + 1)] = res;
      if (res && typeof res === "object") {
        if (res.txHash) txHashes.push(String(res.txHash));
        if (step.do === "deposit" && res.positionId != null)
          lastPositionId = String(res.positionId);
      }
      // a revert during actions is itself an observation: record & halt
      if (isRevert(res)) {
        firstRevert = res.revert != null ? String(res.revert) : "revert";
        break;
      }
    }

    // final positionState fetch (best effort)
    let posState: Json = null;
    let psId = lastPositionId;
    let psOwner = lastOwner ?? DEFAULT_OWNER;
    if (hyp.positionRef) {
      const ref = resolveValue(hyp.positionRef, stepsCtx);
      psId = ref.positionId != null ? String(ref.positionId) : psId;
      psOwner = ref.owner != null ? String(ref.owner) : psOwner;
    }
    if (psId != null) posState = await tryPositionState(impl, psId, psOwner);

    const ctx: Json = { ...stepsCtx, positionState: posState, revert: firstRevert };

    const preds = hyp.predicates ?? [];
    const parts: string[] = [];
    let allPass = true;
    let delta = "";
    for (const pred of preds) {
      const { pass, observed } = evalPredicate(pred, ctx);
      const tag = pred.value !== undefined ? ` ${pred.value}` : "";
      parts.push(
        `${pred.path} ${pred.op}${tag} => ${observed} [${pass ? "PASS" : "FAIL"}]`,
      );
      if (!pass && allPass) {
        allPass = false;
        delta = `${pred.path} ${pred.op}${tag}: observed ${observed}`;
      }
    }
    return {
      pass: allPass,
      observed: parts.join("; "),
      delta,
      txHashes,
      revert: firstRevert,
      steps: stepTrace,
      stepsRun: `${stepTrace.length}/${steps.length}`,
    };
  } finally {
    try {
      await impl.revertTo({ id: snap.id });
    } catch {
      /* best-effort snapshot restore */
    }
  }
}

// ---------------------------------------------------------------------------
// Fuzz hypothesis run
// ---------------------------------------------------------------------------

async function runFuzz(impl: Json, hyp: Hypothesis): Promise<RunResult> {
  const fuzz = hyp.fuzz as FuzzSpec;
  const seq = genFuzz(fuzz);
  const snap = await impl.snapshot();
  const txHashes: string[] = [];
  const createdIds: string[] = [];
  const createdOwners: Record<string, string> = {};
  let violation: string | null = null;
  let firstRevert: string | null = null;

  const invPreds = (hyp.predicates ?? []).filter((p) =>
    p.path.startsWith("inv:"),
  );

  try {
    for (let step = 0; step < seq.length && violation == null; step++) {
      const g = seq[step];
      // map __pos placeholders to a real created id
      const args = JSON.parse(JSON.stringify(g.args), (_k, v) => v);
      function mapPos(v: Json): Json {
        if (Array.isArray(v)) return v.map(mapPos);
        if (v && typeof v === "object") {
          if (typeof v.__pos === "number") {
            const idx = createdIds.length
              ? Math.min(v.__pos, createdIds.length - 1)
              : 0;
            return createdIds.length ? createdIds[idx] : "0";
          }
          const out: Json = {};
          for (const k of Object.keys(v)) out[k] = mapPos(v[k]);
          return out;
        }
        return v;
      }
      const finalArgs = mapPos(args);

      let res: Json;
      try {
        res = await callAction(impl, g.do, finalArgs);
      } catch (e) {
        res = { ok: false, threw: true, revert: String((e as Error).message ?? e) };
      }
      if (res && res.txHash) txHashes.push(String(res.txHash));
      if (g.do === "deposit" && res && res.positionId != null) {
        const id = String(res.positionId);
        if (!createdIds.includes(id)) createdIds.push(id);
        createdOwners[id] =
          finalArgs && finalArgs.owner ? String(finalArgs.owner) : DEFAULT_OWNER;
      }
      // reverts during fuzz are observations, not invariant violations — a
      // reverted mutating action simply leaves state unchanged; keep going.
      if (isRevert(res) && firstRevert == null)
        firstRevert = res.revert != null ? String(res.revert) : "revert";

      // collect world snapshot for the invariants
      const cdtSupply = await tryCdtSupply(impl);
      const positions: PosSnap[] = [];
      for (const id of createdIds) {
        const owner = createdOwners[id] ?? DEFAULT_OWNER;
        const state = await tryPositionState(impl, id, owner);
        positions.push({ id, owner, state });
      }
      let lastPos: PosSnap | null = null;
      if (needsPosition(g.do) || g.do === "deposit") {
        const targetId =
          g.do === "deposit" && res && res.positionId != null
            ? String(res.positionId)
            : finalArgs && finalArgs.positionId != null
              ? String(finalArgs.positionId)
              : null;
        lastPos = positions.find((p) => p.id === targetId) ?? null;
      }
      const world: FuzzWorld = {
        positions,
        cdtSupply,
        lastAction: g.do,
        lastPos,
        lastBorrowAmount:
          g.do === "borrow" &&
          res &&
          res.ok !== false &&
          finalArgs &&
          finalArgs.amount != null
            ? String(finalArgs.amount)
            : null,
        supplyBefore:
          g.do === "borrow" && res && res.stateDiff && res.stateDiff.cdtSupply
            ? String(res.stateDiff.cdtSupply.before)
            : null,
      };

      for (const pred of invPreds) {
        const name = pred.path.slice(4); // strip "inv:"
        const fn = INVARIANTS[name];
        if (!fn) {
          violation = `unknown invariant "${name}"`;
          break;
        }
        const { pass, observed } = fn(world);
        if (!pass) {
          violation = `step ${step + 1} (${g.do}) violated inv:${name} — ${observed}`;
          break;
        }
      }
    }

    const pass = violation == null;
    return {
      pass,
      observed: pass
        ? `${seq.length} steps, ${createdIds.length} positions, no invariant violated; firstRevert=${firstRevert ?? "none"}`
        : violation!,
      delta: pass ? "" : violation!,
      txHashes,
      revert: firstRevert,
    };
  } finally {
    try {
      await impl.revertTo({ id: snap.id });
    } catch {
      /* best-effort */
    }
  }
}

// ---------------------------------------------------------------------------
// Ledger record + db
// ---------------------------------------------------------------------------

function openDb(): DatabaseSync | null {
  if (process.env.HYP_NO_DB === "1") return null;
  const dbPath = process.env.HYP_DB ?? resolve(HERE, "../graph.db");
  if (!existsSync(dbPath) && !process.env.HYP_DB) return null;
  const db = new DatabaseSync(dbPath);
  // Table not defined in CONTRACT.md's DDL — created here (IF NOT EXISTS) with
  // a shape aligned to the ledger record. See report/DEVIATIONS.
  db.exec(`CREATE TABLE IF NOT EXISTS hypotheses(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    suite TEXT NOT NULL,
    hyp_id TEXT NOT NULL,
    target TEXT NOT NULL,
    predict TEXT,
    observed TEXT,
    delta TEXT,
    attributed TEXT,
    pass INTEGER,
    reproducible INTEGER,
    pending TEXT,
    basis TEXT,
    tx_hashes TEXT,
    ts TEXT NOT NULL,
    run_file TEXT
  );`);
  return db;
}

function insertRecord(db: DatabaseSync, suite: string, rec: Json, extra: Json) {
  const stmt = db.prepare(`INSERT INTO hypotheses
    (suite, hyp_id, target, predict, observed, delta, attributed, pass,
     reproducible, pending, basis, tx_hashes, ts, run_file)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`);
  stmt.run(
    suite,
    extra.hyp_id,
    rec.target,
    rec.predict ?? null,
    rec.observed ?? null,
    rec.delta ?? null,
    rec.attributed ?? "unattributed",
    rec.pass === true ? 1 : rec.pass === false ? 0 : null,
    rec.reproducible === undefined ? null : rec.reproducible ? 1 : 0,
    // `pending` may legitimately be a reason string OR bare `true`; SQLite
    // cannot bind a boolean, so coerce. A bare `true` also loses the reason,
    // which the discipline requires — flag it in the stored value rather than
    // silently writing NULL.
    typeof extra.pending === "string"
      ? extra.pending
      : extra.pending
        ? "pending (no reason recorded — suite should give one)"
        : null,
    extra.basis ?? null,
    JSON.stringify(rec.txHashes ?? []),
    rec.ts,
    extra.run_file ?? null,
  );
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

const OPS = new Set(["exists", "absent", "eq", "lt", "gt", "approx", "reverts"]);

function validateSuite(s: Json): Suite {
  if (!s || typeof s !== "object") throw new Error("suite is not an object");
  if (typeof s.suite !== "string") throw new Error("suite.suite must be a string");
  if (!Array.isArray(s.hypotheses))
    throw new Error("suite.hypotheses must be an array");
  const seen = new Set<string>();
  // Per-hypothesis validation is FAIL-SOFT: a malformed entry is quarantined
  // and reported, but does not abort the suite. Aborting was the wrong blast
  // radius — one `pending` hypothesis with a null `predict` blocked 7 valid
  // hypotheses from ever running, and the whole suite reported as a failure,
  // which reads identically to "the protocol is broken". Structural problems
  // that make the file unusable still throw (above).
  const valid: Json[] = [];
  const invalid: { id: string; error: string }[] = [];
  for (const h of s.hypotheses) {
    try {
      if (typeof h?.id !== "string") throw new Error("hypothesis.id must be a string");
      if (seen.has(h.id)) throw new Error(`duplicate hypothesis id "${h.id}"`);
      seen.add(h.id);
      // `pending` is checked BEFORE `predict`: a pending hypothesis is never
      // executed, so it cannot be required to carry a prediction.
      if (h.pending !== undefined) {
        if (typeof h.pending !== "string" && h.pending !== true)
          throw new Error(`hypothesis "${h.id}": pending must be a string reason (or true)`);
        valid.push(h);
        continue;
      }
      if (typeof h.predict !== "string")
        throw new Error(`hypothesis "${h.id}": predict must be a string`);
    if (h.fuzz) {
      if (typeof h.fuzz.seed !== "number" || typeof h.fuzz.steps !== "number")
        throw new Error(`hypothesis "${h.id}": fuzz needs numeric seed & steps`);
      if (!Array.isArray(h.fuzz.actions) || h.fuzz.actions.length === 0)
        throw new Error(`hypothesis "${h.id}": fuzz.actions must be non-empty`);
      if (!Array.isArray(h.predicates) || h.predicates.length === 0)
        throw new Error(`hypothesis "${h.id}": fuzz needs invariant predicates`);
    } else {
      if (!Array.isArray(h.actions))
        throw new Error(`hypothesis "${h.id}": actions must be an array`);
      if (!Array.isArray(h.predicates))
        throw new Error(`hypothesis "${h.id}": predicates must be an array`);
    }
      for (const p of h.predicates ?? []) {
        if (typeof p.path !== "string")
          throw new Error(`hypothesis "${h.id}": predicate.path must be a string`);
        if (!OPS.has(p.op))
          throw new Error(`hypothesis "${h.id}": bad predicate op "${p.op}"`);
      }
      valid.push(h);
    } catch (e: any) {
      invalid.push({ id: h?.id ?? "<no id>", error: String(e?.message ?? e) });
    }
  }
  if (invalid.length) {
    console.error(`\n${invalid.length} hypothesis/hypotheses QUARANTINED (malformed, not run):`);
    for (const bad of invalid) console.error(`  ! ${bad.id}: ${bad.error}`);
    console.error("");
  }
  return { ...(s as object), hypotheses: valid, invalid } as Suite;
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

function isoStamp(): string {
  return new Date().toISOString();
}

async function main() {
  const argv = process.argv.slice(2);
  const flags: Record<string, string | boolean> = {};
  let suitePath: string | null = null;
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--list") flags.list = true;
    else if (a === "--only") flags.only = argv[++i];
    else if (!a.startsWith("--")) suitePath = a;
  }
  if (!suitePath) {
    console.error(
      "usage: node --experimental-strip-types harness.ts <suite.json> [--only id] [--list]",
    );
    process.exit(2);
  }

  const suite = validateSuite(
    JSON.parse(readFileSync(resolve(process.cwd(), suitePath), "utf8")),
  );

  // --list: enumerate hypotheses, no world needed
  if (flags.list) {
    for (const h of suite.hypotheses) {
      const kind = h.pending ? "PENDING" : h.fuzz ? "fuzz" : "actions";
      console.log(
        `${h.id.padEnd(34)} [${kind}] ${h.predict}${h.pending ? `  (pending: ${h.pending})` : ""}`,
      );
    }
    process.exit(0);
  }

  // HYP_TRACE_FUZZ: print generated sequences deterministically and exit
  if (process.env.HYP_TRACE_FUZZ) {
    const out: Json = {};
    for (const h of suite.hypotheses) {
      if (h.fuzz && (!flags.only || flags.only === h.id))
        out[h.id] = genFuzz(h.fuzz);
    }
    console.log(JSON.stringify(out, null, 2));
    process.exit(0);
  }

  const chosen = suite.hypotheses.filter(
    (h) => !flags.only || flags.only === h.id,
  );

  const impl = await loadImpl();
  OBS_IMPL = await loadObsImpl(impl);
  if (typeof impl.initWorld === "function") {
    try {
      await impl.initWorld();
    } catch (e) {
      console.error(`initWorld failed: ${String((e as Error).message ?? e)}`);
      process.exit(3);
    }
  }

  mkdirSync(process.env.HYP_RUNS ?? resolve(HERE, "runs"), { recursive: true });
  const runsDir = process.env.HYP_RUNS ?? resolve(HERE, "runs");
  const fname = `${isoStamp().replace(/[:.]/g, "-")}-${suite.suite}.jsonl`;
  const runFile = resolve(runsDir, fname);

  const db = openDb();

  const rows: { id: string; status: string; delta: string }[] = [];
  let anyReproducibleFail = false;

  for (const h of chosen) {
    const target = `${suite.suite}/${h.id}`;
    if (h.pending) {
      // Two authoring conventions exist in the corpus: `pending: "<reason>"`
      // and `pending: true` alongside `pending_reason: "<reason>"`. Accept
      // both — the reason is what matters, and rejecting a suite over which
      // field carries it is the kind of brittleness that blocked 7 valid
      // hypotheses earlier in this session.
      const pendingReason: string =
        typeof h.pending === "string"
          ? h.pending
          : typeof h.pending_reason === "string"
            ? h.pending_reason
            : "pending (no reason recorded — suite should give one)";
      const rec: Json = {
        probe: "hypothesis",
        target,
        predict: h.predict,
        observed: "",
        delta: "",
        attributed: "pending",
        action: "",
        cost: 0,
        pass: null,
        pending: pendingReason,
        txHashes: [],
        ts: isoStamp(),
      };
      appendFileSync(runFile, JSON.stringify(rec) + "\n");
      if (db)
        insertRecord(db, suite.suite, rec, {
          hyp_id: h.id,
          pending: pendingReason,
          basis: h.basis,
          run_file: runFile,
        });
      rows.push({ id: h.id, status: "PENDING", delta: pendingReason });
      continue;
    }

    const runner = h.fuzz ? runFuzz : runOnce;
    const first = await runner(impl, h);
    let reproducible: boolean | undefined = undefined;
    if (!first.pass) {
      // rerun EXACTLY once to label reproducibility — never more (§ no flake laundering)
      const second = await runner(impl, h);
      reproducible = !second.pass;
      if (reproducible) anyReproducibleFail = true;
    }

    const rec: Json = {
      probe: "hypothesis",
      target,
      predict: h.predict,
      observed: first.observed,
      delta: first.delta,
      attributed: "unattributed",
      action: "",
      cost: 0,
      pass: first.pass,
      txHashes: first.txHashes,
      // step trace: which steps actually ran, and where a sequence stopped.
      // Without it a `$N.field => undefined` predicate failure is undiagnosable.
      steps: first.steps,
      stepsRun: first.stepsRun,
      revert: first.revert ?? null,
      ts: isoStamp(),
    };
    if (reproducible !== undefined) rec.reproducible = reproducible;

    appendFileSync(runFile, JSON.stringify(rec) + "\n");
    if (db)
      insertRecord(db, suite.suite, rec, {
        hyp_id: h.id,
        basis: h.basis,
        run_file: runFile,
      });

    const status = first.pass
      ? "PASS"
      : reproducible
        ? "FAIL(repro)"
        : "FAIL(flaky)";
    rows.push({ id: h.id, status, delta: first.pass ? "" : first.delta });
  }

  if (db) db.close();
  if (typeof impl.teardownWorld === "function") {
    try {
      await impl.teardownWorld();
    } catch {
      /* best-effort */
    }
  }

  // compact table
  const w = Math.max(...rows.map((r) => r.id.length), 4);
  console.log(`\nsuite: ${suite.suite}   run: ${runFile}`);
  console.log(`${"id".padEnd(w)}  status       delta`);
  console.log(`${"-".repeat(w)}  -----------  -----`);
  for (const r of rows) {
    console.log(`${r.id.padEnd(w)}  ${r.status.padEnd(11)}  ${r.delta}`);
  }
  const pass = rows.filter((r) => r.status === "PASS").length;
  const pend = rows.filter((r) => r.status === "PENDING").length;
  const fail = rows.length - pass - pend;
  console.log(`\n${pass} pass, ${fail} fail, ${pend} pending of ${rows.length}`);

  process.exit(anyReproducibleFail ? 1 : 0);
}

main().catch((e) => {
  console.error(e);
  process.exit(2);
});
