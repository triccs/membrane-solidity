// E3 (EV-3, KelpDAO rsETH exploit, Apr 18 2026) constants: addresses, the EV-3 window rule, pull grids and every
// modeling choice the pull makes. Spec docs/RESEARCH-RECALL-COVERAGE-DATASET.md §5 (E3 row, EV-3 window rule, E3
// address kit), §6.2 (pool lending row), §8.1 (b), §11 steps 3 and 5. Every address is verified on chain at the block
// it is used (run-e3.ts; eth_getCode plus an identity read); nothing here is trusted without that check.

import { TOKENS } from '../../events.ts';

/** Ethereum mainnet. */
export const E3_CHAIN_ID = 1;

/** spec §5 E3 address kit. */
export const E3_KIT = {
  pool: '0x87870bca3f3fd6335c3f4ce8392d69350b4fa4e2',
  aEthUSDC: '0x98c23e9d8f34fefb1b7bd6a91b7ff122f4e16f5c',
  variableDebtEthUSDC: '0x72e95b8931767c79ba4eee721354d6e99a61d004',
  usdc: TOKENS.USDC.toLowerCase(),
  usdt: TOKENS.USDT.toLowerCase(),
  /** Address-book value on 2026-10-04; the pull reads getReserveData(asset).interestRateStrategyAddress at each block instead. */
  irStrategyAddressBook: '0x9ec6f08190dea04a54f8afc53db96134e5e3fdfb',
  susde: TOKENS.sUSDe.toLowerCase(),
  usde: TOKENS.USDe.toLowerCase(),
} as const;

/**
 * Exploit evidence anchors. The reported time (spec §5: "from Apr 18, 2026 17:35 UTC") brackets the search; the block,
 * tx and amounts are then read from chain by resolveExploit (exploit.ts) and checked against these addresses.
 *   rsETH token: symbol() = "rsETH" on chain.
 *   rsETH OFT adapter: token() = rsETH and endpoint() = LayerZero EndpointV2, read on chain.
 *   EndpointV2: the exploit tx's `to`, called with lzReceive (selector in the tx input).
 */
export const E3_EXPLOIT_KIT = {
  reportedTs: 1_776_533_700, // 2026-04-18T17:35:00Z (spec §5 E3 row [L])
  rseth: '0xa1290d69c65a6fe4df752f95823fae25cb99e5a7',
  rsethOftAdapter: '0x85d456b2dff1fd8245387c0bfb64dfb700e98ef3',
  layerZeroEndpointV2: '0x1a44076050125825900e736c501f859c50fe728c',
} as const;

/** Search half-width around the reported time for the adapter's release Transfer (a choice: ±6 h, not code-backed). */
export const EXPLOIT_SEARCH_HALF_WIDTH_S = 6 * 3600;
/** A release Transfer from the adapter at or above this many rsETH counts as the exploit (spec [L]: 116,500 rsETH). A choice. */
export const EXPLOIT_MIN_RSETH = 100_000n * 10n ** 18n;

/** Spec §5 slot estimates, kept for comparison with the resolved blocks. */
export const E3_SPEC_ESTIMATES = { start: 24_909_750, apr22: 24_933_155, apr24End: 24_954_640, may4End: 25_026_270 } as const;

/**
 * EV-3 end rule (spec §5 "Event windows"): "the first block after which Core USDC utilization stays below that block's
 * optimalUsageRatio (read per block) for 24 consecutive hours". Reading used here (a choice; spec-change request filed):
 *   - utilization = the IR strategy's borrowUsageRatio = totalDebt / (virtualUnderlyingBalance + totalDebt)
 *     (AAVE/misc/DefaultReserveInterestRateStrategyV2.sol calculateInterestRates; a view adds/takes no liquidity);
 *   - "below" is strict: debt·1e4 < optimalUsageRatioBps·(vub + debt), exact integer math (the strategy's slope-2
 *     branch starts at borrowUsageRatio > optimalUsageRatio);
 *   - the scan starts at the lock onset (the first block ≥ start where utilization ≥ optimal); without it the start
 *     block itself (utilization 76.9% < 92% at the exploit) would end the event before it began;
 *   - END = the first state-changing block B after the onset with utilization < optimal such that every state-changing
 *     block with ts ≤ ts(B) + EV3_END_RUN_S is also below, and the interest drift between them never crosses optimal
 *     (checked, or read on chain at the block before the next change).
 */
export const EV3_END_RUN_S = 86_400;

/**
 * FALLBACK (a choice, not in the spec; spec-change request filed). When the strict rule has not resolved by
 * EV3_SCAN_MAX_BLOCKS, the table window ends at the first block whose next 24 h stay below optimal except for
 * excursions shorter than this many seconds. Why 1 h: the spec's own resolution for util_lock state after start + 1 h
 * is hourly (§7.2 load_venue_state "Hourly only for util_lock / venue_freeze after start + 1h"), so a sub-hour excursion
 * is below the spec's stated granularity. Observed cause (Pool Withdraw / Supply logs, blocks 24,908,285–25,772,285):
 * EOA 0x56957e411ea83a0b4a0689c1fb0d1e5ea0d20149 made 102 USDC withdrawals ≥ $50M on 101 distinct days (100 in the
 * 23:00 UTC hour, ~$129M each) and 104 supplies ≥ $50M from 2026-05-08 on (99 in the 00:00 UTC hour), lifting
 * utilization above 92% for ~40–60 min almost every day through the 120-day scan; usdc_utilization_daily shows every
 * UTC day after the exploit day with time above optimal.
 */
export const EV3_END_FALLBACK_TOLERANCE_S = 3_600;
/** Tolerances reported beside the fallback (sensitivity of END to the choice). */
export const EV3_END_TOLERANCE_SENSITIVITY_S: readonly number[] = [900, 1_800, 3_600, 7_200];

/** Scan step for the end rule (blocks per getLogs/read round; ~1 day at 12 s). A choice. */
export const EV3_SCAN_CHUNK_BLOCKS = 7_200;
/** Give up when the rule has not resolved this many blocks after start (~120 days). A choice. */
export const EV3_SCAN_MAX_BLOCKS = 7_200 * 120;

/** Task rule: reserve_state covers [start − pad, end + pad]. */
export const E3_WINDOW_PAD_BLOCKS = 7_200;
/** Task rule: USDC reserve_state grid every 25 blocks (~5 min). */
export const E3_USDC_GRID_STEP_BLOCKS = 25;
/** Task rule: every USDC state-changing block in the first 6 h after start is added to the grid. */
export const E3_FIRST_EVENTS_S = 6 * 3600;
/** Task rule: Core USDT (peer reserve) and the MetaMorpho vault hourly; 300 blocks ≈ 1 h at 12 s slots (block-step grid, a choice). */
export const E3_HOURLY_STEP_BLOCKS = 300;

/** Calm history (task rule): one block per UTC day for the 30 days before start, hourly for the 24 h before start. */
export const E3_CALM_DAYS = 30;
export const E3_CALM_HOURS = 24;

/**
 * USD-yielding collateral (spec §11 step 3: "sUSDe, USDe, sUSDS, scrvUSD, syrupUSDC, PT-*"), matched on the reserve's
 * underlying symbol() at the start block. The task's narrower list (sUSDe, USDe, PT-sUSDe-*, PT-USDe-*, sUSDS) is a
 * subset and is flagged per row (`in_task_list`). sUSDS, scrvUSD and syrupUSDC are not Core reserves at the E3 start
 * block (checked on chain; reported in reserves_start). USD_YIELDING_BEYOND_SPEC adds the USD-yielding Core reserves that
 * neither spec list names.
 */
export const USD_YIELDING_SPEC_LIST: readonly string[] = ['sUSDe', 'USDe', 'sUSDS', 'scrvUSD', 'syrupUSDC'];
/**
 * USD-yielding Core reserves at the E3 start block that the spec's lists (§8.1 (b), §11 step 3) do not name: syrupUSDT
 * (reserve 58, Maple's USDT twin of syrupUSDC, ERC-4626 over USDT), sDAI (reserve 22, Sky savings DAI, ERC-4626 over DAI)
 * and eUSDe (reserve 45, Ethena's USDe wrapper; replay/e3.ts E3_USD_FAMILY already counted it as USD family). Audit 0.2.0
 * found 18 accounts with ≥ $1,000 of USDC+USDT debt whose only USD-yielding collateral is one of these ($39.3M). They are
 * discovered and scored so discovery and scoring agree; rows built on them carry the label
 * `usd_yielding_outside_spec_list` (replay/e3.ts), and adding them to the spec list is a spec-change request.
 */
export const USD_YIELDING_BEYOND_SPEC: readonly string[] = ['syrupUSDT', 'sDAI', 'eUSDe'];
export const USD_YIELDING_EXACT: readonly string[] = [...USD_YIELDING_SPEC_LIST, ...USD_YIELDING_BEYOND_SPEC];
export const USD_YIELDING_PREFIX = 'PT-';
export const TASK_LIST_RE = /^(sUSDe|USDe|sUSDS)$|^PT-(sUSDe|USDe)-/i;
/** Ethena-family reserves (for "is this e-mode an Ethena e-mode"): USDe, sUSDe, eUSDe and PTs on them (PT-srUSDe is Strata's sUSDe tranche). */
export const ETHENA_FAMILY_RE = /^(USDe|sUSDe|eUSDe)$|^PT-(USDe|sUSDe|eUSDe|srUSDe)-/i;

export function isUsdYielding(symbol: string): boolean {
  return USD_YIELDING_EXACT.includes(symbol) || symbol.startsWith(USD_YIELDING_PREFIX);
}

/** Spec §11 step 3: a looper's debt is ≥ $1,000 at the start block. Applied to USDC + USDT variable debt at Aave oracle prices. */
export const POSITION_MIN_DEBT_USD = 1_000;
/** Debt assets counted toward the $1,000 floor (task: USDC or USDT variable debt). */
export const POSITION_DEBT_SYMBOLS: readonly string[] = ['USDC', 'USDT'];

/** sUSDS (Sky savings USDS, ERC-4626). Verified on chain: symbol() = "sUSDS", asset() = USDS (a Core reserve). */
export const SUSDS = '0xa3931d71877c0e7a3148cb7eb4463524fec27fbd';
/** Curve StableSwap-NG USDe/USDC (spec §5 E1 address kit). Verified on chain: coins(0) = USDe, coins(1) = USDC. */
export const CURVE_USDE_USDC = '0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72';

/** Seconds per year used by Aave (AAVE/protocol/libraries/math/MathUtils.sol SECONDS_PER_YEAR = 365 days). */
export const SECONDS_PER_YEAR = 365n * 86_400n;

/** Cross-check sample (task: ≥ 20 values against a second endpoint; run-e3 draws 28); fixed seed so the sample is reproducible. */
export const CROSSCHECK_MIN_SAMPLES = 20;
export const CROSSCHECK_SEED = 20_260_418;
