// Hand-rolled Solidity ABI encoder/decoder (contract ABI spec, "Formal Specification of the Encoding",
// docs.soliditylang.org/en/latest/abi-spec.html). Supports uint<M>, int<M>, address, bool, bytes<M>, bytes, string,
// T[k], T[] and tuples, nested. Values: integers as bigint, address as lowercase 0x-hex, bool as boolean,
// bytes<M>/bytes as 0x-hex, string as string, arrays and tuples as JS arrays.

import { bytesToHex, hexToBytes, selectorOf, topicOf } from './keccak.ts';

export type AbiType =
  | { kind: 'uint'; bits: number }
  | { kind: 'int'; bits: number }
  | { kind: 'address' }
  | { kind: 'bool' }
  | { kind: 'fixedBytes'; size: number }
  | { kind: 'bytes' }
  | { kind: 'string' }
  | { kind: 'array'; elem: AbiType; length: number | null }
  | { kind: 'tuple'; comps: AbiType[] };

export type AbiValue = bigint | string | boolean | AbiValue[];

// ---------------------------------------------------------------------------------------------------------------
// Type parsing
// ---------------------------------------------------------------------------------------------------------------

function splitTop(s: string): string[] {
  const out: string[] = [];
  let depth = 0;
  let cur = '';
  for (const ch of s) {
    if (ch === '(') depth++;
    if (ch === ')') depth--;
    if (ch === ',' && depth === 0) { out.push(cur); cur = ''; continue; }
    cur += ch;
  }
  if (cur.length > 0) out.push(cur);
  return out.map((x) => x.trim());
}

export function parseType(t: string): AbiType {
  const s = t.trim();
  const arr = /^(.*)\[(\d*)\]$/.exec(s);
  if (arr) {
    return { kind: 'array', elem: parseType(arr[1]!), length: arr[2] === '' ? null : Number(arr[2]) };
  }
  if (s.startsWith('(')) {
    if (!s.endsWith(')')) throw new Error(`abi: bad tuple ${s}`);
    const inner = s.slice(1, -1);
    return { kind: 'tuple', comps: inner.length === 0 ? [] : splitTop(inner).map(parseType) };
  }
  if (s === 'address') return { kind: 'address' };
  if (s === 'bool') return { kind: 'bool' };
  if (s === 'string') return { kind: 'string' };
  if (s === 'bytes') return { kind: 'bytes' };
  const m = /^(u?int)(\d*)$/.exec(s);
  if (m) {
    const bits = m[2] === '' ? 256 : Number(m[2]);
    if (bits % 8 !== 0 || bits < 8 || bits > 256) throw new Error(`abi: bad int width ${s}`);
    return { kind: m[1] === 'uint' ? 'uint' : 'int', bits };
  }
  const b = /^bytes(\d+)$/.exec(s);
  if (b) {
    const size = Number(b[1]);
    if (size < 1 || size > 32) throw new Error(`abi: bad bytes width ${s}`);
    return { kind: 'fixedBytes', size };
  }
  throw new Error(`abi: unsupported type ${s}`);
}

export function isDynamic(t: AbiType): boolean {
  switch (t.kind) {
    case 'bytes': case 'string': return true;
    case 'array': return t.length === null || isDynamic(t.elem);
    case 'tuple': return t.comps.some(isDynamic);
    default: return false;
  }
}

/** Head size in bytes of a static type. */
function staticSize(t: AbiType): number {
  if (t.kind === 'array') return (t.length as number) * staticSize(t.elem);
  if (t.kind === 'tuple') return t.comps.reduce((a, c) => a + staticSize(c), 0);
  return 32;
}

// ---------------------------------------------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------------------------------------------

const TWO256 = 1n << 256n;

function word(n: bigint): Uint8Array {
  const out = new Uint8Array(32);
  let x = n < 0n ? TWO256 + n : n;
  for (let i = 31; i >= 0; i--) { out[i] = Number(x & 0xffn); x >>= 8n; }
  return out;
}

function concat(parts: Uint8Array[]): Uint8Array {
  const len = parts.reduce((a, p) => a + p.length, 0);
  const out = new Uint8Array(len);
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

function padRight(b: Uint8Array): Uint8Array {
  const len = Math.ceil(b.length / 32) * 32;
  const out = new Uint8Array(len);
  out.set(b);
  return out;
}

function toBigInt(v: AbiValue): bigint {
  if (typeof v === 'bigint') return v;
  if (typeof v === 'string' && /^-?(0x[0-9a-fA-F]+|\d+)$/.test(v)) {
    return v.startsWith('-') ? -BigInt(v.slice(1)) : BigInt(v);
  }
  throw new Error(`abi: expected integer, got ${String(v)}`);
}

function encodeOne(t: AbiType, v: AbiValue): Uint8Array {
  switch (t.kind) {
    case 'uint': {
      const n = toBigInt(v);
      if (n < 0n || n >= 1n << BigInt(t.bits)) throw new Error(`abi: uint${t.bits} out of range: ${n}`);
      return word(n);
    }
    case 'int': {
      const n = toBigInt(v);
      const lim = 1n << BigInt(t.bits - 1);
      if (n < -lim || n >= lim) throw new Error(`abi: int${t.bits} out of range: ${n}`);
      return word(n);
    }
    case 'address': {
      if (typeof v !== 'string' || !/^0x[0-9a-fA-F]{40}$/.test(v)) throw new Error(`abi: bad address ${String(v)}`);
      return word(BigInt(v));
    }
    case 'bool': {
      if (typeof v !== 'boolean') throw new Error('abi: bool expects boolean');
      return word(v ? 1n : 0n);
    }
    case 'fixedBytes': {
      if (typeof v !== 'string') throw new Error('abi: bytesN expects hex');
      const b = hexToBytes(v);
      if (b.length !== t.size) throw new Error(`abi: bytes${t.size} got ${b.length} bytes`);
      return padRight(b);
    }
    case 'bytes': case 'string': {
      if (typeof v !== 'string') throw new Error(`abi: ${t.kind} expects string`);
      const b = t.kind === 'bytes' ? hexToBytes(v) : new TextEncoder().encode(v);
      return concat([word(BigInt(b.length)), padRight(b)]);
    }
    case 'array': {
      if (!Array.isArray(v)) throw new Error('abi: array expects array');
      if (t.length !== null && v.length !== t.length) throw new Error(`abi: array length ${v.length} != ${t.length}`);
      const body = encodeSeq(v.map(() => t.elem), v);
      return t.length === null ? concat([word(BigInt(v.length)), body]) : body;
    }
    case 'tuple': {
      if (!Array.isArray(v) || v.length !== t.comps.length) throw new Error('abi: tuple arity mismatch');
      return encodeSeq(t.comps, v);
    }
  }
}

function encodeSeq(types: AbiType[], values: AbiValue[]): Uint8Array {
  if (types.length !== values.length) throw new Error(`abi: ${types.length} types, ${values.length} values`);
  const heads: Uint8Array[] = [];
  const tails: Uint8Array[] = [];
  const headLen = types.reduce((a, t) => a + (isDynamic(t) ? 32 : staticSize(t)), 0);
  let tailOff = headLen;
  types.forEach((t, i) => {
    const enc = encodeOne(t, values[i]!);
    if (isDynamic(t)) {
      heads.push(word(BigInt(tailOff)));
      tails.push(enc);
      tailOff += enc.length;
    } else {
      heads.push(enc);
    }
  });
  return concat([...heads, ...tails]);
}

/** abi.encode(types…, values…) → 0x-hex. */
export function encodeAbi(types: readonly string[], values: readonly AbiValue[]): `0x${string}` {
  return bytesToHex(encodeSeq(types.map(parseType), [...values]));
}

// ---------------------------------------------------------------------------------------------------------------
// Decoding
// ---------------------------------------------------------------------------------------------------------------

function readWord(b: Uint8Array, off: number): bigint {
  if (off + 32 > b.length) throw new Error(`abi: read past end (${off + 32} > ${b.length})`);
  let x = 0n;
  for (let i = 0; i < 32; i++) x = (x << 8n) | BigInt(b[off + i]!);
  return x;
}

function decodeOne(t: AbiType, b: Uint8Array, off: number): AbiValue {
  switch (t.kind) {
    case 'uint': {
      const x = readWord(b, off);
      if (t.bits < 256 && x >= 1n << BigInt(t.bits)) throw new Error(`abi: uint${t.bits} dirty high bits`);
      return x;
    }
    case 'int': {
      const x = readWord(b, off);
      const v = x >= 1n << 255n ? x - TWO256 : x;
      const lim = 1n << BigInt(t.bits - 1);
      if (v < -lim || v >= lim) throw new Error(`abi: int${t.bits} out of range`);
      return v;
    }
    case 'address': {
      const x = readWord(b, off);
      if (x >> 160n !== 0n) throw new Error('abi: address dirty high bits');
      return '0x' + x.toString(16).padStart(40, '0');
    }
    case 'bool': {
      const x = readWord(b, off);
      if (x > 1n) throw new Error('abi: bool not 0/1');
      return x === 1n;
    }
    case 'fixedBytes':
      return bytesToHex(b.slice(off, off + t.size));
    case 'bytes': case 'string': {
      const len = Number(readWord(b, off));
      if (off + 32 + len > b.length) throw new Error('abi: bytes past end');
      const raw = b.slice(off + 32, off + 32 + len);
      return t.kind === 'bytes' ? bytesToHex(raw) : new TextDecoder().decode(raw);
    }
    case 'array': {
      if (t.length === null) {
        const n = Number(readWord(b, off));
        if (n > b.length) throw new Error('abi: array length implausible');
        return decodeSeq(new Array<AbiType>(n).fill(t.elem), b, off + 32);
      }
      return decodeSeq(new Array<AbiType>(t.length).fill(t.elem), b, off);
    }
    case 'tuple':
      return decodeSeq(t.comps, b, off);
  }
}

function decodeSeq(types: AbiType[], b: Uint8Array, base: number): AbiValue[] {
  const out: AbiValue[] = [];
  let head = base;
  for (const t of types) {
    if (isDynamic(t)) {
      const rel = Number(readWord(b, head));
      out.push(decodeOne(t, b, base + rel));
      head += 32;
    } else {
      out.push(decodeOne(t, b, head));
      head += staticSize(t);
    }
  }
  return out;
}

/** abi.decode(data, (types…)) → values. */
export function decodeAbi(types: readonly string[], data: string): AbiValue[] {
  return decodeSeq(types.map(parseType), hexToBytes(data), 0);
}

// ---------------------------------------------------------------------------------------------------------------
// Calls and events
// ---------------------------------------------------------------------------------------------------------------

/** Splits `name(type,type)` into name and top-level parameter types. */
export function splitSignature(sig: string): { name: string; inputs: string[] } {
  const i = sig.indexOf('(');
  if (i < 0 || !sig.endsWith(')')) throw new Error(`abi: bad signature ${sig}`);
  const inner = sig.slice(i + 1, -1);
  return { name: sig.slice(0, i), inputs: inner.length === 0 ? [] : splitTop(inner) };
}

/** selector ‖ abi.encode(args) for a canonical signature. */
export function encodeCall(signature: string, args: readonly AbiValue[] = []): `0x${string}` {
  const { inputs } = splitSignature(signature);
  return (selectorOf(signature) + encodeAbi(inputs, args).slice(2)) as `0x${string}`;
}

/** Decodes calldata against a signature; throws if the selector differs. */
export function decodeCall(signature: string, data: string): AbiValue[] {
  const sel = selectorOf(signature);
  if (data.slice(0, 10).toLowerCase() !== sel) throw new Error(`abi: selector ${data.slice(0, 10)} is not ${sel} (${signature})`);
  return decodeAbi(splitSignature(signature).inputs, '0x' + data.slice(10));
}

export interface EventParam { type: string; indexed: boolean; name: string }

export interface RawLog { address: string; topics: string[]; data: string; blockNumber: string | number; transactionHash?: string; transactionIndex?: string | number; logIndex?: string | number }

/** Canonical signature of an event description, e.g. `Liquidate(bytes32,address,…)`. */
export function eventSignature(name: string, params: readonly EventParam[]): string {
  return `${name}(${params.map((p) => p.type).join(',')})`;
}

/** Decodes a log's topics and data into named fields. Indexed dynamic types come back as their topic hash. */
export function decodeLog(name: string, params: readonly EventParam[], log: RawLog): Record<string, AbiValue> {
  const topic0 = topicOf(eventSignature(name, params));
  if ((log.topics[0] ?? '').toLowerCase() !== topic0) throw new Error(`abi: topic0 is not ${name}`);
  const out: Record<string, AbiValue> = {};
  let ti = 1;
  const dataTypes: string[] = [];
  const dataNames: string[] = [];
  for (const p of params) {
    if (p.indexed) {
      const topic = log.topics[ti++];
      if (topic === undefined) throw new Error(`abi: missing topic for ${p.name}`);
      const t = parseType(p.type);
      out[p.name] = isDynamic(t) || t.kind === 'tuple' || t.kind === 'array' ? topic.toLowerCase() : decodeOne(t, hexToBytes(topic), 0);
    } else {
      dataTypes.push(p.type);
      dataNames.push(p.name);
    }
  }
  const vals = decodeAbi(dataTypes, log.data);
  dataNames.forEach((n, i) => { out[n] = vals[i]!; });
  return out;
}

/** Left-pads an address or integer to a 32-byte topic. */
export function toTopic(v: string | bigint): `0x${string}` {
  const n = typeof v === 'bigint' ? v : BigInt(v);
  return ('0x' + n.toString(16).padStart(64, '0')) as `0x${string}`;
}
