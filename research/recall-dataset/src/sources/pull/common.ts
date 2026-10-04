// Shared pieces of the RPC pullers: an all-null venue_state row (null = missing, never zero; spec §7.2 :876), a
// batched, typed eth_call helper, and on-chain contract identity checks (eth_getCode + one identity read).

import type { VenueStateRow } from '../../schema.ts';
import { decodeAbi, encodeCall, type AbiValue } from '../abi.ts';
import { selectorOf } from '../keccak.ts';
import { blockTag, ethCallBatch, type BlockTag, type RpcClient, type RpcError } from '../rpc.ts';

export function blankVenueStateRow(venue_id: string, block: number, ts: number): VenueStateRow {
  return {
    venue_id, block, ts, tx_index_range: null,
    supply: null, borrow: null, available_liq: null, underlying_balance: null, deficit: null, utilization: null,
    supply_rate: null, borrow_rate: null, optimal_usage_ratio: null, paused: null, frozen: null,
    active: null, borrowing_enabled: null, accrued_to_treasury: null,
    supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null, ln_implied_rate: null,
    mid_px_usd: null, nav_px_usd: null, depth_curve: null, cdt_buffer: null, usdc_idle: null,
    proxy: 'none', proxy_err_usd: null,
  };
}

export interface TypedCall { to: string; sig: string; args?: readonly AbiValue[]; returns: readonly string[] }

export type TypedResult = { ok: true; values: AbiValue[] } | { ok: false; error: RpcError | Error };

/** Encodes, batches and decodes; a reverted or undecodable call comes back { ok: false } (callers map it to null). */
export async function callMany(c: RpcClient, calls: readonly TypedCall[], block: BlockTag): Promise<TypedResult[]> {
  const res = await ethCallBatch(c, calls.map((x) => ({ to: x.to, data: encodeCall(x.sig, x.args ?? []) })), block);
  return res.map((r, i) => {
    if (!r.ok) return { ok: false, error: r.error };
    try {
      const hex = r.result as string;
      if (typeof hex !== 'string' || hex === '0x') return { ok: false, error: new Error(`empty return from ${calls[i]!.sig}`) };
      return { ok: true, values: decodeAbi(calls[i]!.returns, hex) };
    } catch (e) {
      return { ok: false, error: e as Error };
    }
  });
}

/** Throws on failure; for calls the puller cannot do without. */
export function must(r: TypedResult, what: string): AbiValue[] {
  if (!r.ok) throw new Error(`pull: ${what} failed: ${r.error.message}`);
  return r.values;
}

export function maybe(r: TypedResult): AbiValue[] | null {
  return r.ok ? r.values : null;
}

export function selector(sig: string): string {
  return selectorOf(sig);
}

/** bigint raw → float units. */
export function units(raw: bigint, decimals: number): number {
  const base = 10n ** BigInt(decimals);
  const neg = raw < 0n;
  const a = neg ? -raw : raw;
  const v = Number(a / base) + Number(a % base) / Number(base);
  return neg ? -v : v;
}

export const RAY = 10n ** 27n;
export const WAD = 10n ** 18n;

// ---------------------------------------------------------------------------------------------------------------
// On-chain identity checks (every contract address is verified at the block before use)
// ---------------------------------------------------------------------------------------------------------------

export interface ContractCheckSpec {
  address: string;
  /** A cheap read that only the expected contract answers (asset(), MORPHO(), decimals(), symbol(), …). */
  identity: Omit<TypedCall, 'to'>;
  /** true = pass; a string = the failure reason. Default: the read succeeded. */
  expect?: (values: AbiValue[]) => true | string;
}

export interface ContractCheck {
  address: string; block: number; code_bytes: number; identity_sig: string; identity: AbiValue[] | null; ok: boolean; reason: string | null;
}

/** eth_getCode non-empty at `block` plus each spec's identity read, in one batch. Never throws for a failed check. */
export async function verifyContracts(c: RpcClient, specs: readonly ContractCheckSpec[], block: number): Promise<ContractCheck[]> {
  if (specs.length === 0) return [];
  const codes = await c.batch(specs.map((s) => ({ method: 'eth_getCode', params: [s.address, blockTag(block)] })));
  const ids = await callMany(c, specs.map((s) => ({ ...s.identity, to: s.address })), block);
  return specs.map((s, i) => {
    const code = codes[i]!;
    const bytes = code.ok && typeof code.result === 'string' ? Math.max(0, (code.result.length - 2) / 2) : 0;
    const id = ids[i]!;
    let reason: string | null = null;
    if (!code.ok) reason = `eth_getCode failed: ${code.error.message}`;
    else if (bytes === 0) reason = `no code at block ${block}`;
    else if (!id.ok) reason = `${s.identity.sig} failed: ${id.error.message}`;
    else if (s.expect) { const r = s.expect(id.values); if (r !== true) reason = r; }
    return { address: s.address.toLowerCase(), block, code_bytes: bytes, identity_sig: s.identity.sig, identity: id.ok ? id.values : null, ok: reason === null, reason };
  });
}

/** verifyContracts, throwing on the first failure. */
export async function mustVerifyContracts(c: RpcClient, specs: readonly ContractCheckSpec[], block: number): Promise<ContractCheck[]> {
  const res = await verifyContracts(c, specs, block);
  const bad = res.find((r) => !r.ok);
  if (bad) throw new Error(`pull: contract check failed for ${bad.address} at block ${block}: ${bad.reason}`);
  return res;
}

/** Lower-case address equality. */
export function sameAddress(a: unknown, b: string): boolean {
  return typeof a === 'string' && a.toLowerCase() === b.toLowerCase();
}
