// Event registry (spec §5): the `events` table rows EV-1, EV-2, EV-3, EV-4, EV-4s, their anchor blocks, and the
// address kit, as typed constants.
//
// Source of every number: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §5 — event table :595-600, event windows :606-614,
// block and address kit :616-624. Values marked `estimated` are slot-time estimates (spec :616-617: "Block numbers
// marked ~ are slot-time estimates (±2,000 blocks for E2/E3). Resolve them with `cast find-block <unix_ts>`").
// Resolve them with rpc.ts `findBlockByTimestamp` before any pull. Chain ids: ethereum-lists/chains@a4eba8b194
// (_data/chains/eip155-{1,42161,9745,43114,146}.json).

import type { EventId, EventRow } from '../schema.ts';

export type Address = `0x${string}`;
export type Bytes32 = `0x${string}`;

export const CHAIN_ID = {
  ethereum: 1,
  arbitrum: 42161,
  plasma: 9745,
  avalanche: 43114,
  sonic: 146,
} as const;

/**
 * How a value was obtained. `exact` = read from chain data (directly or via a pinned third-party chain read);
 * `rule` = resolved on chain by the spec's rule; `rule_fallback` = resolved on chain by a named fallback because the
 * spec's literal rule does not resolve (EV-3 end, see E3_CHAIN_ANCHORS).
 */
export type ValueTier = 'exact' | 'estimated' | 'rule_unresolved' | 'rule' | 'rule_fallback';

export interface EventValueTiers {
  start_block: ValueTier; end_block: ValueTier; start_ts: ValueTier; end_ts: ValueTier;
}

// ---------------------------------------------------------------------------------------------------------------
// Anchors (spec :619-624)
// ---------------------------------------------------------------------------------------------------------------

export interface Anchor { block: number; ts: number | null; tier: ValueTier; source: string }

/** E4 (EV-4): Morpho PT-reUSD-10DEC2026 oracle dip, 2026-08-25 (spec :621). */
export const E4_ANCHORS = {
  /** t0 = Wamia fork block; ts from wamia@f54a161:results/baseline-historical/timeseries.json point "t0". */
  t0: { block: 25_829_822, ts: 1_787_632_115, tier: 'exact', source: 'spec §5 :621; wamia timeseries t0' },
  firstManipulation: { block: 25_829_823, ts: 1_787_632_127, tier: 'exact', source: 'wamia fixtures/replay-plan.json' },
  lastManipulation: { block: 25_829_867, ts: 1_787_632_655, tier: 'exact', source: 'wamia fixtures/replay-plan.json' },
  firstLiquidation: { block: 25_829_868, ts: 1_787_632_667, tier: 'exact', source: 'wamia fixtures/replay-plan.json (04:37:47Z)' },
  lastLiquidationIn3pFixture: { block: 25_829_928, ts: 1_787_633_387, tier: 'exact', source: 'wamia fixtures/replay-plan.json' },
  /** "last reported ~25,829,936 (04:51:23)" [L] in the spec; confirmed on chain: the last Liquidate log of both markets is
   *  in block 25,829,936 at 1,787,633,483 (data/chain/e4/liquidations.jsonl, blocks.jsonl). */
  lastLiquidationReported: { block: 25_829_936, ts: 1_787_633_483, tier: 'exact', source: 'spec §5 :621 [L]; chain: data/chain/e4/liquidations.jsonl (last Liquidate log)' },
} as const satisfies Record<string, Anchor>;

/** E3 (EV-3): KelpDAO rsETH exploit (spec :622). All blocks are slot estimates. */
export const E3_ANCHORS = {
  exploit: { block: 24_909_750, ts: 1_776_533_700, tier: 'estimated', source: 'spec §5 :598,622 (Apr 18 2026 17:35Z)' },
  apr22: { block: 24_933_155, ts: 1_776_816_000, tier: 'estimated', source: 'spec §5 :622 (Apr 22 00:00Z)' },
  apr24End: { block: 24_954_640, ts: 1_777_075_140, tier: 'estimated', source: 'spec §5 :622 (Apr 24 23:59Z)' },
  may4End: { block: 25_026_270, ts: 1_777_939_140, tier: 'estimated', source: 'spec §5 :622 (May 4 23:59Z)' },
} as const satisfies Record<string, Anchor>;

/** E2 (EV-2): Stream xUSD collapse, Ethereum blocks only (spec :623); other chains unresolved (MQ-7). */
export const E2_ANCHORS = {
  nov2: { block: 23_708_340, ts: 1_762_041_600, tier: 'estimated', source: 'spec §5 :623 (Nov 2 00:00Z)' },
  nov3: { block: 23_715_505, ts: 1_762_128_000, tier: 'estimated', source: 'spec §5 :623 (Nov 3 00:00Z)' },
  nov6: { block: 23_736_990, ts: 1_762_387_200, tier: 'estimated', source: 'spec §5 :623 (Nov 6 00:00Z)' },
  nov12End: { block: 23_787_130, ts: 1_762_991_940, tier: 'estimated', source: 'spec §5 :623 (Nov 12 23:59Z)' },
} as const satisfies Record<string, Anchor>;

/**
 * E1 (EV-1): Oct 10–11 2025 cascade (spec :624). Window blocks are the range kaskad pulled
 * (kaskad@ae1a3e5:scripts/src/replay/oct10.ts:12-14, commented "~20:00 UTC … ~06:00 UTC"), so their timestamps
 * are approximate; the other anchors are chain reads (kaskad data/oct10-ethusd.json, oct10-liquidations.json).
 */
export const E1_ANCHORS = {
  start: { block: 23_549_570, ts: 1_760_126_400, tier: 'estimated', source: 'spec §5 :610,624; kaskad oct10.ts:13 (ts ~20:00Z)' },
  /** Last block before ETH fell (kaskad BOOK_BLOCK, oct10.ts:10-11); its ts is not in the committed data. */
  lastBeforeEthFell: { block: 23_549_825, ts: null, tier: 'exact', source: 'kaskad oct10.ts:11' },
  firstAaveLiquidation: { block: 23_549_836, ts: 1_760_129_603, tier: 'exact', source: 'kaskad oct10-liquidations.json (20:53:23Z)' },
  ethLow: { block: 23_549_973, ts: 1_760_131_259, tier: 'exact', source: 'kaskad oct10-ethusd.json low (21:20:59Z, round updatedAt)' },
  end: { block: 23_552_570, ts: 1_760_162_400, tier: 'estimated', source: 'spec §5 :610,624; kaskad oct10.ts:14 (ts ~06:00Z)' },
  /** membrane-app protocols.json readBlock / readBlockTimestamp: an exact (block, ts) pair the day before. */
  paramsRead: { block: 23_543_615, ts: 1_760_054_399, tier: 'exact', source: 'membrane-app@28c674d public/data/oct10-2025/protocols.json' },
} as const satisfies Record<string, Anchor>;

// ---------------------------------------------------------------------------------------------------------------
// Event rows (spec :595-614)
// ---------------------------------------------------------------------------------------------------------------

const DAY = 86_400;

/** EV-4s length: t0 + 7 days (spec :614). */
export const EV4S_DURATION_S = 7 * DAY;

/** Slot-time estimate of the EV-4s end block: t0 + 7 d / 12 s. Not in the spec; resolve with findBlockByTimestamp. */
export const EV4S_END_BLOCK_ESTIMATE = E4_ANCHORS.t0.block + EV4S_DURATION_S / 12;

export const EVENTS: Readonly<Record<EventId, EventRow>> = {
  'EV-1': {
    event_id: 'EV-1',
    name: 'Oct 10–11 2025 cascade',
    chain_ids: [CHAIN_ID.ethereum],
    start_ts: E1_ANCHORS.start.ts,
    end_ts: E1_ANCHORS.end.ts,
    start_block: E1_ANCHORS.start.block,
    end_block: E1_ANCHORS.end.block,
    class: 'wick',
    path: 'real',
    notes: 'Window = the block range kaskad pulled (oct10.ts:13-14); ts are ~20:00Z / ~06:00Z [estimated]. On-chain USD loops barely touched (Aave USDe-family: 3 liquidations, $39.9K).',
  },
  'EV-2': {
    event_id: 'EV-2',
    name: 'Stream xUSD collapse',
    chain_ids: [CHAIN_ID.ethereum, CHAIN_ID.arbitrum, CHAIN_ID.plasma, CHAIN_ID.avalanche, CHAIN_ID.sonic],
    start_ts: E2_ANCHORS.nov2.ts,
    end_ts: E2_ANCHORS.nov12End.ts,
    start_block: E2_ANCHORS.nov2.block,
    end_block: E2_ANCHORS.nov12End.block,
    class: 'venue_freeze',
    path: 'real',
    notes: 'Blocks are Ethereum slot-time estimates (~, ±2,000) [estimated]; other chains need their own lookups; venue ids unresolved (MQ-7).',
  },
  'EV-3': {
    event_id: 'EV-3',
    name: 'KelpDAO rsETH exploit',
    chain_ids: [CHAIN_ID.ethereum],
    start_ts: E3_ANCHORS.exploit.ts,
    end_ts: E3_ANCHORS.may4End.ts,
    start_block: E3_ANCHORS.exploit.block,
    end_block: E3_ANCHORS.may4End.block,
    class: 'util_lock',
    path: 'real',
    notes: 'Start ~24,909,750 [estimated]. End = UPPER BOUND ≤ ~25,026,270 (May 4 23:59Z) [estimated]; the end rule (first block after which Core USDC utilization stays below that block\'s optimalUsageRatio for 24 h) is unresolved and needs per-block reads.',
  },
  'EV-4': {
    event_id: 'EV-4',
    name: 'Morpho PT-reUSD-10DEC2026 oracle dip',
    chain_ids: [CHAIN_ID.ethereum],
    start_ts: E4_ANCHORS.t0.ts,
    end_ts: E4_ANCHORS.t0.ts + DAY,
    start_block: E4_ANCHORS.t0.block,
    end_block: 25_837_000,
    class: 'oracle_dip',
    path: 'real',
    notes: 't0 = 25,829,822 at 04:28:35Z (exact, Wamia). End ~25,837,000 = t0 + 24 h [estimated; spec value, slot math gives 25,837,022].',
  },
  'EV-4s': {
    event_id: 'EV-4s',
    name: 'Morpho PT-reUSD-10DEC2026 synthetic repricing',
    chain_ids: [CHAIN_ID.ethereum],
    start_ts: E4_ANCHORS.t0.ts,
    end_ts: E4_ANCHORS.t0.ts + EV4S_DURATION_S,
    start_block: E4_ANCHORS.t0.block,
    end_block: EV4S_END_BLOCK_ESTIMATE,
    class: 'oracle_dip',
    path: 'synthetic_repricing',
    notes: 'Synthetic path (§11 step 4): implied APY 10.58% → 20.37% linearly over 6 h, held to t0 + 7 d. End block is a slot estimate [estimated].',
  },
};

/** Which EventRow values are exact vs estimated (EventRow itself has no flag column; see shared-change request). */
export const EVENT_VALUE_TIERS: Readonly<Record<EventId, EventValueTiers>> = {
  'EV-1': { start_block: 'exact', end_block: 'exact', start_ts: 'estimated', end_ts: 'estimated' },
  'EV-2': { start_block: 'estimated', end_block: 'estimated', start_ts: 'exact', end_ts: 'exact' },
  'EV-3': { start_block: 'estimated', end_block: 'rule_unresolved', start_ts: 'estimated', end_ts: 'rule_unresolved' },
  'EV-4': { start_block: 'exact', end_block: 'estimated', start_ts: 'exact', end_ts: 'exact' },
  'EV-4s': { start_block: 'exact', end_block: 'estimated', start_ts: 'exact', end_ts: 'exact' },
};

export function eventRow(id: EventId): EventRow {
  const r = EVENTS[id];
  return { ...r, chain_ids: [...r.chain_ids] };
}

/**
 * Event-table blocks that are slot-time estimates (tier 'estimated'). They keep proxy 'none' in their own table (spec
 * §7.1 has no proxy level for them) and carry the provenance label PROVENANCE_LABELS.slot_estimated (src/schema.ts)
 * in the MANIFEST proxy register. Resolve them with findBlockByTimestamp to make them exact.
 */
export function slotEstimatedEventBlocks(): string[] {
  const out: string[] = [];
  for (const id of ['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s'] as const) {
    const t = EVENT_VALUE_TIERS[id];
    if (t.start_block === 'estimated') out.push(`${id}.start_block`);
    if (t.end_block === 'estimated') out.push(`${id}.end_block`);
  }
  return out;
}

export function allEventRows(): EventRow[] {
  return (['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s'] as const).map(eventRow);
}

// ---------------------------------------------------------------------------------------------------------------
// Chain-resolved anchors (data/chain/<event>/, pulled 2026-10-04; pullers' change requests)
// ---------------------------------------------------------------------------------------------------------------
//
// The spec's §5 values above stay as written (EVENTS mirrors the spec text, and its tests pin them). The build writes
// the `events` table from RESOLVED_EVENTS below: the same rows with every block and timestamp that a chain table now
// fixes. test/sources.chain.test.ts checks each value against the committed chain table it cites.

/** E4 anchors read on chain (data/chain/e4/blocks.jsonl roles `anchor:*`; liquidations.jsonl). */
export const E4_CHAIN_ANCHORS = {
  t0: { block: 25_829_822, ts: 1_787_632_115, tier: 'exact', source: 'data/chain/e4/blocks.jsonl anchor:t0' },
  firstLiquidation: { block: 25_829_868, ts: 1_787_632_667, tier: 'exact', source: 'data/chain/e4/liquidations.jsonl (first Liquidate log)' },
  lastLiquidation: { block: 25_829_936, ts: 1_787_633_483, tier: 'exact', source: 'data/chain/e4/liquidations.jsonl (last Liquidate log)' },
  /** EV-4 end: the last block with ts ≤ t0.ts + 24 h (the spec's ~25,837,000; slot math gives 25,837,022). */
  ev4End: { block: 25_836_997, ts: 1_787_718_515, tier: 'exact', source: 'data/chain/e4/blocks.jsonl anchor:ev4_end_t0_plus_24h' },
  /** EV-4s end: the last block with ts ≤ t0.ts + 7 d (replaces EV4S_END_BLOCK_ESTIMATE 25,880,222). */
  ev4sEnd: { block: 25_880_043, ts: 1_788_236_915, tier: 'exact', source: 'data/chain/e4/blocks.jsonl anchor:ev4s_end_t0_plus_7d' },
  /** "To pull" start, t0 − 24 h (the spec's ~25,822,650). */
  pullFrom: { block: 25_822_643, ts: 1_787_545_715, tier: 'exact', source: 'data/chain/e4/blocks.jsonl anchor:t0_minus_24h' },
} as const satisfies Record<string, Anchor>;

/**
 * E3 anchors read on chain (data/chain/e3/anchors.jsonl). The exploit block is the rsETH OFT adapter's 116,500 rsETH
 * release (tx 0x1ae232da…4222, EndpointV2.lzReceive). The spec's literal end rule (utilization below the block's
 * optimalUsageRatio for 24 h) does not resolve through 2026-08-17; `end` is the puller's labeled fallback (excursions
 * above optimal shorter than 3,600 s ignored; src/sources/pull/e3/constants.ts EV3_END_FALLBACK_TOLERANCE_S), tier
 * `rule_fallback`. Owner ruling requested.
 */
export const E3_CHAIN_ANCHORS = {
  exploit: { block: 24_908_285, ts: 1_776_533_735, tier: 'exact', source: 'data/chain/e3/anchors.jsonl start_exploit' },
  lockOnset: { block: 24_911_164, ts: 1_776_568_367, tier: 'rule', source: 'data/chain/e3/anchors.jsonl lock_onset' },
  end: { block: 25_061_022, ts: 1_778_371_895, tier: 'rule_fallback', source: 'data/chain/e3/anchors.jsonl end (1 h excursion fallback)' },
  endRunComplete: { block: 25_068_195, ts: 1_778_458_295, tier: 'rule', source: 'data/chain/e3/anchors.jsonl end_run_complete' },
} as const satisfies Record<string, Anchor>;

/** E1 anchors read on chain (data/chain/e1/blocks.jsonl roles `anchor:*`): the window blocks keep kaskad's range;
 *  their clock times are 20:00:11Z and 06:03:35Z, not 20:00Z / 06:00Z. */
export const E1_CHAIN_ANCHORS = {
  start: { block: 23_549_570, ts: 1_760_126_411, tier: 'exact', source: 'data/chain/e1/blocks.jsonl anchor:window_start' },
  lastBeforeEthFell: { block: 23_549_825, ts: 1_760_129_471, tier: 'exact', source: 'data/chain/e1/blocks.jsonl anchor:last_before_eth_fell' },
  firstAaveLiquidation: { block: 23_549_836, ts: 1_760_129_603, tier: 'exact', source: 'data/chain/e1/blocks.jsonl anchor:first_aave_liquidation' },
  ethLow: { block: 23_549_973, ts: 1_760_131_259, tier: 'exact', source: 'data/chain/e1/blocks.jsonl anchor:eth_low' },
  end: { block: 23_552_570, ts: 1_760_162_615, tier: 'exact', source: 'data/chain/e1/blocks.jsonl anchor:window_end' },
} as const satisfies Record<string, Anchor>;

/** The `events` rows with every chain-resolved block and timestamp (the build writes these). EV-2 is unresolved. */
export const RESOLVED_EVENTS: Readonly<Record<EventId, EventRow>> = {
  'EV-1': {
    ...EVENTS['EV-1'],
    start_ts: E1_CHAIN_ANCHORS.start.ts, end_ts: E1_CHAIN_ANCHORS.end.ts,
    notes: 'Window = the block range kaskad pulled (oct10.ts:13-14); on chain 23,549,570 is 20:00:11Z and 23,552,570 is 06:03:35Z (data/chain/e1/blocks.jsonl). Aave USDe-family collateral: 3 liquidations, $39.9K (data/chain/e1).',
  },
  'EV-2': { ...EVENTS['EV-2'] },
  'EV-3': {
    ...EVENTS['EV-3'],
    start_ts: E3_CHAIN_ANCHORS.exploit.ts, start_block: E3_CHAIN_ANCHORS.exploit.block,
    end_ts: E3_CHAIN_ANCHORS.end.ts, end_block: E3_CHAIN_ANCHORS.end.block,
    notes: 'Start = the exploit block (rsETH OFT release, exact). End = FALLBACK rule (tier rule_fallback): the first block after which Core USDC utilization stays below optimal for 24 h, ignoring excursions shorter than 1 h; the strict rule is unresolved through 2026-08-17 (data/chain/e3/anchors.jsonl). Owner ruling requested.',
  },
  'EV-4': {
    ...EVENTS['EV-4'],
    end_ts: E4_CHAIN_ANCHORS.ev4End.ts, end_block: E4_CHAIN_ANCHORS.ev4End.block,
    notes: 't0 = 25,829,822 at 04:28:35Z. End = 25,836,997, the last block with ts ≤ t0 + 24 h (data/chain/e4/blocks.jsonl).',
  },
  'EV-4s': {
    ...EVENTS['EV-4s'],
    end_ts: E4_CHAIN_ANCHORS.ev4sEnd.ts, end_block: E4_CHAIN_ANCHORS.ev4sEnd.block,
    notes: 'Synthetic path (§11 step 4): implied APY from its t0 value to 20.37% linearly over 6 h, held to t0 + 7 d. End = 25,880,043, the last block with ts ≤ t0 + 7 d (data/chain/e4/blocks.jsonl).',
  },
};

/** Tiers of RESOLVED_EVENTS values. */
export const RESOLVED_EVENT_VALUE_TIERS: Readonly<Record<EventId, EventValueTiers>> = {
  'EV-1': { start_block: 'exact', end_block: 'exact', start_ts: 'exact', end_ts: 'exact' },
  'EV-2': { ...EVENT_VALUE_TIERS['EV-2'] },
  'EV-3': { start_block: 'exact', end_block: 'rule_fallback', start_ts: 'exact', end_ts: 'rule_fallback' },
  'EV-4': { start_block: 'exact', end_block: 'exact', start_ts: 'exact', end_ts: 'exact' },
  'EV-4s': { start_block: 'exact', end_block: 'exact', start_ts: 'exact', end_ts: 'exact' },
};

/** The `events` table rows the build writes (chain-resolved). */
export function resolvedEventRows(): EventRow[] {
  return (['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s'] as const).map((id) => ({ ...RESOLVED_EVENTS[id], chain_ids: [...RESOLVED_EVENTS[id].chain_ids] }));
}

/** RESOLVED_EVENTS blocks that are still slot estimates (EV-2 only) or rule fallbacks. */
export function resolvedNonExactEventValues(): string[] {
  const out: string[] = [];
  for (const id of ['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s'] as const) {
    for (const [k, v] of Object.entries(RESOLVED_EVENT_VALUE_TIERS[id])) if (v !== 'exact') out.push(`${id}.${k}:${v}`);
  }
  return out;
}

/** E4 "to pull" range (spec :597): t0 − 24 h to t0 + 24 h, both slot estimates. */
export const E4_PULL_RANGE = { fromBlock: 25_822_650, toBlock: 25_837_000, tier: 'estimated' as ValueTier };

/** E1 re-pull range (spec :600, §8.1 (c)). */
export const E1_REPULL_RANGE = { fromBlock: 23_549_570, toBlock: 23_552_570 };

// ---------------------------------------------------------------------------------------------------------------
// Address kit (spec :621-624). Lowercase-insensitive; kept in the spec's casing.
// ---------------------------------------------------------------------------------------------------------------

export interface MorphoMarketParams {
  loanToken: Address; collateralToken: Address; oracle: Address; irm: Address; lltvWad: bigint;
}

export const TOKENS = {
  USDC: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
  USDT: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
  USDe: '0x4c9EDD5852cd905f086C759E8383e09bff1E68B3',
  sUSDe: '0x9D39A5DE30e57443BfF2A8307A4256c8797A3497',
  reUSD: '0x5086bf358635b81d8c47c66d1c8b9e567db70c72',
  WETH: '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2',
} as const satisfies Record<string, Address>;

export const E4_ADDRESSES = {
  morphoBlue: '0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb',
  marketUsdc: '0x1e9d614631a7df0ec07fb05b2c8cb2491575fd1a63a33bf187a6afb295a4fc64',
  marketUsdt: '0x6acd18854e43f93f5a90446004c35c72a68af1ad99f08cb247782ce6457914ca',
  irm: '0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC',
  oracle: '0x217d6DdCDB95112C51657F6270e8C079CFDB51f0',
  pendleMarket: '0x13285bcbc27f92b47b4edb99d744c07b48c977c0',
  pt: '0xeCfaFdC7741323a945A163ed068B5a3C43483957',
  yt: '0xa8bd3b21291ace53927b35563fc80615919e63d7',
  sy: '0x9487bd5a3b16ecb5f3184453e3ee75b800141648',
  /** The `readState(router)` argument (router-specific fee). */
  pendleRouter: '0x888888888889758f76e7103c6cbf23abbf58f946',
  reUSD: TOKENS.reUSD,
  curveReUsdUsdc: '0xf74c91b36c26543a0aa820bef407a577e5498bf0',
  /** Resolved on chain (data/chain/e4/metamorpho_vaults_t0.jsonl, rank 1 per market): the MetaMorpho vault with the largest
   *  supply in each E4 market at t0. bbqUSDC (V1.0) and bbqUSDT (V1.1). Verified by the puller (code + identity reads). */
  metamorphoUsdcLargest: '0xbeefff209270748ddd194831b3fa287a5386f5bc',
  metamorphoUsdtLargest: '0xa0804346780b4c2e3be118ac957d1db82f9d7484',
  /** The oracle's BASE_FEED_1 ("Ojo PT Feed Pendle Chainlink-compatible Oracle") and the Pendle market factory. */
  oracleBaseFeed1: '0x77ee147391eac11c92817e771860ff4aad265d89',
  pendleFactory: '0x6d247b1c044fa1e22e6b04fa9f71baf99eb29a9f',
} as const;

/** PT-reUSD-10DEC2026 maturity (wamia@f54a161:config/addresses.json pendle.expiry "2026-12-10T00:00:00.000Z"). */
export const E4_PT_EXPIRY_TS = 1_796_860_800;

/** The two E4 market params (wamia@f54a161:config/addresses.json morphoMarkets; id = keccak256(abi.encode(params))). */
export const E4_MARKET_PARAMS: Readonly<Record<'usdc' | 'usdt', MorphoMarketParams>> = {
  usdc: {
    loanToken: TOKENS.USDC, collateralToken: E4_ADDRESSES.pt, oracle: E4_ADDRESSES.oracle, irm: E4_ADDRESSES.irm,
    lltvWad: 915_000_000_000_000_000n,
  },
  usdt: {
    loanToken: TOKENS.USDT, collateralToken: E4_ADDRESSES.pt, oracle: E4_ADDRESSES.oracle, irm: E4_ADDRESSES.irm,
    lltvWad: 915_000_000_000_000_000n,
  },
};

export const E3_ADDRESSES = {
  aavePool: '0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2',
  aEthUSDC: '0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c',
  variableDebtEthUSDC: '0x72E95b8931767C79bA4EeE721354d6E99a61D004',
  usdc: TOKENS.USDC,
  /** Address-book value on 2026-10-04; at each block read getReserveData(USDC).interestRateStrategyAddress. */
  irStrategy: '0x9ec6F08190DeA04A54f8Afc53Db96134e5E3FdFB',
  /** Resolved on chain (data/chain/e3/metamorpho_ranking_start.jsonl rank 1): steakUSDC (V1.0), the largest MetaMorpho
   *  USDC vault at the start block 24,908,285 ($195.16M). */
  metamorphoUsdcLargest: '0xbeef01735c132ada46aa9aa4c54623caa92a64cb',
} as const;

export const E1_ADDRESSES = {
  chainlinkEthUsdAggregator: '0x7c7FdFCa295a787ded12Bb5c1A49A8D2cC20E3F8',
  aaveUsdeSource: '0xC26D4a1c46d884cfF6dE9800B6aE7A8Cf48B4Ff8',
  aaveSusdeSource: '0x42bc86f2f08419280a99d8fbEa4672e7c30a86ec',
  usde: TOKENS.USDe,
  susde: TOKENS.sUSDe,
  curveUsdeUsdc: '0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72',
  /** Aave v3 Core Pool and AaveOracle (kaskad@ae1a3e5:scripts/src/replay/oct10.ts:5-6). */
  aavePool: '0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2',
  aaveOracle: '0x54586bE62E3c3580375aE3723C145253060Ca0C2',
} as const;

/** "To resolve" items answered by the chain pulls (data/chain/<event>/). */
export const ADDRESS_KIT_RESOLVED: Readonly<Record<string, string>> = {
  'E4: every MetaMorpho vault whose withdrawQueue holds the USDC market id at t0':
    '5 USDC vaults (bbqUSDC V1.0 $3.71M at queue position 5 of 23; safe-bbqUSDC $1.00M; three with < $1) and 2 USDT vaults; Vault V2 adapters supply $63.70M of the USDC market (data/chain/e4/metamorpho_vaults_t0.jsonl, market_suppliers_t0.jsonl)',
  'E3: the largest MetaMorpho USDC vault at the start block': 'steakUSDC 0xbeef01735c132ada46aa9aa4c54623caa92a64cb, $195.16M (data/chain/e3/metamorpho_ranking_start.jsonl)',
  'E1: confirm each pool existed on Oct 10 (Curve USDe/USDC)': 'yes: coins(0) read at 23,549,570 (data/chain/e1/contracts.jsonl, curve_pools.jsonl)',
};

/** E2 address kit: not yet resolved (spec :623, MQ-7). */
export const E2_ADDRESSES = {} as const;

/** Items the kit says "To resolve" (spec :621-622), as the spec lists them. The first two are now resolved on chain:
 *  ADDRESS_KIT_RESOLVED. */
export const ADDRESS_KIT_TODO: readonly string[] = [
  'E4: every MetaMorpho vault whose withdrawQueue holds the USDC market id at t0',
  'E3: the largest MetaMorpho USDC vault at the start block',
  'E2: vault and market ids per chain (MQ-7)',
  'E1: confirm each pool existed on Oct 10 (Curve USDe/USDC)',
];

// ---------------------------------------------------------------------------------------------------------------
// Venue ids used by the loaders
// ---------------------------------------------------------------------------------------------------------------

export function morphoVenueId(chainId: number, marketId: string): string {
  return `morpho-blue:${chainId}:${marketId.toLowerCase()}`;
}

export function aaveVenueId(chainId: number, asset: string): string {
  return `aave-v3:${chainId}:${asset.toLowerCase()}`;
}

/** Collateral symbol used for E4 rows. */
export const E4_COLLATERAL = 'PT-reUSD-10DEC2026';
