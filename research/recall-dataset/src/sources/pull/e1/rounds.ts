// Chainlink round log for E1 (task: "Chainlink ETH/USD, USDe/USD and any feed used by the liquidated Aave positions: round
// data at every block where a new round lands in the window (from AnswerUpdated logs of the aggregators)"; spec §7.2: the
// census's chainlink_rounds.csv holds feed, updated_at_ts, block_number, log_index, answer_float; §8.2 gate 1 tier = raw).
// One row per AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt) of each aggregator over the
// census window, plus one `seed` row per aggregator: its latestRoundData() at the block before the window (the round in
// force when the window opens). Aggregators are the leaves the feed graph reached (Aave sources of every liquidated asset,
// the CHAINLINK_PROXIES), read at the window's first and last block (a proxy that changed aggregator contributes both).

import { decodeLog, type EventParam } from '../../abi.ts';
import type { ChainRow } from '../../chainStore.ts';
import { getLogs, hexToNumber, type RpcClient } from '../../rpc.ts';
import { callAt, unitsOf, type PinnedCall } from './calls.ts';
import type { FeedNode } from './feeds.ts';
import { E1_EV, E1_FN } from './selectors.ts';

const EP = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });
export const ANSWER_UPDATED_PARAMS: readonly EventParam[] = [EP('int256', 'current', true), EP('uint256', 'roundId', true), EP('uint256', 'updatedAt')];

export interface Aggregator { address: string; description: string | null; decimals: number; proxies: string[] }

/** Aggregators behind the feed graph: every chainlink_proxy's aggregator pointer and every chainlink_aggregator node. */
export function aggregatorsOf(nodes: ReadonlyMap<string, FeedNode>): Aggregator[] {
  const out = new Map<string, Aggregator>();
  for (const n of nodes.values()) {
    if (n.type === 'chainlink_proxy' && n.pointers.aggregator) {
      const a = n.pointers.aggregator;
      const agg = nodes.get(a);
      const e = out.get(a) ?? { address: a, description: agg?.description ?? n.description, decimals: agg?.decimals ?? n.decimals ?? -1, proxies: [] };
      if (!e.proxies.includes(n.address)) e.proxies.push(n.address);
      out.set(a, e);
    } else if (n.type === 'chainlink_aggregator' && !out.has(n.address)) {
      out.set(n.address, { address: n.address, description: n.description, decimals: n.decimals ?? -1, proxies: [] });
    }
  }
  for (const e of out.values()) {
    if (e.decimals < 0) throw new Error(`pull e1: decimals of aggregator ${e.address} unknown (never guessed)`);
    e.proxies.sort();
  }
  return [...out.values()].sort((a, b) => (a.address < b.address ? -1 : 1));
}

export interface Round { aggregator: string; block: number; txIndex: number; logIndex: number; txHash: string; roundId: bigint; answer: bigint; updatedAt: bigint }

export async function pullRounds(c: RpcClient, aggs: readonly string[], fromBlock: number, toBlock: number): Promise<Round[]> {
  if (aggs.length === 0) return [];
  const logs = await getLogs(c, { address: [...aggs], topics: [E1_EV.answerUpdated.hash], fromBlock, toBlock });
  return logs.filter((l) => !l.removed).map((l) => {
    const d = decodeLog('AnswerUpdated', ANSWER_UPDATED_PARAMS, l);
    return {
      aggregator: l.address.toLowerCase(), block: hexToNumber(l.blockNumber), txIndex: hexToNumber(l.transactionIndex), logIndex: hexToNumber(l.logIndex),
      txHash: l.transactionHash.toLowerCase(), roundId: d.roundId as bigint, answer: d.current as bigint, updatedAt: d.updatedAt as bigint,
    };
  }).sort((a, b) => (a.aggregator < b.aggregator ? -1 : a.aggregator > b.aggregator ? 1 : a.block - b.block || a.logIndex - b.logIndex));
}

export interface Seed { aggregator: string; block: number; roundId: bigint; answer: bigint; startedAt: bigint; updatedAt: bigint }

/** latestRoundData() of each aggregator at `block` (the round in force after that block). */
export async function seeds(c: RpcClient, aggs: readonly string[], block: number): Promise<Seed[]> {
  const r = await callAt(c, aggs.map((a): PinnedCall => ({ to: a, sig: E1_FN.latestRoundData.sig, returns: ['uint80', 'int256', 'uint256', 'uint256', 'uint80'], block })));
  return aggs.map((a, i) => {
    const x = r[i]!;
    if (!x.ok) throw new Error(`pull e1: latestRoundData of ${a} at ${block}: ${x.error}`);
    const v = x.values as bigint[];
    return { aggregator: a, block, roundId: v[0]!, answer: v[1]!, startedAt: v[2]!, updatedAt: v[3]! };
  });
}

export const ROUND_COLUMNS = [
  'aggregator', 'block', 'log_index', 'kind', 'feed', 'proxies', 'decimals', 'ts', 'tx_index', 'tx_hash', 'round_id', 'answer_raw', 'answer',
  'updated_at', 'in_ev1_window',
] as const;

export function roundRows(o: { aggs: readonly Aggregator[]; rounds: readonly Round[]; seeds: readonly Seed[]; ts: ReadonlyMap<number, number>; ev1: { fromBlock: number; toBlock: number } }): ChainRow[] {
  const meta = new Map(o.aggs.map((a) => [a.address, a]));
  const rows: ChainRow[] = [];
  for (const s of o.seeds) {
    const a = meta.get(s.aggregator)!;
    rows.push({
      aggregator: s.aggregator, block: s.block, log_index: -1, kind: 'seed', feed: a.description, proxies: a.proxies, decimals: a.decimals,
      ts: o.ts.get(s.block) ?? null, tx_index: null, tx_hash: null, round_id: s.roundId, answer_raw: s.answer, answer: unitsOf(s.answer, a.decimals),
      updated_at: Number(s.updatedAt), in_ev1_window: false,
    });
  }
  for (const r of o.rounds) {
    const a = meta.get(r.aggregator)!;
    const ts = o.ts.get(r.block);
    if (ts === undefined) throw new Error(`pull e1: no timestamp for round block ${r.block}`);
    rows.push({
      aggregator: r.aggregator, block: r.block, log_index: r.logIndex, kind: 'round', feed: a.description, proxies: a.proxies, decimals: a.decimals,
      ts, tx_index: r.txIndex, tx_hash: r.txHash, round_id: r.roundId, answer_raw: r.answer, answer: unitsOf(r.answer, a.decimals),
      updated_at: Number(r.updatedAt), in_ev1_window: r.block >= o.ev1.fromBlock && r.block <= o.ev1.toBlock,
    });
  }
  return rows;
}

/**
 * The round in force for an event in block N at log index L (spec §7.2, the harness rule): the last round with block < N, or
 * block = N and log index < L; the seed when none. Rounds must be one aggregator's, sorted by (block, log index).
 */
export function roundInForce<T extends { block: number; logIndex: number }>(rounds: readonly T[], seed: T | null, block: number, logIndex: number): T | null {
  let cur = seed;
  for (const r of rounds) {
    if (r.block < block || (r.block === block && r.logIndex < logIndex)) cur = r;
    else break;
  }
  return cur;
}
