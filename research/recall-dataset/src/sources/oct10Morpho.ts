// Loader for the owner's raw Oct 10 Morpho pull: inputs/oct10/morpho_liquidations.csv (spec §8.1 (c) "Morpho per-event
// rows", OQ-14; inputs/oct10/PROVENANCE.md). One row per Morpho Blue `Liquidate` log on Base and mainnet, with the
// market params and the borrower's position read before the log.
//
// The file is verified, not trusted: its sha256 must equal the one PROVENANCE.md records, the header must be exactly
// OCT10_MORPHO_COLUMNS, every row must have one value per column of the declared kind, and the row counts per chain must
// match. Any difference throws. The file holds wallet addresses in clear; callers hash them (sources/util.ts walletHash)
// before a row leaves the build.
//
// This module is self-contained on purpose (it does not import src/sources/oct10.ts, which loads the other two files).

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { PACKAGE_ROOT } from './chainStore.ts';
import { CHAIN_ID } from './events.ts';

// ---------------------------------------------------------------------------------------------------------------
// The file
// ---------------------------------------------------------------------------------------------------------------

/** inputs/oct10/morpho_liquidations.csv (committed in 870f052f, the owner's delivery of 2026-10-04). */
export const OCT10_MORPHO_FILE = join(PACKAGE_ROOT, 'inputs', 'oct10', 'morpho_liquidations.csv');
/** sha256 recorded in inputs/oct10/PROVENANCE.md. */
export const OCT10_MORPHO_SHA256 = '8e5b0bc2062554ed82ff53de6413c242c1e650ab3333f09a6cdee83e9bf51f5e';
/** Row counts recorded in inputs/oct10/PROVENANCE.md: 886 = Base 618 + mainnet 268. */
export const OCT10_MORPHO_ROWS_BY_CHAIN: Readonly<Record<Oct10MorphoChain, number>> = { mainnet: 268, base: 618 };

export type Oct10MorphoChain = 'mainnet' | 'base';
/** Chain names in the file → chain ids (ethereum-lists/chains eip155-1, eip155-8453). Base is not in events.ts CHAIN_ID. */
export const OCT10_MORPHO_CHAIN_IDS: Readonly<Record<Oct10MorphoChain, number>> = { mainnet: CHAIN_ID.ethereum, base: 8453 };

type Kind = 'str' | 'int' | 'raw' | 'num' | 'bit';

/** The header, in file order, with each column's kind (raw: a decimal integer string, e.g. a uint256; bit: 0 or 1). */
export const OCT10_MORPHO_SPEC = [
  ['chain', 'str'], ['block_number', 'int'], ['ts', 'int'], ['tx_hash', 'str'], ['log_index', 'int'], ['market_id', 'str'],
  ['caller', 'str'], ['borrower', 'str'], ['repaid_assets', 'raw'], ['repaid_assets_normalized', 'num'], ['repaid_shares', 'raw'],
  ['seized_assets', 'raw'], ['seized_assets_normalized', 'num'], ['bad_debt_assets', 'raw'], ['bad_debt_assets_normalized', 'num'],
  ['bad_debt_shares', 'raw'], ['collateral_token', 'str'], ['collateral_symbol', 'str'], ['loan_token', 'str'], ['loan_symbol', 'str'],
  ['lltv', 'num'], ['oracle', 'str'], ['irm', 'str'], ['pre_borrow_shares', 'raw'], ['pre_debt_assets_raw_preaccrual', 'raw'],
  ['pre_debt_assets_normalized_preaccrual', 'num'], ['pre_collateral_raw', 'raw'], ['pre_collateral_normalized', 'num'],
  ['debt_fraction_repaid', 'num'], ['collateral_fraction_seized', 'num'], ['full_liquidation', 'bit'], ['intra_block_seq', 'int'],
  ['position_read_ok', 'bit'],
] as const satisfies readonly (readonly [string, Kind])[];

export const OCT10_MORPHO_COLUMNS: readonly string[] = OCT10_MORPHO_SPEC.map(([c]) => c);

/** One `Liquidate` log. Addresses and ids lowercase hex; `*_raw`-kind values are decimal strings (exact). */
export interface Oct10MorphoRow {
  readonly chain: Oct10MorphoChain;
  readonly chain_id: number;
  readonly block_number: number;
  readonly ts: number;
  readonly tx_hash: string;
  readonly log_index: number;
  readonly market_id: string;
  readonly caller: string;
  readonly borrower: string;
  readonly repaid_assets: string;
  readonly repaid_assets_normalized: number;
  readonly repaid_shares: string;
  readonly seized_assets: string;
  readonly seized_assets_normalized: number;
  readonly bad_debt_assets: string;
  readonly bad_debt_assets_normalized: number;
  readonly bad_debt_shares: string;
  readonly collateral_token: string;
  readonly collateral_symbol: string;
  readonly loan_token: string;
  readonly loan_symbol: string;
  readonly lltv: number;
  readonly oracle: string;
  readonly irm: string;
  readonly pre_borrow_shares: string;
  readonly pre_debt_assets_raw_preaccrual: string;
  readonly pre_debt_assets_normalized_preaccrual: number;
  readonly pre_collateral_raw: string;
  readonly pre_collateral_normalized: number;
  readonly debt_fraction_repaid: number;
  readonly collateral_fraction_seized: number;
  readonly full_liquidation: boolean;
  readonly intra_block_seq: number;
  readonly position_read_ok: boolean;
}

const HEX_RE = /^0x[0-9a-f]+$/;
const RAW_RE = /^(0|[1-9][0-9]*)$/;
const INT_RE = /^-?(0|[1-9][0-9]*)$/;
const NUM_RE = /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$/;
const HEX_COLUMNS = new Set(['tx_hash', 'market_id', 'caller', 'borrower', 'collateral_token', 'loan_token', 'oracle', 'irm']);

function fail(where: string, msg: string): never {
  throw new Error(`oct10Morpho: ${where}: ${msg}`);
}

function parseValue(where: string, col: string, kind: Kind, s: string): string | number | boolean {
  switch (kind) {
    case 'str':
      if (s === '') fail(where, `${col} is empty`);
      if (HEX_COLUMNS.has(col) && !HEX_RE.test(s)) fail(where, `${col} is not lowercase hex: ${JSON.stringify(s)}`);
      return s;
    case 'raw':
      if (!RAW_RE.test(s)) fail(where, `${col} is not a non-negative decimal integer: ${JSON.stringify(s)}`);
      return s;
    case 'int': {
      if (!INT_RE.test(s)) fail(where, `${col} is not an integer: ${JSON.stringify(s)}`);
      const n = Number(s);
      if (!Number.isSafeInteger(n)) fail(where, `${col} is not a safe integer: ${s}`);
      return n;
    }
    case 'num': {
      if (!NUM_RE.test(s)) fail(where, `${col} is not a number: ${JSON.stringify(s)}`);
      const n = Number(s);
      if (!Number.isFinite(n)) fail(where, `${col} is not finite: ${s}`);
      return n;
    }
    case 'bit':
      if (s !== '0' && s !== '1') fail(where, `${col} is not 0 or 1: ${JSON.stringify(s)}`);
      return s === '1';
  }
}

/**
 * Parse the CSV text. The file has no quoting (no field holds a comma or a quote; a quote anywhere throws), a header
 * equal to OCT10_MORPHO_COLUMNS, and one value per column on every line. A trailing newline is allowed.
 */
export function parseOct10MorphoCsv(text: string, where: string = 'morpho_liquidations.csv'): Oct10MorphoRow[] {
  if (text.includes('"')) fail(where, 'quoted fields are not supported (the committed file has none)');
  const lines = text.split(/\r?\n/);
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
  if (lines.length === 0) fail(where, 'empty file');
  const header = lines[0]!.split(',');
  if (header.join(',') !== OCT10_MORPHO_COLUMNS.join(',')) {
    fail(where, `header differs from OCT10_MORPHO_COLUMNS: ${header.join(',')}`);
  }
  const rows: Oct10MorphoRow[] = [];
  for (let i = 1; i < lines.length; i++) {
    const at = `${where}:${i + 1}`;
    const f = lines[i]!.split(',');
    if (f.length !== OCT10_MORPHO_SPEC.length) fail(at, `${f.length} fields, expected ${OCT10_MORPHO_SPEC.length}`);
    const o: Record<string, unknown> = {};
    OCT10_MORPHO_SPEC.forEach(([col, kind], j) => { o[col] = parseValue(at, col, kind, f[j]!); });
    const chain = o.chain as string;
    if (chain !== 'mainnet' && chain !== 'base') fail(at, `unknown chain ${JSON.stringify(chain)}`);
    o.chain_id = OCT10_MORPHO_CHAIN_IDS[chain];
    rows.push(Object.freeze(o) as unknown as Oct10MorphoRow);
  }
  return rows;
}

export interface Oct10MorphoFile {
  path: string;
  sha256: string;
  rows: readonly Oct10MorphoRow[];
  byChain: Readonly<Record<Oct10MorphoChain, number>>;
}

export interface Oct10MorphoLoadOptions {
  /** Another copy of the file (tests). With it, `expectSha256` / `expectRowsByChain` default to no check. */
  path?: string;
  /** The sha256 the file must have; null = do not check. Default: OCT10_MORPHO_SHA256 for the committed file. */
  expectSha256?: string | null;
  /** Row counts the file must have per chain; null = do not check. Default: OCT10_MORPHO_ROWS_BY_CHAIN. */
  expectRowsByChain?: Readonly<Record<Oct10MorphoChain, number>> | null;
}

const cache = new Map<string, Oct10MorphoFile>();

/** Read and verify the file (cached per path). Throws on any sha256, header, kind or count difference. */
export function loadOct10Morpho(opts: Oct10MorphoLoadOptions = {}): Oct10MorphoFile {
  const path = opts.path ?? OCT10_MORPHO_FILE;
  const committed = opts.path === undefined;
  const expectSha = opts.expectSha256 !== undefined ? opts.expectSha256 : committed ? OCT10_MORPHO_SHA256 : null;
  const expectRows = opts.expectRowsByChain !== undefined ? opts.expectRowsByChain : committed ? OCT10_MORPHO_ROWS_BY_CHAIN : null;
  const key = `${path}|${expectSha ?? '-'}|${expectRows ? JSON.stringify(expectRows) : '-'}`;
  const hit = cache.get(key);
  if (hit) return hit;
  const buf = readFileSync(path);
  const sha256 = createHash('sha256').update(buf).digest('hex');
  if (expectSha !== null && sha256 !== expectSha) {
    fail(path, `sha256 ${sha256} differs from the recorded ${expectSha} (inputs/oct10/PROVENANCE.md)`);
  }
  const rows = parseOct10MorphoCsv(buf.toString('utf8'), path);
  const byChain: Record<Oct10MorphoChain, number> = { mainnet: 0, base: 0 };
  for (const r of rows) byChain[r.chain]++;
  if (expectRows !== null) {
    for (const c of Object.keys(expectRows) as Oct10MorphoChain[]) {
      if (byChain[c] !== expectRows[c]) fail(path, `${byChain[c]} ${c} rows, expected ${expectRows[c]}`);
    }
  }
  const out: Oct10MorphoFile = { path, sha256, rows: Object.freeze(rows), byChain };
  cache.set(key, out);
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Decimals
// ---------------------------------------------------------------------------------------------------------------

/** Largest token decimals inferDecimals tries. */
export const MAX_TOKEN_DECIMALS = 36;
/** Relative agreement required between raw / 10^d and the file's normalized value. */
export const NORMALIZED_REL_TOL = 1e-9;

/**
 * The token decimals d with raw / 10^d = normalized (the file's own normalization, not a default), or null when raw = 0
 * (no information). Throws when no d in [0, MAX_TOKEN_DECIMALS] agrees within NORMALIZED_REL_TOL.
 */
export function inferDecimals(raw: string, normalized: number): number | null {
  if (raw === '0') {
    if (normalized !== 0) fail('inferDecimals', `raw 0 but normalized ${normalized}`);
    return null;
  }
  const r = Number(raw);
  for (let d = 0; d <= MAX_TOKEN_DECIMALS; d++) {
    const v = r / 10 ** d;
    if (Math.abs(v - normalized) <= NORMALIZED_REL_TOL * Math.abs(normalized)) return d;
  }
  return fail('inferDecimals', `no decimals in [0, ${MAX_TOKEN_DECIMALS}] map raw ${raw} to ${normalized}`);
}

/**
 * Loan and collateral decimals of every token in `rows`, each inferred from every non-zero raw/normalized pair the file
 * holds for it (repaid / bad debt / pre-debt for the loan token; seized / pre-collateral for the collateral token). Throws
 * when two pairs of one token disagree.
 */
export function tokenDecimals(rows: readonly Oct10MorphoRow[]): Map<string, number> {
  const out = new Map<string, number>();
  const put = (chain: string, token: string, d: number | null, where: string): void => {
    if (d === null) return;
    const k = `${chain}:${token}`;
    const prev = out.get(k);
    if (prev !== undefined && prev !== d) fail(where, `token ${k} has decimals ${prev} and ${d}`);
    out.set(k, d);
  };
  for (const r of rows) {
    const at = `${r.chain} ${r.tx_hash}:${r.log_index}`;
    put(r.chain, r.loan_token, inferDecimals(r.repaid_assets, r.repaid_assets_normalized), at);
    put(r.chain, r.loan_token, inferDecimals(r.bad_debt_assets, r.bad_debt_assets_normalized), at);
    put(r.chain, r.loan_token, inferDecimals(r.pre_debt_assets_raw_preaccrual, r.pre_debt_assets_normalized_preaccrual), at);
    put(r.chain, r.collateral_token, inferDecimals(r.seized_assets, r.seized_assets_normalized), at);
    put(r.chain, r.collateral_token, inferDecimals(r.pre_collateral_raw, r.pre_collateral_normalized), at);
  }
  return out;
}
