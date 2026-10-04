// Typed eth_call batching for the E1 pull: every call is pinned to its own block (spec §8.1), goes through RpcClient.batch
// (so the client's batching, failover and response cache apply), and comes back with its raw return data beside the
// decoded values (symbol() falls back to bytes32, as old tokens such as MKR return it). Probes read optional getters:
// a revert is a null answer, never an error, and never a guessed value.

import { decodeAbi, encodeCall, type AbiValue } from '../../abi.ts';
import { blockTag, type RpcClient } from '../../rpc.ts';
import { selectorOf } from '../../keccak.ts';
import { E1_FN } from './selectors.ts';

export interface PinnedCall { to: string; sig: string; args?: readonly AbiValue[]; returns: readonly string[]; block: number }

export type CallOut = { ok: true; values: AbiValue[]; hex: string } | { ok: false; error: string };

/** Calls per client.batch() (a choice: bounds memory and lets the caller log progress; the client chunks further per endpoint). */
export const CALL_CHUNK = 2_000;

export async function callAt(c: RpcClient, calls: readonly PinnedCall[], onProgress?: (done: number, total: number) => void): Promise<CallOut[]> {
  const out: CallOut[] = [];
  for (let i = 0; i < calls.length; i += CALL_CHUNK) {
    const chunk = calls.slice(i, i + CALL_CHUNK);
    const res = await c.batch(chunk.map((x) => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] })));
    res.forEach((r, k) => {
      const call = chunk[k]!;
      if (!r.ok) { out.push({ ok: false, error: r.error.message.slice(0, 200) }); return; }
      const hex = r.result;
      if (typeof hex !== 'string' || hex === '0x') { out.push({ ok: false, error: `empty return from ${call.sig}` }); return; }
      try {
        out.push({ ok: true, values: decodeAbi(call.returns, hex), hex });
      } catch (e) {
        out.push({ ok: false, error: `${call.sig}: ${(e as Error).message.slice(0, 160)}` });
      }
    });
    onProgress?.(Math.min(calls.length, i + CALL_CHUNK), calls.length);
  }
  return out;
}

/** First value as bigint, or throw with context (for reads the pull cannot do without). */
export function bigOf(r: CallOut | undefined, what: string): bigint {
  if (!r || !r.ok) throw new Error(`pull e1: ${what} failed: ${r && !r.ok ? r.error : 'missing'}`);
  return r.values[0] as bigint;
}

export function bigOrNull(r: CallOut | undefined): bigint | null {
  return r && r.ok ? (r.values[0] as bigint) : null;
}

export function addrOrNull(r: CallOut | undefined): string | null {
  if (!r || !r.ok) return null;
  const a = String(r.values[0]).toLowerCase();
  return /^0x0{40}$/.test(a) ? null : a;
}

export function strOrNull(r: CallOut | undefined): string | null {
  return r && r.ok ? String(r.values[0]) : null;
}

/** ASCII of a bytes32 (trailing NULs dropped); null when it is not printable. */
export function bytes32Ascii(hex: string): string | null {
  const h = hex.startsWith('0x') ? hex.slice(2) : hex;
  let s = '';
  for (let i = 0; i < h.length; i += 2) {
    const b = parseInt(h.slice(i, i + 2), 16);
    if (b === 0) break;
    if (b < 0x20 || b > 0x7e) return null;
    s += String.fromCharCode(b);
  }
  return s.length ? s : null;
}

/** symbol()/name() answer: an ABI string, or a bytes32 (MKR-style tokens). */
export function decodeTokenString(hex: string): string | null {
  try {
    const v = decodeAbi(['string'], hex)[0] as string;
    if (typeof v === 'string') return v;
  } catch { /* not an ABI string */ }
  if (/^0x[0-9a-f]{64}$/i.test(hex)) return bytes32Ascii(hex);
  return null;
}

export interface TokenMeta { address: string; symbol: string; decimals: number }
export interface TokenMetaMaybe { address: string; symbol: string; decimals: number | null }

/** The zero address: Morpho Blue idle markets use it as collateral (no reads are sent to it). */
export const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000';

/**
 * symbol() and decimals() of each token at `block`; decimals null when the call fails (never guessed). A symbol that cannot
 * be read becomes '?<address prefix>'; the zero address is '(none)'.
 */
export async function readTokensMaybe(c: RpcClient, tokens: readonly string[], block: number): Promise<Map<string, TokenMetaMaybe>> {
  const uniq = [...new Set(tokens.map((t) => t.toLowerCase()))].filter((t) => t !== ZERO_ADDRESS);
  const res = await c.batch(uniq.flatMap((t) => [
    { method: 'eth_call', params: [{ to: t, data: encodeCall(E1_FN.symbol.sig) }, blockTag(block)] },
    { method: 'eth_call', params: [{ to: t, data: encodeCall('decimals()') }, blockTag(block)] },
  ]));
  const out = new Map<string, TokenMetaMaybe>();
  if (tokens.some((t) => t.toLowerCase() === ZERO_ADDRESS)) out.set(ZERO_ADDRESS, { address: ZERO_ADDRESS, symbol: '(none)', decimals: null });
  uniq.forEach((t, i) => {
    const s = res[2 * i]!;
    const d = res[2 * i + 1]!;
    let decimals: number | null = null;
    if (d.ok && typeof d.result === 'string' && d.result !== '0x') {
      try { decimals = Number(decodeAbi(['uint8'], d.result)[0] as bigint); } catch { decimals = null; }
    }
    const symbol = s.ok && typeof s.result === 'string' ? decodeTokenString(s.result) : null;
    out.set(t, { address: t, symbol: symbol ?? `?${t.slice(0, 10)}`, decimals });
  });
  return out;
}

/** readTokensMaybe, but decimals() must answer for every token (the pull throws: decimals are never guessed). */
export async function readTokens(c: RpcClient, tokens: readonly string[], block: number): Promise<Map<string, TokenMeta>> {
  const m = await readTokensMaybe(c, tokens, block);
  const out = new Map<string, TokenMeta>();
  for (const [a, t] of m) {
    if (t.decimals === null) throw new Error(`pull e1: decimals() of ${a} at ${block} failed`);
    out.set(a, { ...t, decimals: t.decimals });
  }
  return out;
}

export interface ProbeSpec { key: string; sig: string; returns: readonly string[]; args?: readonly AbiValue[] }

/** Optional getters of many contracts at one block: result[i][key] = decoded values, or null when the call reverted. */
export async function probeMany(c: RpcClient, targets: readonly string[], specs: readonly ProbeSpec[], block: number): Promise<Record<string, AbiValue[] | null>[]> {
  const calls: PinnedCall[] = targets.flatMap((to) => specs.map((s) => ({ to, sig: s.sig, args: s.args, returns: s.returns, block })));
  const res = await callAt(c, calls);
  return targets.map((_, i) => {
    const o: Record<string, AbiValue[] | null> = {};
    specs.forEach((s, k) => {
      const r = res[i * specs.length + k]!;
      o[s.key] = r.ok ? r.values : null;
    });
    return o;
  });
}

/**
 * Opcode walk of runtime code: the 4-byte selectors it pushes (PUSH4, and PUSH3 for selectors with a leading zero byte) and
 * whether DELEGATECALL (0xf4) occurs outside push data.
 */
export function codeInfo(code: string): { selectors: Set<string>; delegatecall: boolean } {
  const h = code.startsWith('0x') ? code.slice(2).toLowerCase() : code.toLowerCase();
  const selectors = new Set<string>();
  let delegatecall = false;
  for (let i = 0; i + 2 <= h.length; ) {
    const op = parseInt(h.slice(i, i + 2), 16);
    if (op >= 0x60 && op <= 0x7f) {
      const n = op - 0x5f;
      const arg = h.slice(i + 2, i + 2 + 2 * n);
      if (n === 4) selectors.add(`0x${arg}`);
      else if (n === 3) selectors.add(`0x00${arg}`);
      i += 2 + 2 * n;
    } else {
      if (op === 0xf4) delegatecall = true;
      i += 2;
    }
  }
  return { selectors, delegatecall };
}

/** Selectors whose presence marks an upgradeable proxy (upgradeTo, upgradeToAndCall, implementation, admin): its getters live elsewhere. */
export const PROXY_SELECTORS: readonly string[] = ['0x3659cfe6', '0x4f1ef286', '0x5c60da1b', '0xf851a440'];
/** CBOR key "solc" of Solidity's metadata trailer (Vyper dispatch may not push every selector, so only Solidity code is filtered). */
export const SOLC_METADATA_MARK = '64736f6c63';

/**
 * Which probe specs to send to a contract, from its runtime code (EIP-1167 clones: the implementation's). Solidity code
 * that has no DELEGATECALL and no proxy selector can only answer the selectors its dispatcher pushes, so only those are
 * sent; any other code (Vyper, a proxy, a contract that delegates) gets every spec and a revert is the answer. Saves
 * reverting calls, which the response cache never stores.
 */
export function probeFilter(code: string, specs: readonly ProbeSpec[]): ProbeSpec[] {
  if (code === '0x' || !code.toLowerCase().includes(SOLC_METADATA_MARK)) return [...specs];
  const { selectors, delegatecall } = codeInfo(code);
  if (delegatecall || PROXY_SELECTORS.some((p) => selectors.has(p))) return [...specs];
  return specs.filter((s) => selectors.has(selectorOf(s.sig)));
}

/** probeMany, sending only the probes each contract's code can answer (probeFilter); the others come back null. */
export async function probeManyByCode(c: RpcClient, targets: readonly string[], specs: readonly ProbeSpec[], block: number): Promise<Record<string, AbiValue[] | null>[]> {
  const codes = await c.batch(targets.map((a) => ({ method: 'eth_getCode', params: [a, blockTag(block)] })));
  const code = targets.map((_, i) => (codes[i]!.ok && typeof codes[i]!.result === 'string' ? (codes[i]!.result as string) : '0x'));
  const impls = code.map(eip1167Implementation);
  const implList = [...new Set(impls.filter((x): x is string => x !== null))];
  const implCodes = implList.length ? await c.batch(implList.map((a) => ({ method: 'eth_getCode', params: [a, blockTag(block)] }))) : [];
  const implCode = new Map(implList.map((a, i) => [a, implCodes[i]!.ok && typeof implCodes[i]!.result === 'string' ? (implCodes[i]!.result as string) : '0x']));
  const plan = targets.map((_, i) => probeFilter(impls[i] ? implCode.get(impls[i]!)! : code[i]!, specs));
  const calls: PinnedCall[] = targets.flatMap((to, i) => plan[i]!.map((s) => ({ to, sig: s.sig, args: s.args, returns: s.returns, block })));
  const res = await callAt(c, calls);
  let k = 0;
  return targets.map((_, i) => {
    const o: Record<string, AbiValue[] | null> = Object.fromEntries(specs.map((s) => [s.key, null]));
    for (const s of plan[i]!) { const r = res[k++]!; o[s.key] = r.ok ? r.values : null; }
    return o;
  });
}

/** The implementation address of an EIP-1167 minimal proxy, or null. */
export function eip1167Implementation(code: string): string | null {
  const m = /^0x363d3d373d3d3d363d73([0-9a-f]{40})5af43d82803e903d91602b57fd5bf3$/i.exec(code);
  return m ? `0x${m[1]!.toLowerCase()}` : null;
}

/** Unsigned decimal string of a bigint-like ABI value (JSON-safe). */
export function dec(v: AbiValue | undefined | null): string | null {
  return v === undefined || v === null ? null : typeof v === 'bigint' ? v.toString() : String(v);
}

/** raw / 10^decimals as a float (exact integer part, then the fraction). */
export function unitsOf(raw: bigint, decimals: number): number {
  const base = 10n ** BigInt(decimals);
  const neg = raw < 0n;
  const a = neg ? -raw : raw;
  const v = Number(a / base) + Number(a % base) / Number(base);
  return neg ? -v : v;
}
