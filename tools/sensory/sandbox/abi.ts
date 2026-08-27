// abi.ts — minimal ABI codec (no ethers/viem). Loads ABIs from the repo's
// tracked out/<Contract>.sol/<Contract>.json artifacts. Implements just enough
// ABI encoding/decoding for the value types the sandbox uses:
//   address, uint256/uintN, bool, bytes32/bytesN, bytes, string,
//   dynamic arrays T[], fixed arrays T[k], and tuples (the Fund struct).
// Plus keccak256 (pure BigInt keccak-f[1600]) for event topic0 + selectors,
// event-log decoding, and revert/custom-error decoding.

import { readFileSync, existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

// ------------------------------------------------------------------ keccak256
// Keccak-256 (Ethereum flavour: 0x01 pad, rate 136 bytes). BigInt lanes.
const RHO = [
  0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18,
  2, 61, 56, 14,
];
// dest[i] = y + 5*((2x+3y) mod 5) for lane i = x + 5y  (rho+pi combined)
const PI = [
  0, 10, 20, 5, 15, 16, 1, 11, 21, 6, 7, 17, 2, 12, 22, 23, 8, 18, 3, 13, 14,
  24, 9, 19, 4,
];
const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an,
  0x8000000080008000n, 0x000000000000808bn, 0x0000000080000001n,
  0x8000000080008081n, 0x8000000000008009n, 0x000000000000008an,
  0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n,
  0x8000000000008003n, 0x8000000000008002n, 0x8000000000000080n,
  0x000000000000800an, 0x800000008000000an, 0x8000000080008081n,
  0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const MASK64 = (1n << 64n) - 1n;
function rotl(x: bigint, n: number): bigint {
  const s = BigInt(n);
  return ((x << s) | (x >> (64n - s))) & MASK64;
}
function keccakF(A: bigint[]): void {
  for (let round = 0; round < 24; round++) {
    // theta
    const C = new Array<bigint>(5);
    for (let x = 0; x < 5; x++) C[x] = A[x] ^ A[x + 5] ^ A[x + 10] ^ A[x + 15] ^ A[x + 20];
    const D = new Array<bigint>(5);
    for (let x = 0; x < 5; x++) D[x] = C[(x + 4) % 5] ^ rotl(C[(x + 1) % 5], 1);
    for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) A[x + 5 * y] ^= D[x];
    // rho + pi
    const B = new Array<bigint>(25).fill(0n);
    for (let i = 0; i < 25; i++) B[PI[i]] = rotl(A[i], RHO[i]);
    // chi
    for (let y = 0; y < 5; y++)
      for (let x = 0; x < 5; x++)
        A[x + 5 * y] = B[x + 5 * y] ^ (~B[((x + 1) % 5) + 5 * y] & B[((x + 2) % 5) + 5 * y]);
    // iota
    A[0] ^= RC[round];
  }
}
export function keccak256(input: Uint8Array): Uint8Array {
  const rate = 136;
  const A = new Array<bigint>(25).fill(0n);
  const padLen = rate - (input.length % rate);
  const padded = new Uint8Array(input.length + padLen);
  padded.set(input);
  padded[input.length] ^= 0x01;
  padded[padded.length - 1] ^= 0x80;
  for (let off = 0; off < padded.length; off += rate) {
    for (let i = 0; i < rate / 8; i++) {
      let lane = 0n;
      for (let b = 0; b < 8; b++) lane |= BigInt(padded[off + i * 8 + b]) << BigInt(8 * b);
      A[i] ^= lane;
    }
    keccakF(A);
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 4; i++) {
    let lane = A[i];
    for (let b = 0; b < 8; b++) {
      out[i * 8 + b] = Number(lane & 0xffn);
      lane >>= 8n;
    }
  }
  return out;
}

// ------------------------------------------------------------------ hex utils
export function hexToBytes(h: string): Uint8Array {
  let s = h.startsWith("0x") ? h.slice(2) : h;
  if (s.length % 2) s = "0" + s;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.substr(i * 2, 2), 16);
  return out;
}
export function bytesToHex(b: Uint8Array): string {
  let s = "0x";
  for (let i = 0; i < b.length; i++) s += b[i].toString(16).padStart(2, "0");
  return s;
}
function concat(arrs: Uint8Array[]): Uint8Array {
  let n = 0;
  for (const a of arrs) n += a.length;
  const out = new Uint8Array(n);
  let o = 0;
  for (const a of arrs) {
    out.set(a, o);
    o += a.length;
  }
  return out;
}
function utf8(s: string): Uint8Array {
  return new TextEncoder().encode(s);
}
function word(x: bigint): Uint8Array {
  if (x < 0n) x = (1n << 256n) + x; // two's complement for ints
  const out = new Uint8Array(32);
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(x & 0xffn);
    x >>= 8n;
  }
  return out;
}
function padRight32(b: Uint8Array): Uint8Array {
  const n = Math.ceil(b.length / 32) * 32;
  const out = new Uint8Array(n);
  out.set(b);
  return out;
}

// bytes32("WETH") = 0x57455448 left-aligned (right-padded with zeros).
export function strToBytes32(s: string): string {
  const b = utf8(s);
  if (b.length > 32) throw new Error(`string too long for bytes32: ${s}`);
  const out = new Uint8Array(32);
  out.set(b);
  return bytesToHex(out);
}
export function bytes32ToStr(h: string): string {
  const b = hexToBytes(h);
  let end = b.length;
  while (end > 0 && b[end - 1] === 0) end--;
  return new TextDecoder().decode(b.slice(0, end));
}

// ------------------------------------------------------------------ ABI types
export type AbiParam = { name?: string; type: string; components?: AbiParam[]; indexed?: boolean };

function elementType(p: AbiParam): AbiParam {
  // strip the LAST array suffix from p.type
  const m = p.type.match(/^(.*)(\[(\d*)\])$/);
  if (!m) throw new Error(`not an array: ${p.type}`);
  return { type: m[1], components: p.components };
}
function arrayInfo(type: string): { dyn: boolean; fixed: boolean; size: number } | null {
  const m = type.match(/(\[(\d*)\])$/);
  if (!m) return null;
  if (m[2] === "") return { dyn: true, fixed: false, size: 0 };
  return { dyn: false, fixed: true, size: parseInt(m[2], 10) };
}
function isDynamic(p: AbiParam): boolean {
  const ai = arrayInfo(p.type);
  if (ai) {
    if (ai.dyn) return true;
    return isDynamic(elementType(p)); // fixed array is dynamic iff element is
  }
  if (p.type === "bytes" || p.type === "string") return true;
  if (p.type === "tuple") return (p.components ?? []).some(isDynamic);
  return false;
}

function encodeValue(p: AbiParam, v: any): Uint8Array {
  const ai = arrayInfo(p.type);
  if (ai) {
    const et = elementType(p);
    const arr = v as any[];
    const body = encodeSequence(arr.map(() => et), arr);
    return ai.dyn ? concat([word(BigInt(arr.length)), body]) : body;
  }
  if (p.type === "tuple") return encodeSequence(p.components ?? [], v as any[]);
  if (p.type === "bytes") {
    const b = typeof v === "string" ? hexToBytes(v) : (v as Uint8Array);
    return concat([word(BigInt(b.length)), padRight32(b)]);
  }
  if (p.type === "string") {
    const b = utf8(v as string);
    return concat([word(BigInt(b.length)), padRight32(b)]);
  }
  if (p.type === "address") {
    const b = hexToBytes(v as string);
    const out = new Uint8Array(32);
    out.set(b.slice(-20), 12);
    return out;
  }
  if (p.type === "bool") return word(v ? 1n : 0n);
  if (/^bytes\d+$/.test(p.type)) {
    const b = hexToBytes(v as string);
    const out = new Uint8Array(32);
    out.set(b.slice(0, 32));
    return out;
  }
  if (/^(u?int)(\d*)$/.test(p.type)) return word(BigInt(v));
  throw new Error(`encode: unsupported type ${p.type}`);
}

function encodeSequence(types: AbiParam[], values: any[]): Uint8Array {
  const enc = types.map((t, i) => encodeValue(t, values[i]));
  const dyn = types.map(isDynamic);
  let headLen = 0;
  for (let i = 0; i < types.length; i++) headLen += dyn[i] ? 32 : enc[i].length;
  const heads: Uint8Array[] = [];
  const tails: Uint8Array[] = [];
  let tailOff = 0;
  for (let i = 0; i < types.length; i++) {
    if (dyn[i]) {
      heads.push(word(BigInt(headLen + tailOff)));
      tails.push(enc[i]);
      tailOff += enc[i].length;
    } else {
      heads.push(enc[i]);
    }
  }
  return concat([...heads, ...tails]);
}

export function encodeParams(types: AbiParam[], values: any[]): Uint8Array {
  return encodeSequence(types, values);
}

// ------------------------------------------------------------------ decoding
function readWord(data: Uint8Array, off: number): Uint8Array {
  return data.slice(off, off + 32);
}
function toBigInt(b: Uint8Array): bigint {
  let x = 0n;
  for (let i = 0; i < b.length; i++) x = (x << 8n) | BigInt(b[i]);
  return x;
}

// Decode one value at position `off` within `data` whose head-region base is
// `base` (for computing dynamic offsets). Returns the decoded value; the
// caller advances the head cursor by 32 for every param regardless.
function decodeValue(p: AbiParam, data: Uint8Array, headOff: number, base: number): any {
  const ai = arrayInfo(p.type);
  if (p.type === "tuple") {
    if (isDynamic(p)) {
      const ptr = Number(toBigInt(readWord(data, headOff)));
      return decodeTuple(p.components ?? [], data, base + ptr);
    }
    return decodeTuple(p.components ?? [], data, headOff);
  }
  if (ai) {
    const et = elementType(p);
    if (ai.dyn) {
      const ptr = Number(toBigInt(readWord(data, headOff)));
      const len = Number(toBigInt(readWord(data, base + ptr)));
      return decodeArrayBody(et, data, base + ptr + 32, len);
    }
    // fixed array
    if (isDynamic(p)) {
      const ptr = Number(toBigInt(readWord(data, headOff)));
      return decodeArrayBody(et, data, base + ptr, ai.size);
    }
    return decodeArrayBody(et, data, headOff, ai.size);
  }
  if (p.type === "bytes" || p.type === "string") {
    const ptr = Number(toBigInt(readWord(data, headOff)));
    const len = Number(toBigInt(readWord(data, base + ptr)));
    const raw = data.slice(base + ptr + 32, base + ptr + 32 + len);
    return p.type === "string" ? new TextDecoder().decode(raw) : bytesToHex(raw);
  }
  const w = readWord(data, headOff);
  if (p.type === "address") return "0x" + bytesToHex(w.slice(12)).slice(2);
  if (p.type === "bool") return toBigInt(w) !== 0n;
  if (/^bytes\d+$/.test(p.type)) {
    const n = parseInt(p.type.slice(5), 10);
    return bytesToHex(w.slice(0, n));
  }
  if (/^uint/.test(p.type)) return toBigInt(w);
  if (/^int/.test(p.type)) {
    let x = toBigInt(w);
    if (x >= 1n << 255n) x -= 1n << 256n;
    return x;
  }
  throw new Error(`decode: unsupported type ${p.type}`);
}

function decodeArrayBody(et: AbiParam, data: Uint8Array, base: number, len: number): any[] {
  const out: any[] = [];
  const elemDyn = isDynamic(et);
  const elemHead = elemDyn ? 32 : staticSize(et);
  for (let i = 0; i < len; i++) {
    out.push(decodeValue(et, data, base + i * (elemDyn ? 32 : elemHead), base));
  }
  return out;
}

function decodeTuple(comps: AbiParam[], data: Uint8Array, base: number): any {
  const out: any = {};
  const arr: any[] = [];
  let head = base;
  for (const c of comps) {
    const v = decodeValue(c, data, head, base);
    arr.push(v);
    if (c.name) out[c.name] = v;
    head += 32; // every component consumes one head word
  }
  return comps.every((c) => c.name) ? out : arr;
}

function staticSize(p: AbiParam): number {
  const ai = arrayInfo(p.type);
  if (ai && ai.fixed) return staticSize(elementType(p)) * ai.size;
  if (p.type === "tuple") return (p.components ?? []).reduce((s, c) => s + staticSize(c), 0);
  return 32;
}

export function decodeParams(types: AbiParam[], data: Uint8Array): any[] {
  const out: any[] = [];
  let head = 0;
  for (const t of types) {
    out.push(decodeValue(t, data, head, 0));
    head += isDynamic(t) ? 32 : staticSize(t);
  }
  return out;
}

// ------------------------------------------------------------------ artifacts
const OUT_DIR = new URL("../../../out/", import.meta.url).pathname;
const artifactCache = new Map<string, any>();

export function loadArtifact(name: string): any {
  if (artifactCache.has(name)) return artifactCache.get(name);
  // Fast path: out/<name>.sol/<name>.json
  let path = join(OUT_DIR, `${name}.sol`, `${name}.json`);
  if (!existsSync(path)) {
    // Some contracts live in a differently-named .sol dir (e.g. MembraneToken
    // is emitted under out/Tokenfactory.sol/). Search out/*/<name>.json.
    path = "";
    for (const dir of readdirSync(OUT_DIR)) {
      const cand = join(OUT_DIR, dir, `${name}.json`);
      if (existsSync(cand)) {
        path = cand;
        break;
      }
    }
    if (!path) throw new Error(`artifact not found for ${name} under out/`);
  }
  const j = JSON.parse(readFileSync(path, "utf8"));
  artifactCache.set(name, j);
  return j;
}

// Canonical type string for a param (tuples expand to (t1,t2,...)).
function canonicalType(p: AbiParam): string {
  if (p.type.startsWith("tuple")) {
    const inner = "(" + (p.components ?? []).map(canonicalType).join(",") + ")";
    return inner + p.type.slice("tuple".length); // preserve [] / [k] suffix
  }
  return p.type;
}
export function canonicalSig(name: string, inputs: AbiParam[]): string {
  return `${name}(${inputs.map(canonicalType).join(",")})`;
}

// ------------------------------------------------------------------ fragments
export type Fragment = { type: string; name?: string; inputs?: AbiParam[]; outputs?: AbiParam[]; anonymous?: boolean };

export function findFunction(abi: Fragment[], name: string, argCount?: number): Fragment {
  const cands = abi.filter((f) => f.type === "function" && f.name === name && (argCount === undefined || (f.inputs ?? []).length === argCount));
  if (cands.length === 0) throw new Error(`function ${name} not found`);
  return cands[0];
}

export function selectorFromSig(sig: string): string {
  return bytesToHex(keccak256(utf8(sig)).slice(0, 4));
}

export function encodeCall(fn: Fragment, args: any[]): string {
  const sig = canonicalSig(fn.name!, fn.inputs ?? []);
  const sel = selectorFromSig(sig);
  const body = encodeParams(fn.inputs ?? [], args);
  return sel + bytesToHex(body).slice(2);
}

export function decodeReturn(fn: Fragment, dataHex: string): any[] {
  const data = hexToBytes(dataHex);
  if (data.length === 0) return [];
  return decodeParams(fn.outputs ?? [], data);
}

// ------------------------------------------------------------------ events/errors
export type EventDef = { name: string; inputs: AbiParam[]; topic0: string; contract: string };
export type ErrorDef = { name: string; inputs: AbiParam[]; selector: string };

// Build a topic0 -> event map and selector -> error map from a set of contracts.
export function buildEventIndex(contractNames: string[]): {
  events: Map<string, EventDef>;
  errors: Map<string, ErrorDef>;
} {
  const events = new Map<string, EventDef>();
  const errors = new Map<string, ErrorDef>();
  // standard revert shapes
  errors.set("0x08c379a0", { name: "Error", inputs: [{ type: "string", name: "reason" }], selector: "0x08c379a0" });
  errors.set("0x4e487b71", { name: "Panic", inputs: [{ type: "uint256", name: "code" }], selector: "0x4e487b71" });
  for (const cn of contractNames) {
    let abi: Fragment[];
    try {
      abi = loadArtifact(cn).abi;
    } catch {
      continue;
    }
    for (const f of abi) {
      if (f.type === "event") {
        const sig = canonicalSig(f.name!, f.inputs ?? []);
        const topic0 = bytesToHex(keccak256(utf8(sig)));
        if (!events.has(topic0)) events.set(topic0, { name: f.name!, inputs: f.inputs ?? [], topic0, contract: cn });
      } else if (f.type === "error") {
        const sig = canonicalSig(f.name!, f.inputs ?? []);
        const sel = selectorFromSig(sig);
        if (!errors.has(sel)) errors.set(sel, { name: f.name!, inputs: f.inputs ?? [], selector: sel });
      }
    }
  }
  return { events, errors };
}

function stringifyDeep(v: any): any {
  if (typeof v === "bigint") return v.toString();
  if (Array.isArray(v)) return v.map(stringifyDeep);
  if (v && typeof v === "object") {
    const o: any = {};
    for (const k of Object.keys(v)) o[k] = stringifyDeep(v[k]);
    return o;
  }
  return v;
}

export function decodeLog(
  log: { topics: string[]; data: string },
  events: Map<string, EventDef>,
): { name: string; args: Record<string, string> } | null {
  if (log.topics.length === 0) return null;
  const def = events.get(log.topics[0]);
  if (!def) return null;
  const args: Record<string, string> = {};
  const indexed = def.inputs.filter((i) => i.indexed);
  const nonIndexed = def.inputs.filter((i) => !i.indexed);
  // indexed topics start at topics[1]
  indexed.forEach((inp, i) => {
    const topic = log.topics[i + 1];
    if (topic === undefined) return;
    // dynamic indexed types are hashed; keep raw. static: decode the 32-byte word.
    const v = decodeStaticTopic(inp, hexToBytes(topic));
    args[inp.name ?? `arg${i}`] = fmtScalar(v);
  });
  const data = hexToBytes(log.data);
  if (nonIndexed.length && data.length) {
    const vals = decodeParams(nonIndexed, data);
    nonIndexed.forEach((inp, i) => {
      const v = stringifyDeep(vals[i]);
      args[inp.name ?? `d${i}`] = typeof v === "object" ? JSON.stringify(v) : String(v);
    });
  }
  return { name: def.name, args };
}

function decodeStaticTopic(p: AbiParam, w: Uint8Array): any {
  if (p.type === "address") return "0x" + bytesToHex(w.slice(12)).slice(2);
  if (p.type === "bool") return toBigInt(w) !== 0n;
  if (/^bytes\d+$/.test(p.type)) return bytesToHex(w.slice(0, parseInt(p.type.slice(5), 10)));
  if (/^u?int/.test(p.type)) return toBigInt(w);
  if (p.type === "bytes" || p.type === "string") return bytesToHex(w); // hashed
  return bytesToHex(w);
}
function fmtScalar(v: any): string {
  if (typeof v === "bigint") return v.toString();
  if (typeof v === "boolean") return v ? "true" : "false";
  return String(v);
}

export function decodeRevert(dataHex: string | undefined | null, errors: Map<string, ErrorDef>): string | null {
  if (!dataHex || dataHex === "0x" || dataHex.length < 10) return dataHex ? `raw:${dataHex}` : null;
  const sel = dataHex.slice(0, 10);
  const def = errors.get(sel);
  if (!def) return `unknown_error(${sel})`;
  try {
    const body = hexToBytes("0x" + dataHex.slice(10));
    const vals = decodeParams(def.inputs, body);
    const parts = def.inputs.map((inp, i) => `${inp.name ?? "a" + i}=${JSON.stringify(stringifyDeep(vals[i]))}`);
    return parts.length ? `${def.name}(${parts.join(",")})` : `${def.name}()`;
  } catch {
    return `${def.name}(?)`;
  }
}

export { stringifyDeep };
