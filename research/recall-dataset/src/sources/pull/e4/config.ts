// E4 pull plan: the block grids, windows and sample sizes of src/sources/pull/run-e4.ts. Spec (docs/RESEARCH-RECALL-
// COVERAGE-DATASET.md): §5 E4 row and block/address kit, §6.2 Morpho / MetaMorpho / Pendle / Curve rows, §8.1 (b),
// §11 steps 3–5, §4.5–§4.6 (SALR, calm gap), MQ-7. Every number below is either cited or a named choice (spec §7.1:
// no silent defaults); tables built on a choice carry it as a provenance label.

import { CHAIN_ID, E4_ADDRESSES, E4_ANCHORS, E4_MARKET_PARAMS, morphoVenueId, type MorphoMarketParams } from '../../events.ts';

/** t0 = 25,829,822 (spec §5 E4 anchors; Wamia fork block). */
export const E4_T0 = E4_ANCHORS.t0.block;

/**
 * market_state block grid (task plan for E4, a choice): every block t0 − 300 … t0 + 600 (1 h before, the 14-minute spike and
 * the first 2 h), then every 5th block to t0 + 7,200 (24 h at 12 s slots), then one block per hour (the last block with
 * ts ≤ t0.ts + h·3,600, resolved on chain) to t0.ts + 7 days (the EV-4s window, spec §5).
 */
export const E4_GRID = {
  perBlockFrom: -300,
  perBlockTo: 600,
  step: 5,
  stepTo: 7_200,
  hourlyFromS: 86_400 + 3_600,
  hourS: 3_600,
  hourlyToS: 7 * 86_400,
} as const;

/** Flow and Pendle-swap window: [t0 − 7,200, t0 + 7,200] blocks (task plan; ± 24 h at 12 s slots). */
export const E4_FLOW_WINDOW = { before: 7_200, after: 7_200 } as const;

/**
 * Calm history (spec §4.5 SALR, §11 clean-story "Material", calm gap): one block per UTC day (the last block with
 * ts ≤ 00:00:00Z) for the `days` days before t0's UTC day and t0's day itself, and one block per hour (ts ≤ t0.ts − h·3,600)
 * for h = 1 … `hours`. The spec's calm window is 90 days (§11); this pull covers 30 (task plan) — a bound labeled on the table.
 */
export const E4_CALM = { days: 30, hours: 24 } as const;

/** Curve reUSD/USDC grid: every 25th block (≈ 5 min) in [t0 − 300, t0 + 7,200], plus every hourly grid block (a choice: "coarse grid"). */
export const E4_CURVE_STEP = 25;

/** Largest-MetaMorpho-vault series: the market_state blocks in [t0 − 300, t0 + 600] (the first 2 h and the hour before). */
export const E4_VAULT_WINDOW = { from: -300, to: 600 } as const;

/** Cross-check: values re-read on a second endpoint (task: ≥ 20) and the PRNG seed that picks them (fixed: re-runs pick the same). */
export const E4_CROSSCHECK = { sample: 30, seed: 0x5eede4 } as const;

/** Spec §11 step 3: a looper has debt ≥ $1,000 at the start block. Rows carry `is_looper_size` from it (size only; collateral is PT). */
export const LOOPER_MIN_DEBT_USD = 1_000;

/** get_dy probe sizes for the Curve pool (raw): 1 reUSD (18 dp) and 1 USDC (6 dp), decimals read on chain at t0 and checked against these. */
export const CURVE_PROBE = { reusdDecimals: 18, usdcDecimals: 6 } as const;

/** Seconds per year used to annualize per-second rates (365 d; the IRM's ConstantsLib uses `365 days`, IRM ConstantsLib.sol:16-32). */
export const SECONDS_PER_YEAR = 365 * 86_400;

export type E4MarketKey = 'usdc' | 'usdt';

export interface E4Market {
  key: E4MarketKey;
  id: string;
  params: MorphoMarketParams;
  venueId: string;
  loanSymbol: string;
}

export const E4_MARKETS: readonly E4Market[] = [
  { key: 'usdc', id: E4_ADDRESSES.marketUsdc.toLowerCase(), params: E4_MARKET_PARAMS.usdc, venueId: morphoVenueId(CHAIN_ID.ethereum, E4_ADDRESSES.marketUsdc), loanSymbol: 'USDC' },
  { key: 'usdt', id: E4_ADDRESSES.marketUsdt.toLowerCase(), params: E4_MARKET_PARAMS.usdt, venueId: morphoVenueId(CHAIN_ID.ethereum, E4_ADDRESSES.marketUsdt), loanSymbol: 'USDT' },
];

/** venue ids for the non-Morpho E4 venues (same scheme as data/venues.jsonl: `<protocol>:<chain>:<address>`). */
export const E4_VENUE_IDS = {
  pendle: `pendle:${CHAIN_ID.ethereum}:${E4_ADDRESSES.pendleMarket.toLowerCase()}`,
  curve: `curve:${CHAIN_ID.ethereum}:${E4_ADDRESSES.curveReUsdUsdc.toLowerCase()}`,
} as const;

export function metamorphoVenueId(vault: string): string {
  return `metamorpho:${CHAIN_ID.ethereum}:${vault.toLowerCase()}`;
}

/** Package-relative module paths written into provenance (`puller`). */
export const E4_PULLERS = {
  run: 'src/sources/pull/run-e4.ts',
  morpho: 'src/sources/pull/e4/morphoE4.ts',
  pendle: 'src/sources/pull/e4/pendleE4.ts',
  curve: 'src/sources/pull/e4/curveE4.ts',
  vaults: 'src/sources/pull/e4/vaultsE4.ts',
  calm: 'src/sources/pull/e4/calmE4.ts',
  blocks: 'src/sources/pull/e4/blocks.ts',
  context: 'src/sources/pull/e4/context.ts',
  crosscheck: 'src/sources/pull/e4/crosscheck.ts',
} as const;
