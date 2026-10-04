// Shared pieces of the RPC pullers: an all-null venue_state row (null = missing, never zero; spec §7.2 :876) and a
// batched, typed eth_call helper.

import type { VenueStateRow } from '../../schema.ts';
import { decodeAbi, encodeCall, type AbiValue } from '../abi.ts';
import { selectorOf } from '../keccak.ts';
import { ethCallBatch, type BlockTag, type RpcClient, type RpcError } from '../rpc.ts';

export function blankVenueStateRow(venue_id: string, block: number, ts: number): VenueStateRow {
  return {
    venue_id, block, ts, tx_index_range: null,
    supply: null, borrow: null, available_liq: null, underlying_balance: null, deficit: null, utilization: null,
    supply_rate: null, borrow_rate: null, optimal_usage_ratio: null, paused: null, frozen: null,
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
