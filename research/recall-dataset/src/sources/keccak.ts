// Keccak-256 (the original Keccak padding 0x01…0x80 that Ethereum uses, not NIST SHA3-256's 0x06).
// Keccak-f[1600] over 25 64-bit lanes held as BigInt. Small inputs only (selectors, topics, market ids).
// Round constants come from the LFSR rc(t) of the Keccak reference (FIPS 202 §3.2.5, algorithm 5), not a typed table.
// Test vectors: test/sources.abi.test.ts (empty string, "abc", known selectors and a Morpho market id).

const MASK64 = (1n << 64n) - 1n;

/** ρ offsets, indexed x + 5y (FIPS 202 Table 2). */
const RHO: readonly number[] = [
  0, 1, 62, 28, 27,
  36, 44, 6, 55, 20,
  3, 10, 43, 25, 39,
  41, 45, 15, 21, 8,
  18, 2, 61, 56, 14,
];

function rcBit(t: number): number {
  const m = t % 255;
  if (m === 0) return 1;
  let r = 1;
  for (let i = 1; i <= m; i++) {
    r <<= 1;
    if (r & 0x100) r ^= 0x171;
  }
  return r & 1;
}

const RC: readonly bigint[] = (() => {
  const out: bigint[] = [];
  for (let ir = 0; ir < 24; ir++) {
    let rc = 0n;
    for (let j = 0; j <= 6; j++) {
      if (rcBit(j + 7 * ir)) rc |= 1n << BigInt((1 << j) - 1);
    }
    out.push(rc);
  }
  return out;
})();

function rotl(x: bigint, n: number): bigint {
  if (n === 0) return x;
  const b = BigInt(n);
  return ((x << b) | (x >> (64n - b))) & MASK64;
}

function keccakF1600(s: bigint[]): void {
  const c = new Array<bigint>(5);
  const b = new Array<bigint>(25);
  for (let round = 0; round < 24; round++) {
    for (let x = 0; x < 5; x++) c[x] = s[x]! ^ s[x + 5]! ^ s[x + 10]! ^ s[x + 15]! ^ s[x + 20]!;
    for (let x = 0; x < 5; x++) {
      const d = c[(x + 4) % 5]! ^ rotl(c[(x + 1) % 5]!, 1);
      for (let y = 0; y < 25; y += 5) s[x + y] = s[x + y]! ^ d;
    }
    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 5; y++) {
        b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(s[x + 5 * y]!, RHO[x + 5 * y]!);
      }
    }
    for (let y = 0; y < 25; y += 5) {
      for (let x = 0; x < 5; x++) {
        s[x + y] = b[x + y]! ^ (~b[((x + 1) % 5) + y]! & MASK64 & b[((x + 2) % 5) + y]!);
      }
    }
    s[0] = s[0]! ^ RC[round]!;
  }
}

const RATE = 136; // bytes, for 256-bit output (capacity 512)

/**
 * The sponge with a chosen domain-padding byte: 0x01 = Keccak (Ethereum), 0x06 = NIST SHA3-256. The SHA3 variant
 * exists only so tests can cross-check multi-block absorption against node:crypto's sha3-256.
 */
export function keccakSponge256(data: Uint8Array, padByte: 0x01 | 0x06): Uint8Array {
  const s = new Array<bigint>(25).fill(0n);
  const padLen = RATE - (data.length % RATE);
  const msg = new Uint8Array(data.length + padLen);
  msg.set(data);
  msg[data.length] = msg[data.length]! ^ padByte;
  msg[msg.length - 1] = msg[msg.length - 1]! ^ 0x80;
  for (let off = 0; off < msg.length; off += RATE) {
    for (let i = 0; i < RATE / 8; i++) {
      let lane = 0n;
      for (let k = 7; k >= 0; k--) lane = (lane << 8n) | BigInt(msg[off + 8 * i + k]!);
      s[i] = s[i]! ^ lane;
    }
    keccakF1600(s);
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 4; i++) {
    let lane = s[i]!;
    for (let k = 0; k < 8; k++) {
      out[8 * i + k] = Number(lane & 0xffn);
      lane >>= 8n;
    }
  }
  return out;
}

export function keccak256Bytes(data: Uint8Array): Uint8Array {
  return keccakSponge256(data, 0x01);
}

export function bytesToHex(b: Uint8Array): `0x${string}` {
  let h = '0x';
  for (const x of b) h += x.toString(16).padStart(2, '0');
  return h as `0x${string}`;
}

export function hexToBytes(hex: string): Uint8Array {
  const h = hex.startsWith('0x') || hex.startsWith('0X') ? hex.slice(2) : hex;
  if (h.length % 2 !== 0) throw new Error(`hexToBytes: odd length ${h.length}`);
  if (!/^[0-9a-fA-F]*$/.test(h)) throw new Error('hexToBytes: not hex');
  const out = new Uint8Array(h.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(h.slice(2 * i, 2 * i + 2), 16);
  return out;
}

/** keccak256 of a UTF-8 string or of raw bytes / 0x-hex bytes. */
export function keccak256(input: string | Uint8Array, opts: { hex?: boolean } = {}): `0x${string}` {
  const bytes = typeof input === 'string'
    ? (opts.hex ? hexToBytes(input) : new TextEncoder().encode(input))
    : input;
  return bytesToHex(keccak256Bytes(bytes));
}

/** 4-byte function selector of a canonical signature, e.g. `balanceOf(address)` → 0x70a08231. */
export function selectorOf(signature: string): `0x${string}` {
  return keccak256(signature).slice(0, 10) as `0x${string}`;
}

/** Event topic0 of a canonical event signature. */
export function topicOf(signature: string): `0x${string}` {
  return keccak256(signature);
}
