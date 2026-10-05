// LIVE reader for the E3 mechanism analysis (analysis/e3-mechanism.md). It is the only part of the analysis that
// touches the network. It reads, block-pinned, what the committed data/chain/e3 tables do not hold:
//   1. the AaveOracle source of every asset the 214 pure USD loops post or owe (and rsETH / WETH as the contrast),
//      probed for its adapter type (CAPO ratio adapter, stable cap adapter, Pendle linear-discount adapter, Chainlink
//      feed), with every inner aggregator, at the E3 start block and the E3 end block;
//   2. at every E3 keeper tick (hourly, the replay's own grid): AaveOracle.getAssetsPrices for those assets, each
//      ratio adapter's getRatio(), each Pendle adapter's getCurrentDiscount(), each feed's latestAnswer(),
//      Pool.getReserveNormalizedVariableDebt of the debt assets and Pool.getReserveNormalizedIncome of every priced asset;
//   3. Pool.getUserAccountData and getUserEMode of all 214 loops at the start and end blocks, and getUserAccountData of
//      every loop at every tick;
//   4. the e-mode category configs the loops use, at the start and end blocks;
//   5. the e-mode and account totals of each USDC borrower of ≥ $1M between the exploit and the full lock;
//   6. every Pool LiquidationCall log in the window (the loops matched by user, recorded by position_key).
// Output: analysis/e3-chain-reads.json.gz (gzip JSON; raw integers as decimal strings; wallets by position_key, never by address).
//
// Run (behind the container proxy):
//   NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings analysis/scripts/e3ChainReads.ts
// FORK_URL / RECORDER_RPC_URL select a keyed endpoint (only its host is recorded); otherwise the public pool. Responses
// are cached under .cache/rpc (src/sources/rpc.ts), and each read's serving host is taken from that cache entry.

import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { gzipSync } from 'node:zlib';
import { fileURLToPath } from 'node:url';
import { decodeAbi, encodeCall } from '../../src/sources/abi.ts';
import type { AbiValue } from '../../src/sources/abi.ts';
import { blockTag, clientFromEnv, createRpcCache, defaultRpcCacheDir, describeClient, getLogs } from '../../src/sources/rpc.ts';
import { EV } from '../../src/sources/pull/selectors.ts';
import type { RpcCall } from '../../src/sources/rpc.ts';
import { loadE3Inputs } from '../../src/replay/e3.ts';
import { loadChainTable } from '../../src/sources/chain.ts';
import {
  AAVE_ORACLE, AAVE_POOL, E3_DEBT_SYMBOLS, E3_END_BLOCK, E3_PRICE_SYMBOLS, E3_START_BLOCK, reserveAddresses, tickGrid,
} from './e3Common.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
export const CHAIN_READS_PATH = join(HERE, '..', 'e3-chain-reads.json.gz');

/** Getters tried on every oracle source and inner aggregator (a revert means the contract does not have it). */
export const ADAPTER_PROBES: readonly { sig: string; returns: readonly string[] }[] = [
  { sig: 'description()', returns: ['string'] },
  { sig: 'decimals()', returns: ['uint8'] },
  { sig: 'latestAnswer()', returns: ['int256'] },
  { sig: 'BASE_TO_USD_AGGREGATOR()', returns: ['address'] },
  { sig: 'RATIO_PROVIDER()', returns: ['address'] },
  { sig: 'RATIO_DECIMALS()', returns: ['uint8'] },
  { sig: 'getRatio()', returns: ['int256'] },
  { sig: 'getSnapshotRatio()', returns: ['uint256'] },
  { sig: 'getSnapshotTimestamp()', returns: ['uint256'] },
  { sig: 'getMaxRatioGrowthPerSecond()', returns: ['uint256'] },
  { sig: 'getMaxYearlyGrowthRatePercent()', returns: ['uint256'] },
  { sig: 'isCapped()', returns: ['bool'] },
  { sig: 'ASSET_TO_USD_AGGREGATOR()', returns: ['address'] },
  { sig: 'getPriceCap()', returns: ['int256'] },
  { sig: 'PENDLE_PRINCIPAL_TOKEN()', returns: ['address'] },
  { sig: 'MATURITY()', returns: ['uint256'] },
  { sig: 'discountRatePerYear()', returns: ['uint64'] },
  { sig: 'MAX_DISCOUNT_RATE_PER_YEAR()', returns: ['uint64'] },
  { sig: 'getCurrentDiscount()', returns: ['uint256'] },
  { sig: 'aggregator()', returns: ['address'] },
  { sig: 'latestRoundData()', returns: ['uint80', 'int256', 'uint256', 'uint256', 'uint80'] },
];
const INNER_KEYS = ['BASE_TO_USD_AGGREGATOR()', 'ASSET_TO_USD_AGGREGATOR()'];
/** LiquidationCall(address,address,address,uint256,uint256,address,bool) topic (src/sources/pull/selectors.ts EV). */
export const LIQUIDATION_CALL_TOPIC = EV.aaveLiquidationCall.hash;
/** USDC borrows at or above this size (raw, 6 decimals: $1M) between the exploit and the full lock get a borrower read. */
export const LARGE_BORROW_RAW = 1_000_000_000_000n;

export interface StaticRead { block: number; to: string; sig: string; arg: string | null; ok: boolean; values: string[] | null; host: string | null }

function show(v: AbiValue): string {
  if (typeof v === 'bigint') return v.toString();
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  if (Array.isArray(v)) return JSON.stringify(v.map(show));
  return String(v).toLowerCase();
}

async function main(): Promise<void> {
  const log = (m: string): void => { process.stderr.write(`${m}\n`); };
  const c = clientFromEnv(process.env, { log });
  const cache = createRpcCache(defaultRpcCacheDir());
  const inp = loadE3Inputs();
  const addr = reserveAddresses();
  const ticks = tickGrid(inp);
  const pos = loadChainTable('e3', 'positions_start');
  const userOf = new Map(pos.map((p) => [p.position_key, p.user.toLowerCase()]));
  const loopKeys = inp.subjects.map((s) => s.key).sort();
  const hostOfCall = (call: RpcCall): string | null => cache.get(call)?.host ?? null;

  /** One batch of typed eth_calls, each at its own block; returns decoded values or null per call. */
  async function calls(list: readonly { to: string; sig: string; args?: readonly AbiValue[]; returns: readonly string[]; block: number }[]):
    Promise<{ ok: boolean; values: AbiValue[] | null; host: string | null }[]> {
    const out: { ok: boolean; values: AbiValue[] | null; host: string | null }[] = [];
    const CHUNK = 2_000;
    for (let i = 0; i < list.length; i += CHUNK) {
      const part = list.slice(i, i + CHUNK);
      const rpc: RpcCall[] = part.map((x) => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] }));
      const res = await c.batch(rpc);
      res.forEach((r, k) => {
        if (!r.ok || typeof r.result !== 'string' || r.result === '0x') { out.push({ ok: false, values: null, host: null }); return; }
        try {
          out.push({ ok: true, values: decodeAbi(part[k]!.returns, r.result), host: hostOfCall(rpc[k]!) });
        } catch {
          out.push({ ok: false, values: null, host: null });
        }
      });
      log(`e3ChainReads: ${Math.min(list.length, i + CHUNK)}/${list.length}`);
    }
    return out;
  }

  // 1. Oracle sources and adapter structure at the start and end blocks.
  const staticReads: StaticRead[] = [];
  const blocks = [E3_START_BLOCK, E3_END_BLOCK];
  const sourceOf: Record<string, Record<number, string>> = {};
  for (const b of blocks) {
    const r = await calls(E3_PRICE_SYMBOLS.map((s) => ({ to: AAVE_ORACLE, sig: 'getSourceOfAsset(address)', args: [addr.get(s)!], returns: ['address'], block: b })));
    E3_PRICE_SYMBOLS.forEach((s, i) => {
      const v = r[i]!;
      staticReads.push({ block: b, to: AAVE_ORACLE, sig: 'getSourceOfAsset(address)', arg: s, ok: v.ok, values: v.values ? v.values.map(show) : null, host: v.host });
      if (v.ok) (sourceOf[s] ??= {})[b] = show(v.values![0]!);
    });
    const p = await calls(E3_PRICE_SYMBOLS.map((s) => ({ to: AAVE_ORACLE, sig: 'getAssetPrice(address)', args: [addr.get(s)!], returns: ['uint256'], block: b })));
    E3_PRICE_SYMBOLS.forEach((s, i) => {
      const v = p[i]!;
      staticReads.push({ block: b, to: AAVE_ORACLE, sig: 'getAssetPrice(address)', arg: s, ok: v.ok, values: v.values ? v.values.map(show) : null, host: v.host });
    });
  }
  const probed = new Set<string>();
  const codeInfo: Record<string, { block: number; size: number; sha256: string }> = {};
  let frontier = [...new Set(Object.values(sourceOf).flatMap((m) => Object.values(m)))];
  for (let depth = 0; depth < 4 && frontier.length > 0; depth++) {
    const next: string[] = [];
    for (const b of blocks) {
      const list = frontier.flatMap((a) => ADAPTER_PROBES.map((pr) => ({ to: a, sig: pr.sig, returns: pr.returns, block: b })));
      const r = await calls(list);
      list.forEach((x, i) => {
        const v = r[i]!;
        staticReads.push({ block: b, to: x.to, sig: x.sig, arg: null, ok: v.ok, values: v.values ? v.values.map(show) : null, host: v.host });
        if (v.ok && INNER_KEYS.includes(x.sig)) next.push(show(v.values![0]!));
      });
    }
    for (const a of frontier) {
      probed.add(a);
      const code = (await c.request('eth_getCode', [a, blockTag(E3_START_BLOCK)])) as string;
      const bytes = Buffer.from(code.slice(2), 'hex');
      codeInfo[a] = { block: E3_START_BLOCK, size: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') };
    }
    frontier = [...new Set(next)].filter((a) => !probed.has(a));
  }

  // 2. Series at every tick.
  const ok = (to: string, sig: string, b: number): boolean => staticReads.some((r) => r.to === to && r.sig === sig && r.block === b && r.ok);
  const startSources = E3_PRICE_SYMBOLS.map((s) => sourceOf[s]?.[E3_START_BLOCK]).filter((x): x is string => !!x);
  const ratioAdapters = [...new Set(startSources.filter((a) => ok(a, 'getRatio()', E3_START_BLOCK)))].sort();
  const pendleAdapters = [...new Set(startSources.filter((a) => ok(a, 'getCurrentDiscount()', E3_START_BLOCK)))].sort();
  const leafFeeds = [...probed].filter((a) => ok(a, 'latestAnswer()', E3_START_BLOCK)).sort();
  const assetList = E3_PRICE_SYMBOLS.map((s) => addr.get(s)!);
  const tickCalls = ticks.flatMap((t) => [
    { to: AAVE_ORACLE, sig: 'getAssetsPrices(address[])', args: [assetList], returns: ['uint256[]'], block: t.block },
    ...ratioAdapters.map((a) => ({ to: a, sig: 'getRatio()', returns: ['int256'], block: t.block })),
    ...pendleAdapters.map((a) => ({ to: a, sig: 'getCurrentDiscount()', returns: ['uint256'], block: t.block })),
    ...leafFeeds.map((a) => ({ to: a, sig: 'latestAnswer()', returns: ['int256'], block: t.block })),
    ...E3_DEBT_SYMBOLS.map((s) => ({ to: AAVE_POOL, sig: 'getReserveNormalizedVariableDebt(address)', args: [addr.get(s)!], returns: ['uint256'], block: t.block })),
    ...E3_PRICE_SYMBOLS.map((s) => ({ to: AAVE_POOL, sig: 'getReserveNormalizedIncome(address)', args: [addr.get(s)!], returns: ['uint256'], block: t.block })),
  ]);
  const tr = await calls(tickCalls);
  const per = 1 + ratioAdapters.length + pendleAdapters.length + leafFeeds.length + E3_DEBT_SYMBOLS.length + E3_PRICE_SYMBOLS.length;
  const hostCount: Record<string, number> = {};
  const countHost = (h: string | null): void => { const k = h ?? 'unattributed'; hostCount[k] = (hostCount[k] ?? 0) + 1; };
  const val = (i: number): string | null => { const v = tr[i]!; countHost(v.host); return v.ok ? show(v.values![0]!) : null; };
  const series = {
    prices_raw: [] as (string[] | null)[],
    ratio: Object.fromEntries(ratioAdapters.map((a) => [a, [] as (string | null)[]])),
    pendle_discount: Object.fromEntries(pendleAdapters.map((a) => [a, [] as (string | null)[]])),
    feed_answer: Object.fromEntries(leafFeeds.map((a) => [a, [] as (string | null)[]])),
    debt_index_ray: Object.fromEntries(E3_DEBT_SYMBOLS.map((s) => [s, [] as (string | null)[]])),
    income_index_ray: Object.fromEntries(E3_PRICE_SYMBOLS.map((s) => [s, [] as (string | null)[]])),
  };
  ticks.forEach((_, k) => {
    let i = k * per;
    const pv = tr[i]!;
    countHost(pv.host);
    series.prices_raw.push(pv.ok ? (pv.values![0] as AbiValue[]).map(show) : null);
    i++;
    for (const a of ratioAdapters) series.ratio[a]!.push(val(i++));
    for (const a of pendleAdapters) series.pendle_discount[a]!.push(val(i++));
    for (const a of leafFeeds) series.feed_answer[a]!.push(val(i++));
    for (const s of E3_DEBT_SYMBOLS) series.debt_index_ray[s]!.push(val(i++));
    for (const s of E3_PRICE_SYMBOLS) series.income_index_ray[s]!.push(val(i++));
  });

  // 3. Accounts.
  const acctSig = 'getUserAccountData(address)';
  const acctRet = ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'];
  const ends: Record<string, Record<string, { account: string[] | null; emode: string | null }>> = {};
  for (const b of blocks) {
    const list = loopKeys.flatMap((k) => [
      { to: AAVE_POOL, sig: acctSig, args: [userOf.get(k)!], returns: acctRet, block: b },
      { to: AAVE_POOL, sig: 'getUserEMode(address)', args: [userOf.get(k)!], returns: ['uint256'], block: b },
    ]);
    const r = await calls(list);
    const m: Record<string, { account: string[] | null; emode: string | null }> = {};
    loopKeys.forEach((k, i) => {
      const a = r[2 * i]!;
      const e = r[2 * i + 1]!;
      countHost(a.host);
      countHost(e.host);
      m[k] = { account: a.ok ? a.values!.map(show) : null, emode: e.ok ? show(e.values![0]!) : null };
    });
    ends[String(b)] = m;
  }
  // every loop at every tick: [totalCollateralBase, totalDebtBase, healthFactor] (the other three fields are not used)
  const hourly: Record<string, ([string, string, string] | null)[]> = {};
  const hl = await calls(loopKeys.flatMap((k) => ticks.map((t) => ({ to: AAVE_POOL, sig: acctSig, args: [userOf.get(k)!], returns: acctRet, block: t.block }))));
  loopKeys.forEach((k, j) => {
    hourly[k] = ticks.map((_, i) => {
      const v = hl[j * ticks.length + i]!;
      countHost(v.host);
      return v.ok ? [show(v.values![0]!), show(v.values![1]!), show(v.values![5]!)] : null;
    });
  });

  // 4. E-mode category configs used by the loops.
  const emodeIds = [...new Set(pos.map((p) => p.emode_id).filter((x) => x > 0))].sort((a, b) => a - b);
  const emodeCalls = blocks.flatMap((b) => emodeIds.map((id) => ({ to: AAVE_POOL, sig: 'getEModeCategoryCollateralConfig(uint8)', args: [BigInt(id)], returns: ['uint16', 'uint16', 'uint16'], block: b })));
  const er = await calls(emodeCalls);
  const emodes = emodeCalls.map((x, i) => ({ block: x.block, id: Number(x.args[0]), ok: er[i]!.ok, values: er[i]!.values ? er[i]!.values!.map(show) : null, host: er[i]!.host }));

  // 5. The large USDC borrows between the exploit and the full lock (flows, committed): the borrower's e-mode and account
  //    totals at the borrow block (recorded by block / tx_index / log_index, never by address).
  const fullLock = inp.fullLock;
  if (!fullLock) throw new Error('e3ChainReads: no full-lock block in the pull');
  const flows = loadChainTable('e3', 'flows');
  const big = flows.filter((f) => f.kind === 'borrow' && f.block >= E3_START_BLOCK && f.block <= fullLock.block && f.amount_raw !== null
    && BigInt(f.amount_raw) >= LARGE_BORROW_RAW && f.on_behalf_of !== null).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
  const br = await calls(big.flatMap((f) => [
    { to: AAVE_POOL, sig: 'getUserEMode(address)', args: [f.on_behalf_of!], returns: ['uint256'], block: f.block },
    { to: AAVE_POOL, sig: acctSig, args: [f.on_behalf_of!], returns: acctRet, block: f.block },
  ]));
  const largeBorrows = big.map((f, i) => {
    const e = br[2 * i]!;
    const a = br[2 * i + 1]!;
    countHost(e.host);
    countHost(a.host);
    return { block: f.block, tx_index: f.tx_index, log_index: f.log_index, amount_raw: f.amount_raw, emode: e.ok ? show(e.values![0]!) : null,
      account: a.ok ? a.values!.map(show) : null };
  });

  // 6. Every Pool LiquidationCall in the window (any asset); the loops' users are matched in memory and recorded by
  //    position_key only.
  const liqLogs = await getLogs(c, { address: AAVE_POOL, topics: [LIQUIDATION_CALL_TOPIC], fromBlock: E3_START_BLOCK, toBlock: E3_END_BLOCK });
  const keyOfUser = new Map(loopKeys.map((k) => [userOf.get(k)!, k]));
  const liquidations = liqLogs.map((l) => {
    const user = ('0x' + l.topics[3]!.slice(26)).toLowerCase();
    const d = decodeAbi(['uint256', 'uint256', 'address', 'bool'], l.data);
    return {
      block: Number(BigInt(l.blockNumber)), tx_index: Number(BigInt(l.transactionIndex ?? '0x0')), log_index: Number(BigInt(l.logIndex ?? '0x0')),
      collateral_asset: ('0x' + l.topics[1]!.slice(26)).toLowerCase(), debt_asset: ('0x' + l.topics[2]!.slice(26)).toLowerCase(),
      debt_to_cover_raw: show(d[0]!), liquidated_collateral_raw: show(d[1]!), loop_key: keyOfUser.get(user) ?? null,
    };
  });

  const self = readFileSync(fileURLToPath(import.meta.url));
  const common = readFileSync(join(HERE, 'e3Common.ts'));
  const out = {
    schema: 'e3-chain-reads/1',
    created_at: new Date().toISOString(),
    reader: relative(join(HERE, '..', '..'), fileURLToPath(import.meta.url)),
    reader_sha256: createHash('sha256').update(self).update(common).digest('hex'),
    client: describeClient(c),
    contracts: { aave_oracle: AAVE_ORACLE, aave_pool: AAVE_POOL },
    assets: Object.fromEntries(E3_PRICE_SYMBOLS.map((s) => [s, addr.get(s)!])),
    blocks: { start: E3_START_BLOCK, end: E3_END_BLOCK, ticks: ticks.map((t) => [t.block, t.ts]) },
    static: staticReads,
    code: codeInfo,
    series_contracts: { ratio_adapters: ratioAdapters, pendle_adapters: pendleAdapters, leaf_feeds: leafFeeds, debt_symbols: E3_DEBT_SYMBOLS, price_symbols: E3_PRICE_SYMBOLS },
    series,
    accounts: { loop_keys: loopKeys, start_end: ends, hourly_fields: ['total_collateral_base', 'total_debt_base', 'health_factor_wad'], hourly },
    emode_configs: emodes,
    liquidation_calls: { from_block: E3_START_BLOCK, to_block: E3_END_BLOCK, topic0: LIQUIDATION_CALL_TOPIC, rows: liquidations },
    large_usdc_borrows: { min_raw: LARGE_BORROW_RAW.toString(), from_block: E3_START_BLOCK, to_block: fullLock.block, rows: largeBorrows },
    series_hosts: hostCount,
    stats: c.stats(),
  };
  writeFileSync(CHAIN_READS_PATH, gzipSync(Buffer.from(JSON.stringify(out) + '\n'), { level: 9 }));
  log(`e3ChainReads: wrote ${CHAIN_READS_PATH} (${tickCalls.length + hl.length} series calls, ${staticReads.length} static reads, ${liquidations.length} LiquidationCall logs)`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((e) => { process.stderr.write(`${(e as Error).stack ?? e}\n`); process.exit(1); });
}
