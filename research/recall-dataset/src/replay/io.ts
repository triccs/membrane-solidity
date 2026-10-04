// Table writers for the data release (spec §7.1 tables as CSV and JSONL) and source-commit reads for MANIFEST.json.
//
// Formatting rules (no silent defaults):
//   - null is written as an empty CSV cell and as JSON null (spec §7.1: a missing value is null, never zero);
//   - a non-finite number is refused (Infinity / NaN never reach a data file);
//   - non-integer numbers keep NUMBER_SIG_DIGITS significant digits in both formats (sub-cent below $1e9);
//   - arrays and objects are JSON in the CSV cell.
// Tables whose CSV or JSONL is estimated above GZIP_ABOVE_BYTES are written gzip-compressed (.csv.gz / .jsonl.gz) so the release
// stays small; gzip output is deterministic for the same rows (no timestamp in the header).

import { createWriteStream, mkdirSync, existsSync, readFileSync, rmSync } from 'node:fs';
import { createGzip } from 'node:zlib';
import { createHash } from 'node:crypto';
import { join, relative } from 'node:path';
import { Writable } from 'node:stream';
import { fileURLToPath } from 'node:url';

/** Significant digits kept for non-integer numbers. */
export const NUMBER_SIG_DIGITS = 12;
/** Tables whose CSV or JSONL is estimated above this many bytes are gzip-compressed (both files). */
export const GZIP_ABOVE_BYTES = 4 * 1024 * 1024;
/** Rows sampled (evenly spaced) to estimate a table's size. */
export const GZIP_ESTIMATE_SAMPLE = 200;

export const PKG_DIR: string = fileURLToPath(new URL('../../', import.meta.url));
export const DEFAULT_DATA_DIR: string = join(PKG_DIR, 'data');

export function fmtNum(x: number, where: string): number {
  if (!Number.isFinite(x)) throw new Error(`io: non-finite number in ${where}`);
  if (Number.isInteger(x)) return x;
  const r = parseFloat(x.toPrecision(NUMBER_SIG_DIGITS));
  return Object.is(r, -0) ? 0 : r;
}

function normalize(v: unknown, where: string): unknown {
  if (v === null || v === undefined) return null;
  if (typeof v === 'number') return fmtNum(v, where);
  if (typeof v === 'bigint') return v.toString();
  if (Array.isArray(v)) return v.map((x) => normalize(x, where));
  if (typeof v === 'object') {
    const o: Record<string, unknown> = {};
    for (const [k, x] of Object.entries(v as Record<string, unknown>)) o[k] = normalize(x, where);
    return o;
  }
  return v;
}

export function csvCell(v: unknown, where: string): string {
  const n = normalize(v, where);
  if (n === null) return '';
  let s: string;
  if (typeof n === 'object') s = JSON.stringify(n);
  else s = String(n);
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

export function csvLine(row: Record<string, unknown>, columns: readonly string[], where: string): string {
  return columns.map((c) => {
    if (!(c in row)) throw new Error(`io: ${where} row lacks column ${c}`);
    return csvCell(row[c], `${where}.${c}`);
  }).join(',');
}

export function jsonLine(row: Record<string, unknown>, columns: readonly string[], where: string): string {
  const o: Record<string, unknown> = {};
  for (const c of columns) {
    if (!(c in row)) throw new Error(`io: ${where} row lacks column ${c}`);
    o[c] = normalize(row[c], `${where}.${c}`);
  }
  return JSON.stringify(o);
}

export interface WrittenFile { path: string; bytes: number; sha256: string; gzip: boolean }
export interface TableWrite { name: string; rows: number; columns: readonly string[]; files: WrittenFile[] }

async function writeLines(path: string, lines: Iterable<string>, gzip: boolean): Promise<{ bytes: number; sha256: string }> {
  const hash = createHash('sha256');
  let bytes = 0;
  const out = createWriteStream(path);
  const tap = new Writable({
    write(chunk: Buffer, _enc, cb): void {
      hash.update(chunk);
      bytes += chunk.length;
      if (!out.write(chunk)) out.once('drain', () => cb());
      else cb();
    },
    final(cb): void { out.end(() => cb()); },
  });
  const sink: NodeJS.WritableStream = gzip ? createGzip({ level: 9 }) : tap;
  if (gzip) (sink as ReturnType<typeof createGzip>).pipe(tap);
  const done = new Promise<void>((res, rej) => { tap.on('finish', () => res()); tap.on('error', rej); out.on('error', rej); });
  let buf: string[] = [];
  let size = 0;
  const flush = async (): Promise<void> => {
    if (buf.length === 0) return;
    const chunk = buf.join('');
    buf = [];
    size = 0;
    if (!sink.write(chunk)) await new Promise<void>((r) => sink.once('drain', () => r()));
  };
  for (const l of lines) {
    buf.push(l, '\n');
    size += l.length + 1;
    if (size > 1 << 20) await flush();
  }
  await flush();
  sink.end();
  await done;
  return { bytes, sha256: hash.digest('hex') };
}

/** Estimated bytes of a table's larger file (CSV or JSONL): mean line length over an evenly spaced sample × rows. */
export function estimateTableBytes(columns: readonly string[], rows: readonly object[], name: string): number {
  if (rows.length === 0) return 0;
  const n = Math.min(rows.length, GZIP_ESTIMATE_SAMPLE);
  const stride = rows.length / n;
  let csv = 0;
  let js = 0;
  for (let i = 0; i < n; i++) {
    const r = rows[Math.floor(i * stride)] as Record<string, unknown>;
    csv += csvLine(r, columns, name).length + 1;
    js += jsonLine(r, columns, name).length + 1;
  }
  return (Math.max(csv, js) / n) * rows.length;
}

/** Write one table as <name>.csv and <name>.jsonl (gzip-compressed when either is estimated above GZIP_ABOVE_BYTES). */
export async function writeTable(outDir: string, name: string, columns: readonly string[], rows: readonly object[],
  opts: { gzip?: boolean } = {}): Promise<TableWrite> {
  mkdirSync(outDir, { recursive: true });
  // Remove this table's files from an earlier build (plain or gzip), so the directory holds one variant per table.
  for (const f of [`${name}.csv`, `${name}.csv.gz`, `${name}.jsonl`, `${name}.jsonl.gz`]) rmSync(join(outDir, f), { force: true });
  const gzip = opts.gzip ?? estimateTableBytes(columns, rows, name) > GZIP_ABOVE_BYTES;
  const ext = gzip ? '.gz' : '';
  const files: WrittenFile[] = [];
  const csvPath = join(outDir, `${name}.csv${ext}`);
  const csv = await writeLines(csvPath, (function* () {
    yield columns.join(',');
    for (const r of rows) yield csvLine(r as Record<string, unknown>, columns, name);
  })(), gzip);
  files.push({ path: relative(outDir, csvPath), ...csv, gzip });
  const jsonPath = join(outDir, `${name}.jsonl${ext}`);
  const js = await writeLines(jsonPath, (function* () {
    for (const r of rows) yield jsonLine(r as Record<string, unknown>, columns, name);
  })(), gzip);
  files.push({ path: relative(outDir, jsonPath), ...js, gzip });
  return { name, rows: rows.length, columns, files };
}

/** HEAD commit of a pinned .cache checkout (detached HEAD written by scripts/fetch-sources.sh), or null. */
export function cacheCommit(name: string, cacheDir: string = join(PKG_DIR, '.cache')): string | null {
  const head = join(cacheDir, name, '.git', 'HEAD');
  if (!existsSync(head)) return null;
  const s = readFileSync(head, 'utf8').trim();
  return /^[0-9a-f]{40}$/.test(s) ? s : null;
}

/** sha256 of a file's bytes. */
export function fileSha256(path: string): string {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}
