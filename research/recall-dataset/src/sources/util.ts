// Shared helpers for the offline loaders: cache paths, JSON reads, wallet hashing, and a block clock that maps
// timestamps to block numbers from (block, ts) anchors.
//
// Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §7.1 (wallets stored as salted hashes, raw address only in the
// internal store) and §5 ("Block numbers marked ~ are slot-time estimates").

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';

/**
 * Root of the pinned offline sources (`scripts/fetch-sources.sh` writes them). Override with env RCD_CACHE_DIR.
 * Default: <package>/.cache, resolved relative to this file (src/sources/ → ../../.cache).
 */
export function cacheRoot(env: Record<string, string | undefined> = process.env): string {
  const o = env.RCD_CACHE_DIR;
  if (o && o.length > 0) return o;
  return fileURLToPath(new URL('../../.cache/', import.meta.url));
}

export function cachePath(...parts: string[]): string {
  return join(cacheRoot(), ...parts);
}

export function readJson<T>(path: string): T {
  return JSON.parse(readFileSync(path, 'utf8')) as T;
}

// ---------------------------------------------------------------------------------------------------------------
// Wallet hashing (spec §7.1: "wallets are stored as salted hashes, with the raw address only in the internal store")
// ---------------------------------------------------------------------------------------------------------------

/**
 * DEV SALT — an assumption, not code-backed. Used only when env RCD_SALT is unset. Hashes made with it are NOT
 * private (the salt is in the repo) and must not be published; every loader that hashes reports `hashSalt: 'dev'`.
 */
export const DEV_SALT = 'rcd-dev-salt-not-for-publication';

export type SaltSource = 'env' | 'dev';

export function resolveSalt(env: Record<string, string | undefined> = process.env): { salt: string; source: SaltSource } {
  const s = env.RCD_SALT;
  if (s && s.length > 0) return { salt: s, source: 'env' };
  return { salt: DEV_SALT, source: 'dev' };
}

/** sha256(salt ‖ ':' ‖ lowercase address), hex. Addresses are case-normalized so checksummed and lowercase agree. */
export function walletHash(address: string, salt: string): string {
  return createHash('sha256').update(`${salt}:${address.toLowerCase()}`).digest('hex');
}

// ---------------------------------------------------------------------------------------------------------------
// Numbers
// ---------------------------------------------------------------------------------------------------------------

/** Raw integer (bigint or decimal string) → float units. Exact for |raw| < 2^53; float rounding beyond. */
export function toUnits(raw: bigint | string | number, decimals: number): number {
  const b = typeof raw === 'bigint' ? raw : BigInt(raw);
  const neg = b < 0n;
  const a = neg ? -b : b;
  const base = 10n ** BigInt(decimals);
  const v = Number(a / base) + Number(a % base) / Number(base);
  return neg ? -v : v;
}

export function median(xs: readonly number[]): number | null {
  if (xs.length === 0) return null;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 === 1 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
}

// ---------------------------------------------------------------------------------------------------------------
// Block clock
// ---------------------------------------------------------------------------------------------------------------

/** Post-merge Ethereum slot time. Consensus constant (12 s slots); used only to interpolate between anchors. */
export const SLOT_SECONDS = 12;

export interface BlockAnchor { block: number; ts: number; source: string }

export interface BlockEstimate { block: number; estimated: boolean }

/**
 * Maps a timestamp to a block from observed (block, ts) anchors. Exact when `ts` equals an anchor's ts; otherwise the
 * block is interpolated linearly between the surrounding anchors (which absorbs missed slots between them) and
 * flagged `estimated`. Outside the anchor range it extrapolates at SLOT_SECONDS per block, also `estimated`.
 */
export class BlockClock {
  readonly anchors: BlockAnchor[];

  constructor(anchors: readonly BlockAnchor[]) {
    const byBlock = new Map<number, BlockAnchor>();
    for (const a of anchors) if (!byBlock.has(a.block)) byBlock.set(a.block, a);
    this.anchors = [...byBlock.values()].sort((a, b) => a.block - b.block);
    if (this.anchors.length === 0) throw new Error('BlockClock: no anchors');
    for (let i = 1; i < this.anchors.length; i++) {
      if (this.anchors[i]!.ts < this.anchors[i - 1]!.ts) {
        throw new Error(`BlockClock: anchors not monotone at block ${this.anchors[i]!.block}`);
      }
    }
  }

  /** The last block whose timestamp is ≤ ts (estimated unless an anchor has exactly this ts). */
  blockAt(ts: number): BlockEstimate {
    const a = this.anchors;
    let exact: BlockAnchor | null = null;
    for (const x of a) if (x.ts === ts) exact = x; // last block with that ts
    if (exact) return { block: exact.block, estimated: false };
    if (ts < a[0]!.ts) return { block: a[0]!.block - Math.ceil((a[0]!.ts - ts) / SLOT_SECONDS), estimated: true };
    const last = a[a.length - 1]!;
    if (ts > last.ts) return { block: last.block + Math.floor((ts - last.ts) / SLOT_SECONDS), estimated: true };
    let lo = 0;
    let hi = a.length - 1;
    while (hi - lo > 1) {
      const mid = (lo + hi) >> 1;
      if (a[mid]!.ts <= ts) lo = mid; else hi = mid;
    }
    const l = a[lo]!;
    const h = a[hi]!;
    const frac = (ts - l.ts) / (h.ts - l.ts);
    const b = l.block + Math.floor(frac * (h.block - l.block));
    return { block: Math.min(Math.max(b, l.block), h.block - 1), estimated: true };
  }

  /** Timestamp of a block (estimated unless it is an anchor). */
  tsAt(block: number): { ts: number; estimated: boolean } {
    const a = this.anchors;
    const hit = a.find((x) => x.block === block);
    if (hit) return { ts: hit.ts, estimated: false };
    if (block < a[0]!.block) return { ts: a[0]!.ts - (a[0]!.block - block) * SLOT_SECONDS, estimated: true };
    const last = a[a.length - 1]!;
    if (block > last.block) return { ts: last.ts + (block - last.block) * SLOT_SECONDS, estimated: true };
    let lo = 0;
    let hi = a.length - 1;
    while (hi - lo > 1) {
      const mid = (lo + hi) >> 1;
      if (a[mid]!.block <= block) lo = mid; else hi = mid;
    }
    const l = a[lo]!;
    const h = a[hi]!;
    return { ts: Math.round(l.ts + ((block - l.block) * (h.ts - l.ts)) / (h.block - l.block)), estimated: true };
  }
}
