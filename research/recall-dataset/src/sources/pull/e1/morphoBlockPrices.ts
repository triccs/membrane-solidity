// Every-block price() reads of one Morpho oracle (spec §4.1: t_breach is the first BLOCK with L > M, and the keeper call
// lands at the first block ≥ t_breach + k_first). The E1 pull's morpho_oracle_paths grid samples price() every 5 blocks
// in the crash and every 50 after it, so a breach or a call between two samples is late by up to one grid step. This
// reader reads price() at EVERY block of a range, and the timestamps of the blocks the build has no table for, and
// prints them in the run-length form `src/replay/e1morpho.ts` E1M_BLOCK_READS records (the build makes no RPC call).
//
//   NODE_USE_ENV_PROXY=1 node --experimental-strip-types src/sources/pull/e1/morphoBlockPrices.ts \
//     --oracle=0xe47e36457d0cf83a74ae1e45382b7a044f7abd99 --from=23549570 --to=23552870 --ts-from=23552571
//
// Reads go through sources/rpc.ts clientFromEnv() and its response cache (`.cache/rpc/`), so a re-run costs cache reads
// only. Each run boundary (the first block of a run and the block before it) is read again on a second endpoint,
// uncached (RpcClient.endpoints()), and a mismatch throws.

import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';
import { clientFromEnv, describeClient, getBlockTimestamps, type RpcClient } from '../../rpc.ts';
import { callAt, type PinnedCall } from './calls.ts';
import { FN } from '../selectors.ts';
import { priceRuns, seriesSha256, tsAnchors, type PriceRun, type TsAnchor } from '../../blockRuns.ts';

export interface BlockPriceRead {
  oracle: string;
  fromBlock: number;
  toBlock: number;
  reads: number;
  sha256: string;
  runs: PriceRun[];
  /** Timestamps of [tsFrom, toBlock] (blocks the build's tables do not hold), as anchors. */
  tsFrom: number | null;
  tsAnchors: TsAnchor[];
  client: string;
  crosscheck: { host: string; blocks: number; mismatches: number };
}

/** price() of `oracle` at every block of [from, to], and the run boundaries re-read on a second endpoint. */
export async function readOracleEveryBlock(c: RpcClient, oracle: string, from: number, to: number, tsFrom: number | null,
  log: (m: string) => void = () => {}): Promise<BlockPriceRead> {
  if (!(to >= from)) throw new Error('morphoBlockPrices: --to must be ≥ --from');
  const calls: PinnedCall[] = [];
  for (let b = from; b <= to; b++) calls.push({ to: oracle, sig: FN.oraclePrice.sig, returns: ['uint256'], block: b });
  const res = await callAt(c, calls, (d, n) => log(`price() ${d}/${n}`));
  const prices = res.map((r, i) => {
    if (!r.ok) throw new Error(`morphoBlockPrices: price() at block ${from + i} failed: ${r.error}`);
    return r.values[0] as bigint;
  });
  const runs = priceRuns(from, prices);
  // Second endpoint, uncached: every run boundary (first block of each run after the first, and the block before it).
  const eps = c.endpoints();
  const second = eps.length > 1 ? eps[1]! : eps[0]!;
  const check = [...new Set(runs.slice(1).flatMap((r) => [r.block - 1, r.block]))].sort((a, b) => a - b);
  const res2 = await callAt(second, check.map((b): PinnedCall => ({ to: oracle, sig: FN.oraclePrice.sig, returns: ['uint256'], block: b })));
  let mismatches = 0;
  res2.forEach((r, i) => {
    const b = check[i]!;
    if (!r.ok || (r.values[0] as bigint) !== prices[b - from]) mismatches++;
  });
  if (mismatches > 0) throw new Error(`morphoBlockPrices: ${mismatches} run-boundary reads differ on ${second.hosts.join(',')}`);
  let anchors: TsAnchor[] = [];
  if (tsFrom !== null) {
    const blocks: number[] = [];
    for (let b = tsFrom; b <= to; b++) blocks.push(b);
    const tsMap = await getBlockTimestamps(c, blocks);
    anchors = tsAnchors(tsFrom, blocks.map((b) => tsMap.get(b)!));
  }
  return {
    oracle, fromBlock: from, toBlock: to, reads: prices.length, sha256: seriesSha256(from, prices), runs, tsFrom, tsAnchors: anchors,
    client: describeClient(c), crosscheck: { host: second.hosts.join(','), blocks: check.length, mismatches },
  };
}

function arg(name: string): string | undefined {
  const a = process.argv.find((x) => x.startsWith(`--${name}=`));
  return a ? a.slice(name.length + 3) : undefined;
}

const isMain = process.argv[1] !== undefined && fileURLToPath(import.meta.url) === resolve(process.argv[1]);
if (isMain) {
  const oracle = arg('oracle');
  const from = Number(arg('from'));
  const to = Number(arg('to'));
  const tsFromArg = arg('ts-from');
  if (!oracle || !Number.isInteger(from) || !Number.isInteger(to)) {
    console.error('usage: morphoBlockPrices.ts --oracle=0x… --from=<block> --to=<block> [--ts-from=<block>]');
    process.exit(2);
  }
  const c = clientFromEnv(process.env, { log: (m) => console.error(m) });
  const r = await readOracleEveryBlock(c, oracle.toLowerCase(), from, to, tsFromArg === undefined ? null : Number(tsFromArg), (m) => console.error(m));
  const st = c.stats();
  console.log(JSON.stringify({ ...r, rpc: { calls: st.calls, cache: st.cache } }, null, 1));
}
