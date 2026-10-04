// Typed loaders for the owner's raw Oct 10 2025 pull (inputs/oct10/, PROVENANCE.md there): the files membrane-app's
// census (scripts/build-evidence.ts @ 28c674d) read from ~/Downloads/oct10_data, and the Morpho pull beside them.
// Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.1 table row 'Raw E1 pull', §8.2 'Validation gate 1', OQ-14.
//
// Loading a file:
//   1. reads it and checks its sha256 and data-row count against inputs/oct10/PROVENANCE.md (the delivered file is the
//      file used; a changed file fails loudly);
//   2. parses it as RFC 4180 CSV (quoted fields, "" escapes, CR LF or LF line ends: the owner's files are CR LF);
//   3. checks the header is exactly the column spec below (names and order), and every value is of its column's kind:
//      int (a safe integer), num (a finite decimal number), big (a decimal integer, parsed to bigint: every *_raw
//      column and every other uint amount, round id or answer), str, boolPy ('True' / 'False', Python csv) or
//      bool01 ('1' / '0');
//   4. returns typed, frozen rows (cached per path).
// No value is defaulted: an empty, NaN or unparsable cell throws.

import { createHash } from 'node:crypto';
import { readFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

/** research/recall-dataset/ (this file is src/sources/oct10.ts). */
const PKG_ROOT: string = fileURLToPath(new URL('../../', import.meta.url));
/** The committed owner delivery (README 'Pulling the chain inputs' does not apply: these files are not pulled here). */
export const OCT10_DIR: string = join(PKG_ROOT, 'inputs', 'oct10');
export const OCT10_PROVENANCE_FILE = 'PROVENANCE.md';

export const OCT10_FILES = {
  aave: 'aave_liquidations_enriched.csv',
  rounds: 'chainlink_rounds.csv',
  morpho: 'morpho_liquidations.csv',
} as const;
export type Oct10FileKey = keyof typeof OCT10_FILES;

// ---------------------------------------------------------------------------------------------------------------
// RFC 4180 CSV
// ---------------------------------------------------------------------------------------------------------------

/**
 * Parse CSV text (RFC 4180): fields separated by ',', records by CR LF or LF (a lone CR inside an unquoted field is
 * an error), a field in double quotes may hold ',', CR, LF and '""' (one '"'). One trailing line end at EOF is
 * allowed. A UTF-8 BOM is not stripped (none of the owner's files has one); a quote inside an unquoted field, text
 * after a closing quote, or an unterminated quote throws. Returns every record, header included.
 */
export function parseCsv(text: string): string[][] {
  const out: string[][] = [];
  let rec: string[] = [];
  let field = '';
  let i = 0;
  const n = text.length;
  let quoted = false; // the current field started with a quote
  let afterQuote = false; // the closing quote of a quoted field was read
  const endField = (): void => {
    rec.push(field);
    field = '';
    quoted = false;
    afterQuote = false;
  };
  const endRecord = (): void => {
    endField();
    out.push(rec);
    rec = [];
  };
  while (i < n) {
    const c = text[i]!;
    if (quoted && !afterQuote) {
      if (c === '"') {
        if (text[i + 1] === '"') { field += '"'; i += 2; continue; }
        afterQuote = true;
        i++;
        continue;
      }
      field += c;
      i++;
      continue;
    }
    if (c === ',') { endField(); i++; continue; }
    if (c === '\r') {
      if (text[i + 1] !== '\n') throw new Error(`csv: bare CR at offset ${i}`);
      endRecord();
      i += 2;
      continue;
    }
    if (c === '\n') { endRecord(); i++; continue; }
    if (afterQuote) throw new Error(`csv: text after a closing quote at offset ${i}`);
    if (c === '"') {
      if (field.length > 0) throw new Error(`csv: quote inside an unquoted field at offset ${i}`);
      quoted = true;
      i++;
      continue;
    }
    field += c;
    i++;
  }
  if (quoted && !afterQuote) throw new Error('csv: unterminated quoted field at EOF');
  // A final record without a line end (or an empty text) still counts; one trailing line end adds no empty record.
  if (field.length > 0 || rec.length > 0 || quoted) endRecord();
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Column kinds and specs
// ---------------------------------------------------------------------------------------------------------------

export type Oct10ColKind = 'int' | 'num' | 'big' | 'str' | 'boolPy' | 'bool01';

const INT_RE = /^-?\d+$/;
const NUM_RE = /^-?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?$/;

/** Parse one cell to its kind. Throws on anything else (no default, no NaN). */
export function parseCell(kind: Oct10ColKind, s: string, where: string): number | bigint | string | boolean {
  switch (kind) {
    case 'int': {
      if (!INT_RE.test(s)) throw new Error(`oct10: ${where} is not an integer: ${JSON.stringify(s)}`);
      const v = Number(s);
      if (!Number.isSafeInteger(v)) throw new Error(`oct10: ${where} is not a safe integer: ${s}`);
      return v;
    }
    case 'num': {
      if (!NUM_RE.test(s)) throw new Error(`oct10: ${where} is not a decimal number: ${JSON.stringify(s)}`);
      const v = Number(s);
      if (!Number.isFinite(v)) throw new Error(`oct10: ${where} is not finite: ${s}`);
      return v;
    }
    case 'big':
      if (!INT_RE.test(s)) throw new Error(`oct10: ${where} is not a decimal integer: ${JSON.stringify(s)}`);
      return BigInt(s);
    case 'str':
      if (s.length === 0) throw new Error(`oct10: ${where} is empty`);
      return s;
    case 'boolPy':
      if (s === 'True') return true;
      if (s === 'False') return false;
      throw new Error(`oct10: ${where} is not True/False: ${JSON.stringify(s)}`);
    case 'bool01':
      if (s === '1') return true;
      if (s === '0') return false;
      throw new Error(`oct10: ${where} is not 1/0: ${JSON.stringify(s)}`);
  }
}

/** aave_liquidations_enriched.csv: one Aave v3 LiquidationCall with the block N-1 account read (owner enrichment). */
export const OCT10_AAVE_COLUMNS = {
  chain: 'str', block_number: 'int', ts: 'int', tx_hash: 'str', log_index: 'int', collateral_asset: 'str',
  collateral_symbol: 'str', debt_asset: 'str', debt_symbol: 'str', user: 'str', debt_to_cover_raw: 'big',
  debt_to_cover_normalized: 'num', liquidated_collateral_raw: 'big', liquidated_collateral_normalized: 'num',
  liquidator: 'str', receive_atoken: 'boolPy', pre_debt_raw: 'big', pre_debt_normalized: 'num', pre_collateral_raw: 'big',
  pre_collateral_normalized: 'num', debt_fraction_repaid: 'num', collateral_fraction_seized: 'num', health_factor: 'num',
  total_collateral_base_usd: 'num', total_debt_base_usd: 'num', intra_block_seq: 'int', position_read_ok: 'boolPy',
} as const satisfies Record<string, Oct10ColKind>;

/** chainlink_rounds.csv: one AnswerUpdated round on mainnet (round_id = phase_id << 64 | agg_round_id, the proxy id). */
export const OCT10_ROUND_COLUMNS = {
  feed: 'str', round_id: 'big', updated_at_ts: 'int', block_number: 'int', answer: 'big', decimals: 'int',
  answer_float: 'num', agg_round_id: 'int', phase_id: 'int', aggregator: 'str', tx_hash: 'str', log_index: 'int',
} as const satisfies Record<string, Oct10ColKind>;

/** morpho_liquidations.csv: one Morpho Blue Liquidate with market params and the pre-liquidation position read. */
export const OCT10_MORPHO_COLUMNS = {
  chain: 'str', block_number: 'int', ts: 'int', tx_hash: 'str', log_index: 'int', market_id: 'str', caller: 'str',
  borrower: 'str', repaid_assets: 'big', repaid_assets_normalized: 'num', repaid_shares: 'big', seized_assets: 'big',
  seized_assets_normalized: 'num', bad_debt_assets: 'big', bad_debt_assets_normalized: 'num', bad_debt_shares: 'big',
  collateral_token: 'str', collateral_symbol: 'str', loan_token: 'str', loan_symbol: 'str', lltv: 'num', oracle: 'str',
  irm: 'str', pre_borrow_shares: 'big', pre_debt_assets_raw_preaccrual: 'big', pre_debt_assets_normalized_preaccrual: 'num',
  pre_collateral_raw: 'big', pre_collateral_normalized: 'num', debt_fraction_repaid: 'num', collateral_fraction_seized: 'num',
  full_liquidation: 'bool01', intra_block_seq: 'int', position_read_ok: 'bool01',
} as const satisfies Record<string, Oct10ColKind>;

type KindType<K extends Oct10ColKind> =
  K extends 'int' | 'num' ? number : K extends 'big' ? bigint : K extends 'str' ? string : boolean;
export type Oct10RowOf<S extends Record<string, Oct10ColKind>> = { readonly [C in keyof S]: KindType<S[C]> };

export type Oct10AaveRow = Oct10RowOf<typeof OCT10_AAVE_COLUMNS>;
export type Oct10RoundRow = Oct10RowOf<typeof OCT10_ROUND_COLUMNS>;
export type Oct10MorphoRow = Oct10RowOf<typeof OCT10_MORPHO_COLUMNS>;

const SPECS: { readonly [K in Oct10FileKey]: Record<string, Oct10ColKind> } = {
  aave: OCT10_AAVE_COLUMNS,
  rounds: OCT10_ROUND_COLUMNS,
  morpho: OCT10_MORPHO_COLUMNS,
};

// ---------------------------------------------------------------------------------------------------------------
// Provenance
// ---------------------------------------------------------------------------------------------------------------

export interface Oct10ProvenanceEntry { file: string; rows: number; sha256: string }

/**
 * The file table of PROVENANCE.md (`| \`file\` | rows | \`sha256\` | contents |`). Throws when a file of OCT10_FILES
 * is not listed exactly once.
 */
export function readOct10Provenance(dir: string = OCT10_DIR): Record<Oct10FileKey, Oct10ProvenanceEntry> {
  const md = readFileSync(join(dir, OCT10_PROVENANCE_FILE), 'utf8');
  const found = new Map<string, Oct10ProvenanceEntry>();
  for (const line of md.split(/\r?\n/)) {
    const m = /^\|\s*`([^`]+)`\s*\|\s*([\d,]+)\s*\|\s*`([0-9a-f]{64})`\s*\|/.exec(line);
    if (!m) continue;
    const file = m[1]!;
    if (found.has(file)) throw new Error(`oct10: ${OCT10_PROVENANCE_FILE} lists ${file} twice`);
    found.set(file, { file, rows: Number(m[2]!.replace(/,/g, '')), sha256: m[3]! });
  }
  const out = {} as Record<Oct10FileKey, Oct10ProvenanceEntry>;
  for (const [k, f] of Object.entries(OCT10_FILES) as [Oct10FileKey, string][]) {
    const e = found.get(f);
    if (!e) throw new Error(`oct10: ${OCT10_PROVENANCE_FILE} does not list ${f}`);
    out[k] = e;
  }
  return out;
}

export function sha256Hex(buf: Buffer | string): string {
  return createHash('sha256').update(buf).digest('hex');
}

// ---------------------------------------------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------------------------------------------

export interface Oct10LoadOptions {
  /** Directory holding the three CSVs and PROVENANCE.md (default inputs/oct10). */
  dir?: string;
  /** Check sha256 and row count against PROVENANCE.md (default true). */
  verify?: boolean;
}

export interface Oct10File {
  key: Oct10FileKey;
  path: string;
  /** The file as read, UTF-8 (what the census split itself; CR LF kept). */
  text: string;
  sha256: string;
  header: string[];
  /** Data records, header excluded, as parsed strings. */
  records: string[][];
}

const fileCache = new Map<string, Oct10File>();
const rowCache = new Map<string, readonly unknown[]>();

/** Read, verify and parse one file (cached per path and verify flag). */
export function readOct10File(key: Oct10FileKey, opts: Oct10LoadOptions = {}): Oct10File {
  const dir = opts.dir ?? OCT10_DIR;
  const verify = opts.verify ?? true;
  const path = join(dir, OCT10_FILES[key]);
  const ck = `${path}|${verify}`;
  const hit = fileCache.get(ck);
  if (hit) return hit;
  if (!existsSync(path)) throw new Error(`oct10: missing ${path} (the owner's raw pull, committed under inputs/oct10/)`);
  const buf = readFileSync(path);
  const sha = sha256Hex(buf);
  const text = buf.toString('utf8');
  const all = parseCsv(text);
  if (all.length === 0) throw new Error(`oct10: ${path} is empty`);
  const header = all[0]!;
  const records = all.slice(1);
  if (verify) {
    const prov = readOct10Provenance(dir)[key];
    if (prov.sha256 !== sha) throw new Error(`oct10: ${OCT10_FILES[key]} sha256 ${sha} != PROVENANCE.md ${prov.sha256}`);
    if (prov.rows !== records.length) throw new Error(`oct10: ${OCT10_FILES[key]} has ${records.length} rows, PROVENANCE.md says ${prov.rows}`);
  }
  const out: Oct10File = { key, path, text, sha256: sha, header, records };
  fileCache.set(ck, out);
  return out;
}

/** Check a parsed file against its column spec and type every row. Throws on the first deviation. */
export function typeOct10Rows<S extends Record<string, Oct10ColKind>>(file: string, spec: S, header: readonly string[],
  records: readonly (readonly string[])[]): Oct10RowOf<S>[] {
  const cols = Object.keys(spec);
  if (header.length !== cols.length || header.some((h, i) => h !== cols[i])) {
    throw new Error(`oct10: ${file} header ${JSON.stringify(header)} != spec ${JSON.stringify(cols)}`);
  }
  return records.map((rec, r) => {
    if (rec.length !== cols.length) throw new Error(`oct10: ${file} row ${r + 1} has ${rec.length} fields, header ${cols.length}`);
    const row: Record<string, unknown> = {};
    for (let i = 0; i < cols.length; i++) {
      const c = cols[i]!;
      row[c] = parseCell(spec[c]!, rec[i]!, `${file} row ${r + 1} column ${c}`);
    }
    return Object.freeze(row) as Oct10RowOf<S>;
  });
}

function loadRows<S extends Record<string, Oct10ColKind>>(key: Oct10FileKey, spec: S, opts: Oct10LoadOptions): readonly Oct10RowOf<S>[] {
  const f = readOct10File(key, opts);
  const ck = `${f.path}|${opts.verify ?? true}`;
  const hit = rowCache.get(ck);
  if (hit) return hit as readonly Oct10RowOf<S>[];
  const rows = Object.freeze(typeOct10Rows(OCT10_FILES[key], spec, f.header, f.records));
  rowCache.set(ck, rows);
  return rows;
}

export function loadOct10Aave(opts: Oct10LoadOptions = {}): readonly Oct10AaveRow[] {
  return loadRows('aave', OCT10_AAVE_COLUMNS, opts);
}

export function loadOct10Rounds(opts: Oct10LoadOptions = {}): readonly Oct10RoundRow[] {
  return loadRows('rounds', OCT10_ROUND_COLUMNS, opts);
}

export function loadOct10Morpho(opts: Oct10LoadOptions = {}): readonly Oct10MorphoRow[] {
  return loadRows('morpho', OCT10_MORPHO_COLUMNS, opts);
}

/** Every file's provenance as loaded (for reports and MANIFEST): path relative to the package, sha256, rows. */
export function oct10InputsSummary(opts: Oct10LoadOptions = {}): { file: string; sha256: string; rows: number; verified: boolean }[] {
  return (Object.keys(OCT10_FILES) as Oct10FileKey[]).map((k) => {
    const f = readOct10File(k, opts);
    return { file: `inputs/oct10/${OCT10_FILES[k]}`, sha256: f.sha256, rows: f.records.length, verified: opts.verify ?? true };
  });
}

/** Clear the caches (tests). */
export function clearOct10Cache(): void {
  fileCache.clear();
  rowCache.clear();
}

// Spec map for callers that walk every file (tests).
export const OCT10_SPECS = SPECS;
