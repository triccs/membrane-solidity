// Chain table store: the live pullers' outputs under data/chain/<event>/, one JSONL table per pull plus a merged
// provenance.json (spec §8.1: every pulled value is block-pinned and traceable to its endpoint, code and commit).
//
//   writeChainTable(dir, name, rows, meta)  rows sorted by meta.sortKey, keys in a fixed order, bigint as decimal string;
//                                           <name>.jsonl, or <name>.jsonl.gz above CHAIN_GZIP_THRESHOLD_BYTES; merges
//                                           the table's entry into <dir>/provenance.json.
//   readChainTable(dir, name)               reads either form back; { verify: true } checks the provenance sha256.
//   canonicalCheck(client, blocks)          block hashes from two different endpoints; mismatches go into provenance.
//
// Provenance carries endpoint hosts only, never URLs (a keyed URL holds an API key).

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gunzipSync, gzipSync } from 'node:zlib';
import { createPublicPool, getBlockHeaders, hostOf, type FetchLike, type RpcClient, type RpcReport } from './rpc.ts';

/** <package>/ (src/sources/ → ../../). */
export const PACKAGE_ROOT = fileURLToPath(new URL('../../', import.meta.url));
export const CHAIN_DATA_ROOT = join(PACKAGE_ROOT, 'data', 'chain');
/** Tables whose JSONL text exceeds 1 MiB are written gzip-compressed (task rule for data/chain; a choice). */
export const CHAIN_GZIP_THRESHOLD_BYTES = 1024 * 1024;
export const PROVENANCE_FILE = 'provenance.json';
export const PROVENANCE_VERSION = 1;

const NAME_RE = /^[a-z0-9][a-z0-9_.-]*$/i;
const HOST_RE = /^[a-z0-9.-]+(:\d+)?$/i;

/** data/chain/<event> under `root` (default: the package's data/chain). */
export function chainDir(event: string, root: string = CHAIN_DATA_ROOT): string {
  if (!NAME_RE.test(event)) throw new Error(`chainStore: bad event name ${JSON.stringify(event)}`);
  return join(root, event);
}

export type ChainValue = null | boolean | number | string | bigint | readonly ChainValue[] | { readonly [k: string]: ChainValue };
export type ChainRow = Readonly<Record<string, ChainValue>>;

export interface CanonicalMismatch { block: number; hashes: Record<string, string | null> }
export interface CanonicalCheckResult { endpoints: string[]; blocks: number; mismatches: CanonicalMismatch[] }

export interface ChainTableMeta {
  /** Column(s) the rows are sorted by; the key must be unique unless allowDuplicateKeys. */
  sortKey: string | readonly string[];
  /** First and last block the table's values are pinned to. */
  blocks: { from: number; to: number };
  /** Puller module, package-relative (e.g. 'src/sources/pull/metamorpho.ts'). */
  puller: string;
  /** ISO time, passed in by the caller (no clock reads in the store). */
  created_at: string;
  /** client.stats() (or diffReport of two) for this table: endpoint hosts, request counts and cache hits come from it. */
  rpc?: RpcReport;
  /** Without `rpc`: hosts used, requests per host, cache hits. */
  endpoints?: readonly string[];
  requests?: Readonly<Record<string, number>>;
  cache_hits?: number;
  /** Fixed key order for every row (each row must have exactly these keys). Default: keys sorted. */
  columns?: readonly string[];
  allowDuplicateKeys?: boolean;
  /** Override for tests; default: `git rev-parse HEAD` of the package and whether src/ has uncommitted changes. */
  git?: { head: string | null; src_dirty: boolean | null };
  /**
   * Package-relative entry module whose import closure is digested into `src_sha256` (default
   * `src/sources/pull/run-<event>.ts` when it exists). The digest names the code that wrote the table even when the tree
   * is dirty (git_head alone cannot).
   */
  entry?: string;
  /** Override for tests: the source digest (null fields = not computed). */
  src?: SourceDigest;
  canonical?: CanonicalCheckResult;
  /** Proxy / bound / assumption labels that apply to the whole table (spec §7.1). */
  labels?: Readonly<Record<string, string>>;
  notes?: readonly string[];
  gzipThresholdBytes?: number;
}

export interface ChainTableEntry {
  file: string;
  rows: number;
  /** sha256 of the uncompressed JSONL text (the same whether or not it is gzipped). */
  sha256: string;
  bytes: number;
  gzip: boolean;
  sort_key: string[];
  blocks: { from: number; to: number };
  client_label: string | null;
  endpoints: string[];
  requests: Record<string, number>;
  cache_hits: number;
  cache_misses: number | null;
  puller: string;
  git_head: string | null;
  git_src_dirty: boolean | null;
  /** sha256 over the puller's source: the entry module's relative-import closure (sourceDigest). */
  src_sha256: string | null;
  src_entry: string | null;
  src_files: number | null;
  created_at: string;
  canonical: CanonicalCheckResult | null;
  labels: Record<string, string>;
  notes: string[];
}

export interface Provenance { version: number; event: string; tables: Record<string, ChainTableEntry> }

// ---------------------------------------------------------------------------------------------------------------
// Values, ordering
// ---------------------------------------------------------------------------------------------------------------

function normalize(v: unknown, path: string): unknown {
  if (v === null) return null;
  switch (typeof v) {
    case 'bigint': return v.toString();
    case 'number':
      if (!Number.isFinite(v)) throw new Error(`chainStore: ${path} is ${v}; write null for a missing value`);
      return Object.is(v, -0) ? 0 : v;
    case 'string': case 'boolean': return v;
    case 'undefined': throw new Error(`chainStore: ${path} is undefined; write null for a missing value (no silent defaults)`);
    case 'object': {
      if (Array.isArray(v)) return v.map((x, i) => normalize(x, `${path}[${i}]`));
      const proto = Object.getPrototypeOf(v);
      if (proto !== Object.prototype && proto !== null) throw new Error(`chainStore: ${path} is not a plain object`);
      const o = v as Record<string, unknown>;
      const out: Record<string, unknown> = {};
      for (const k of Object.keys(o).sort()) out[k] = normalize(o[k], `${path}.${k}`);
      return out;
    }
    default:
      throw new Error(`chainStore: ${path} has unsupported type ${typeof v}`);
  }
}

function rank(v: unknown): number {
  if (v === null || v === undefined) return 0;
  if (typeof v === 'boolean') return 1;
  if (typeof v === 'number' || typeof v === 'bigint') return 2;
  if (typeof v === 'string') return 3;
  return 4;
}

/** Total order: null < bool < number/bigint (exact) < string (code-unit order) < other (canonical JSON). */
export function compareValues(a: unknown, b: unknown): number {
  const ra = rank(a);
  const rb = rank(b);
  if (ra !== rb) return ra - rb;
  if (ra === 0) return 0;
  if (ra === 1) return Number(a) - Number(b);
  if (ra === 2) {
    const ai = typeof a === 'bigint' || Number.isInteger(a);
    const bi = typeof b === 'bigint' || Number.isInteger(b);
    if (ai && bi) {
      const x = BigInt(a as bigint | number);
      const y = BigInt(b as bigint | number);
      return x < y ? -1 : x > y ? 1 : 0;
    }
    const x = Number(a);
    const y = Number(b);
    return x < y ? -1 : x > y ? 1 : 0;
  }
  const x = ra === 3 ? (a as string) : JSON.stringify(normalize(a, 'key'));
  const y = ra === 3 ? (b as string) : JSON.stringify(normalize(b, 'key'));
  return x < y ? -1 : x > y ? 1 : 0;
}

function toHost(s: string): string {
  const h = s.includes('://') ? hostOf(s) : s;
  if (!HOST_RE.test(h)) throw new Error(`chainStore: ${JSON.stringify(h)} is not a host (provenance stores hosts only)`);
  return h.toLowerCase();
}

/** Counters accrued between two stats() reports of the same client (per-table attribution). */
export function diffReport(before: RpcReport, after: RpcReport): RpcReport {
  const prev = new Map(before.endpoints.map((e) => [e.host, e]));
  return {
    label: after.label,
    calls: after.calls - before.calls,
    endpoints: after.endpoints.map((e) => {
      const p = prev.get(e.host);
      if (!p) return { ...e };
      return {
        host: e.host, requests: e.requests - p.requests, posts: e.posts - p.posts, errors: e.errors - p.errors, retries: e.retries - p.retries,
        failovers: e.failovers - p.failovers, cooldowns: e.cooldowns - p.cooldowns, cache_hits: e.cache_hits - p.cache_hits,
        cache_misses: e.cache_misses - p.cache_misses,
      };
    }),
    cache: {
      enabled: after.cache.enabled, hits: after.cache.hits - before.cache.hits, misses: after.cache.misses - before.cache.misses,
      writes: after.cache.writes - before.cache.writes, uncacheable: after.cache.uncacheable - before.cache.uncacheable,
      errors_not_cached: after.cache.errors_not_cached - before.cache.errors_not_cached, write_errors: after.cache.write_errors - before.cache.write_errors,
    },
  };
}

/** git HEAD of the package and whether src/ differs from it; nulls when git is unavailable. */
export function gitInfo(pkgRoot: string = PACKAGE_ROOT): { head: string | null; src_dirty: boolean | null } {
  try {
    const head = execFileSync('git', ['-C', pkgRoot, 'rev-parse', 'HEAD'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    const status = execFileSync('git', ['-C', pkgRoot, 'status', '--porcelain', '--', 'src'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    return { head, src_dirty: status.trim().length > 0 };
  } catch {
    return { head: null, src_dirty: null };
  }
}

export interface SourceDigest { entry: string | null; sha256: string | null; files: number | null }

const IMPORT_RE = /(?:^|\n)\s*(?:import|export)\s[^'";]*?from\s+'(\.{1,2}\/[^']+)'/g;

/**
 * sha256 over the relative-import closure of `entry` (package-relative path): every reached file's package-relative path,
 * a NUL, its bytes, a NUL, in path order. Type-only imports count (they shape the code). Null fields when the entry is
 * missing. Identifies the code that wrote a table whether or not the tree is committed.
 */
export function sourceDigest(entry: string, pkgRoot: string = PACKAGE_ROOT): SourceDigest {
  const start = resolve(pkgRoot, entry);
  if (!existsSync(start)) return { entry, sha256: null, files: null };
  const seen = new Set<string>();
  const todo = [start];
  while (todo.length) {
    const f = todo.pop()!;
    if (seen.has(f)) continue;
    seen.add(f);
    const text = readFileSync(f, 'utf8');
    for (const m of text.matchAll(IMPORT_RE)) {
      const dep = resolve(dirname(f), m[1]!);
      if (existsSync(dep) && !seen.has(dep)) todo.push(dep);
    }
  }
  const files = [...seen].map((f) => relative(pkgRoot, f).split('\\').join('/')).sort();
  const h = createHash('sha256');
  for (const rel of files) {
    h.update(rel, 'utf8');
    h.update('\0');
    h.update(readFileSync(resolve(pkgRoot, rel)));
    h.update('\0');
  }
  return { entry, sha256: h.digest('hex'), files: files.length };
}

/**
 * Digests of every puller entry (src/sources/pull/run-*.ts) taken when this module is first imported, i.e. when the pull
 * process starts and loads its code: a source file edited while a long pull runs does not change what the running process
 * executes, so the provenance records the startup digest (writeChainTable uses it; sourceDigest reads files now).
 */
const STARTUP_DIGESTS: ReadonlyMap<string, SourceDigest> = (() => {
  const m = new Map<string, SourceDigest>();
  for (const e of ['e1', 'e3', 'e4']) {
    const entry = `src/sources/pull/run-${e}.ts`;
    try { m.set(entry, sourceDigest(entry)); } catch { /* digest computed at write time instead */ }
  }
  return m;
})();

/**
 * Per-table RPC attribution when several tables are built from shared reads: the sum of the stage reports that fed a
 * table (each stage = diffReport around its reads). A stage shared by several tables is counted in each of them.
 */
export function sumReports(reports: readonly RpcReport[]): RpcReport {
  if (reports.length === 0) throw new Error('chainStore: sumReports needs at least one report');
  const by = new Map<string, RpcReport['endpoints'][number]>();
  for (const r of reports) {
    for (const e of r.endpoints) {
      const p = by.get(e.host);
      if (!p) { by.set(e.host, { ...e }); continue; }
      by.set(e.host, {
        host: e.host, requests: p.requests + e.requests, posts: p.posts + e.posts, errors: p.errors + e.errors, retries: p.retries + e.retries,
        failovers: p.failovers + e.failovers, cooldowns: p.cooldowns + e.cooldowns, cache_hits: p.cache_hits + e.cache_hits,
        cache_misses: p.cache_misses + e.cache_misses,
      });
    }
  }
  const sum = (f: (c: RpcReport['cache']) => number) => reports.reduce((a, r) => a + f(r.cache), 0);
  return {
    label: reports[0]!.label, calls: reports.reduce((a, r) => a + r.calls, 0), endpoints: [...by.values()],
    cache: {
      enabled: reports.some((r) => r.cache.enabled), hits: sum((c) => c.hits), misses: sum((c) => c.misses), writes: sum((c) => c.writes),
      uncacheable: sum((c) => c.uncacheable), errors_not_cached: sum((c) => c.errors_not_cached), write_errors: sum((c) => c.write_errors),
    },
  };
}

function atomicWrite(path: string, data: string | Uint8Array) {
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, data);
  renameSync(tmp, path);
}

function sha256(text: string): string {
  return createHash('sha256').update(text, 'utf8').digest('hex');
}

// ---------------------------------------------------------------------------------------------------------------
// Write / read
// ---------------------------------------------------------------------------------------------------------------

/** The JSONL text and sorted rows exactly as writeChainTable would write them (no I/O). */
export function renderChainTable(rows: readonly ChainRow[], meta: Pick<ChainTableMeta, 'sortKey' | 'columns' | 'allowDuplicateKeys'>): { text: string; rows: number } {
  const keys = typeof meta.sortKey === 'string' ? [meta.sortKey] : [...meta.sortKey];
  if (keys.length === 0) throw new Error('chainStore: sortKey is empty');
  const cols = meta.columns ? [...meta.columns] : null;
  rows.forEach((r, i) => {
    for (const k of keys) if (!(k in r)) throw new Error(`chainStore: row ${i} has no sort key column ${k}`);
    if (cols) {
      const extra = Object.keys(r).filter((k) => !cols.includes(k));
      const missing = cols.filter((k) => !(k in r));
      if (extra.length || missing.length) throw new Error(`chainStore: row ${i} columns differ (extra ${extra.join(',') || '-'}; missing ${missing.join(',') || '-'})`);
    }
  });
  const cmpKey = (a: ChainRow, b: ChainRow) => {
    for (const k of keys) {
      const c = compareValues(a[k], b[k]);
      if (c !== 0) return c;
    }
    return 0;
  };
  const sorted = [...rows].sort(cmpKey);
  if (!meta.allowDuplicateKeys) {
    for (let i = 1; i < sorted.length; i++) {
      if (cmpKey(sorted[i - 1]!, sorted[i]!) === 0) {
        throw new Error(`chainStore: duplicate sort key (${keys.map((k) => `${k}=${JSON.stringify(normalize(sorted[i]![k], k))}`).join(', ')})`);
      }
    }
  }
  const lines = sorted.map((r, i) => {
    const order = cols ?? Object.keys(r).sort();
    const o: Record<string, unknown> = {};
    for (const k of order) o[k] = normalize(r[k], `row ${i}.${k}`);
    return JSON.stringify(o);
  });
  return { text: lines.length ? lines.join('\n') + '\n' : '', rows: lines.length };
}

function readProvenance(dir: string, event: string): Provenance {
  const p = join(dir, PROVENANCE_FILE);
  if (!existsSync(p)) return { version: PROVENANCE_VERSION, event, tables: {} };
  const x = JSON.parse(readFileSync(p, 'utf8')) as Provenance;
  if (x.version !== PROVENANCE_VERSION || typeof x.tables !== 'object') throw new Error(`chainStore: ${p} has an unknown format`);
  return x;
}

export function readChainProvenance(dir: string): Provenance | null {
  const p = join(dir, PROVENANCE_FILE);
  return existsSync(p) ? (JSON.parse(readFileSync(p, 'utf8')) as Provenance) : null;
}

/** Writes <dir>/<name>.jsonl[.gz] and merges its entry into <dir>/provenance.json. Returns the entry. */
export function writeChainTable(dir: string, name: string, rows: readonly ChainRow[], meta: ChainTableMeta): ChainTableEntry {
  if (!NAME_RE.test(name)) throw new Error(`chainStore: bad table name ${JSON.stringify(name)}`);
  if (!Number.isInteger(meta.blocks.from) || !Number.isInteger(meta.blocks.to) || meta.blocks.to < meta.blocks.from) {
    throw new Error(`chainStore: bad block range ${JSON.stringify(meta.blocks)}`);
  }
  if (!meta.created_at || Number.isNaN(Date.parse(meta.created_at))) throw new Error('chainStore: created_at must be an ISO time passed by the caller');
  if (!meta.puller || meta.puller.startsWith('/')) throw new Error('chainStore: puller must be a package-relative module path');
  const { text, rows: n } = renderChainTable(rows, meta);
  const threshold = meta.gzipThresholdBytes ?? CHAIN_GZIP_THRESHOLD_BYTES;
  const bytes = Buffer.byteLength(text, 'utf8');
  const gzip = bytes > threshold;
  const file = `${name}.jsonl${gzip ? '.gz' : ''}`;
  const other = join(dir, `${name}.jsonl${gzip ? '' : '.gz'}`);
  mkdirSync(dir, { recursive: true });
  atomicWrite(join(dir, file), gzip ? gzipSync(Buffer.from(text, 'utf8'), { level: 9 }) : text);
  if (existsSync(other)) rmSync(other);

  let endpoints: string[];
  let requests: Record<string, number>;
  let cacheHits: number;
  let cacheMisses: number | null = null;
  if (meta.rpc) {
    const used = meta.rpc.endpoints.filter((e) => e.requests > 0 || e.cache_hits > 0);
    endpoints = used.map((e) => toHost(e.host));
    requests = Object.fromEntries(used.map((e) => [toHost(e.host), e.requests]));
    cacheHits = meta.rpc.cache.hits;
    cacheMisses = meta.rpc.cache.misses;
  } else {
    endpoints = (meta.endpoints ?? []).map(toHost);
    requests = Object.fromEntries(Object.entries(meta.requests ?? {}).map(([h, v]) => [toHost(h), v]));
    cacheHits = meta.cache_hits ?? 0;
  }
  const git = meta.git ?? gitInfo();
  const eventName = dir.split(/[\\/]/).filter(Boolean).pop() ?? '';
  const entryPath = meta.entry ?? `src/sources/pull/run-${eventName}.ts`;
  const src = meta.src ?? STARTUP_DIGESTS.get(entryPath) ?? sourceDigest(entryPath);
  const entry: ChainTableEntry = {
    file, rows: n, sha256: sha256(text), bytes, gzip,
    sort_key: typeof meta.sortKey === 'string' ? [meta.sortKey] : [...meta.sortKey],
    blocks: { from: meta.blocks.from, to: meta.blocks.to },
    client_label: meta.rpc?.label ?? null,
    endpoints: [...new Set(endpoints)].sort(),
    requests: Object.fromEntries(Object.entries(requests).sort(([a], [b]) => (a < b ? -1 : 1))),
    cache_hits: cacheHits, cache_misses: cacheMisses,
    puller: meta.puller, git_head: git.head, git_src_dirty: git.src_dirty,
    src_sha256: src.sha256, src_entry: src.sha256 === null ? null : src.entry, src_files: src.files, created_at: meta.created_at,
    canonical: meta.canonical ? { endpoints: meta.canonical.endpoints.map(toHost), blocks: meta.canonical.blocks, mismatches: meta.canonical.mismatches } : null,
    labels: Object.fromEntries(Object.entries(meta.labels ?? {}).sort(([a], [b]) => (a < b ? -1 : 1))),
    notes: [...(meta.notes ?? [])],
  };
  const event = dir.split(/[\\/]/).filter(Boolean).pop() ?? '';
  const prov = readProvenance(dir, event);
  prov.tables[name] = entry;
  const ordered: Provenance = {
    version: PROVENANCE_VERSION, event: prov.event || event,
    tables: Object.fromEntries(Object.entries(prov.tables).sort(([a], [b]) => (a < b ? -1 : 1))),
  };
  atomicWrite(join(dir, PROVENANCE_FILE), JSON.stringify(normalize(ordered, 'provenance'), null, 2) + '\n');
  return entry;
}

/** Rows of <dir>/<name>.jsonl[.gz] (bigints come back as decimal strings). */
export function readChainTable(dir: string, name: string, opts: { verify?: boolean } = {}): Record<string, unknown>[] {
  if (!NAME_RE.test(name)) throw new Error(`chainStore: bad table name ${JSON.stringify(name)}`);
  const plain = join(dir, `${name}.jsonl`);
  const gz = join(dir, `${name}.jsonl.gz`);
  const hasPlain = existsSync(plain);
  const hasGz = existsSync(gz);
  if (hasPlain && hasGz) throw new Error(`chainStore: both ${name}.jsonl and ${name}.jsonl.gz exist in ${dir}`);
  if (!hasPlain && !hasGz) throw new Error(`chainStore: no table ${name} in ${dir}`);
  const text = hasGz ? gunzipSync(readFileSync(gz)).toString('utf8') : readFileSync(plain, 'utf8');
  if (opts.verify) {
    const prov = readChainProvenance(dir);
    const e = prov?.tables[name];
    if (!e) throw new Error(`chainStore: ${name} has no provenance entry in ${dir}`);
    if (e.sha256 !== sha256(text)) throw new Error(`chainStore: ${name} sha256 differs from provenance`);
  }
  return text.split('\n').filter((l) => l.length > 0).map((l) => JSON.parse(l) as Record<string, unknown>);
}

// ---------------------------------------------------------------------------------------------------------------
// Canonical-chain check
// ---------------------------------------------------------------------------------------------------------------

/**
 * Reads each block's hash from two different endpoints (the client's own endpoints first; for a single-endpoint client,
 * public pool endpoints are added) without the cache, and returns the blocks whose hashes differ or are missing on
 * either side. Throws when fewer than two endpoints answer.
 */
export async function canonicalCheck(c: RpcClient, blocks: readonly number[], opts: { fetch?: FetchLike; extra?: readonly RpcClient[] } = {}): Promise<CanonicalCheckResult> {
  const uniq = [...new Set(blocks)].sort((a, b) => a - b);
  const cands: RpcClient[] = [...c.endpoints(), ...(opts.extra ?? [])];
  const seen = new Set(cands.map((x) => x.hosts[0]));
  if (seen.size < 2) {
    for (const e of createPublicPool({ fetch: opts.fetch }).endpoints()) if (!seen.has(e.hosts[0])) { cands.push(e); seen.add(e.hosts[0]); }
  }
  const got: { host: string; headers: Map<number, { hash: string } | null> }[] = [];
  const errors: string[] = [];
  for (const cl of cands) {
    if (got.length === 2) break;
    const host = cl.hosts[0]!;
    if (got.some((g) => g.host === host)) continue;
    try {
      got.push({ host, headers: await getBlockHeaders(cl, uniq) });
    } catch (e) {
      errors.push(`${host}: ${(e as Error).message.slice(0, 120)}`);
    }
  }
  if (got.length < 2) throw new Error(`chainStore: canonicalCheck needs two endpoints; ${got.length} answered (${errors.join('; ')})`);
  const [a, b] = got as [typeof got[0], typeof got[0]];
  const mismatches: CanonicalMismatch[] = [];
  for (const n of uniq) {
    const ha = a.headers.get(n)?.hash ?? null;
    const hb = b.headers.get(n)?.hash ?? null;
    if (ha === null || hb === null || ha !== hb) mismatches.push({ block: n, hashes: { [a.host]: ha, [b.host]: hb } });
  }
  return { endpoints: [a.host, b.host], blocks: uniq.length, mismatches };
}
