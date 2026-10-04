// Typed loaders for the committed chain tables (data/chain/<event>/, written by src/sources/pull/run-e{1,3,4}.ts through
// sources/chainStore.ts writeChainTable). The build reads chain data ONLY through this module: no RPC, no cache.
//
// Every table has a column spec below (one entry per column, its kind and whether it may be null). Loading a table:
//   1. reads <name>.jsonl or <name>.jsonl.gz (chainStore.readChainTable) and checks its sha256 against provenance.json
//      (the file the puller wrote is the file the build uses);
//   2. checks every row has exactly the spec's columns, each of the declared kind (int: a safe integer; num: a finite
//      number; raw: a decimal integer string, e.g. a uint256; str: a string; bool; strs / nums: arrays; json: any JSON
//      value, typed by the caller); a null only where the spec says opt(...);
//   3. returns typed, frozen rows (cached per directory and table).
// A puller that changes a table's shape fails the build here, loudly, instead of reaching a replay as undefined.
//
// The column specs were generated from the committed tables (every row read) and reviewed by hand: integer kinds only
// for block / timestamp / index / count columns; VenueStateRow-shaped columns that are null in every row keep the
// schema's type (src/schema.ts VenueStateRow).

import { join } from 'node:path';
import { CHAIN_DATA_ROOT, readChainProvenance, readChainTable } from './chainStore.ts';
import type { Provenance } from './chainStore.ts';

// ---------------------------------------------------------------------------------------------------------------
// Column kinds
// ---------------------------------------------------------------------------------------------------------------

export type ColKind = 'int' | 'num' | 'raw' | 'str' | 'bool' | 'strs' | 'nums' | 'json';

/** A column descriptor; `T` is the TypeScript type of its values (phantom, for RowOf). */
export interface Col<T> {
  readonly kind: ColKind;
  readonly nullable: boolean;
  /** Phantom field: never set at runtime. */
  readonly __type?: T;
}

const col = <T>(kind: ColKind): Col<T> => ({ kind, nullable: false });
const int: Col<number> = col<number>('int');
const num: Col<number> = col<number>('num');
/** A decimal integer string (uint256 / int256 amounts, ray and wad values): parse with BigInt. */
const raw: Col<string> = col<string>('raw');
const str: Col<string> = col<string>('str');
const bool: Col<boolean> = col<boolean>('bool');
const strs: Col<readonly string[]> = col<readonly string[]>('strs');
const nums: Col<readonly number[]> = col<readonly number[]>('nums');
function json<T>(): Col<T> { return col<T>('json'); }
function opt<T>(c: Col<T>): Col<T | null> { return { kind: c.kind, nullable: true }; }

export type ColSpec = Readonly<Record<string, Col<unknown>>>;
export type RowOf<S extends ColSpec> = { readonly [K in keyof S]: S[K] extends Col<infer T> ? T : never };

/** One collateral or debt leg of an Aave account (data/chain/e3/positions_start.jsonl collateral_assets / debt_assets). */
export interface AaveAssetAmount { readonly amount: number; readonly asset: string; readonly raw: string; readonly symbol: string; readonly usd: number }
/** One withdraw-queue market of a MetaMorpho vault at a block (data/chain/e4/metamorpho_largest_state.jsonl queue). */
export interface MetaMorphoQueueEntry { readonly id: string; readonly idle: boolean; readonly market_available_raw: string; readonly supply_assets_raw: string }

// ---------------------------------------------------------------------------------------------------------------
// Column specs (one per committed table)
// ---------------------------------------------------------------------------------------------------------------

export const E1_TABLES = {
  aave_emodes: { id: int, block: int, label: str, ltv_bps: int, lt_bps: int, liquidation_bonus_bps: int, collateral_bitmap: str, borrowable_bitmap: str, collateral_symbols: strs, borrowable_symbols: strs, usde_family_collateral: bool, end_block: int, changed_in_window: bool },
  aave_liquidations: { block: int, ts: int, tx_index: int, log_index: int, tx_hash: str, in_ev1_window: bool, intra_block_seq: num, user_hash: str, liquidator_hash: str, collateral_asset: str, collateral_symbol: str, collateral_decimals: int, debt_asset: str, debt_symbol: str, debt_decimals: int, debt_to_cover_raw: raw, debt_to_cover: num, liquidated_collateral_raw: raw, liquidated_collateral: num, receive_atoken: bool, collateral_usd_class: str, usd_yielding_collateral: bool, coll_price_pre_raw: raw, debt_price_pre_raw: raw, coll_price_post_raw: raw, debt_price_post_raw: raw, repaid_usd_oracle_pre: num, seized_usd_oracle_pre: num, pre_total_collateral_base: num, pre_total_debt_base: num, pre_available_borrows_base: num, pre_lt_bps: int, pre_ltv_bps: int, pre_health_factor_wad: raw, pre_health_factor: num, pre_collateral_atoken_raw: raw, pre_collateral_normalized: num, pre_debt_vtoken_raw: raw, pre_debt_normalized: num, prior_same_block_seized_raw: raw, pre_emode: num },
  aave_params: { asset: str, symbol: str, reserve_id: int, block: int, decimals: int, decimals_config: num, usd_class: str, usd_yielding: bool, task_selected: bool, ltv_bps: int, lt_bps: int, liquidation_bonus_bps: int, reserve_factor_bps: int, liquidation_protocol_fee_bps: int, supply_cap_tokens: num, borrow_cap_tokens: num, debt_ceiling_raw: raw, active: bool, frozen: bool, paused: bool, borrowing_enabled: bool, borrowable_in_isolation: bool, siloed_borrowing: bool, flash_loan_enabled: bool, emode_collateral_ids: nums, emode_borrowable_ids: nums, a_token: str, variable_debt_token: str, ir_strategy: str, oracle_source: str, oracle_source_description: opt(str), oracle_source_type: str, oracle_price_raw: raw, oracle_price_usd: num, a_token_supply_units: num, variable_debt_supply_units: num, configuration_raw: raw, end_block: int, changed_in_window: bool, changed_fields: json<unknown>() },
  blocks: { block: int, ts: int, hash: str, parent_hash: str, in_ev1_window: bool, roles: strs },
  census_compare: { user_hash: str, in_census: bool, census_excluded: opt(bool), census_events: opt(int), chain_events: int, chain_events_census_filter: num, events_match: opt(bool), census_block: opt(int), chain_first_block: int, chain_first_kept_block: opt(int), first_block_match: opt(bool), census_coll_symbol: opt(str), census_debt_symbol: opt(str), chain_first_coll_symbol: str, chain_first_debt_symbol: str, census_debt_usd: opt(num), census_aave_closed_usd: opt(num), rebuilt_aave_closed_usd: opt(num), rebuilt_diff_usd: opt(num), usd_match: opt(bool), round_log: str, chain_inverted_lt: num, note: opt(str) },
  census_feeds: { check: str, series: str, candidate: str, label: str, points: int, equal: num, max_abs_diff: num, tolerance: num, verdict: str },
  chainlink_rounds: { aggregator: str, block: int, log_index: int, kind: str, feed: str, proxies: strs, decimals: int, ts: int, tx_index: opt(int), tx_hash: opt(str), round_id: raw, answer_raw: raw, answer: num, updated_at: num, in_ev1_window: bool },
  contracts: { role: str, address: str, block: int, code_bytes: int, identity_sig: str, identity: strs, ok: bool },
  crosscheck: { check_id: int, kind: str, table: str, block: int, target: str, sig: str, field: str, written: str, second_value: str, primary_host: str, second_host: str, return_data_equal: bool, value_equal: bool, match: bool },
  curve_pools: { pool: str, name: opt(str), block: int, coins: strs, symbols: strs, decimals: nums, balances_raw: strs, balances_units: nums, value_usd_assumed: num, usde_index: opt(int), quote_index: opt(int), included: bool, reason: str },
  curve_trades: { pool: str, block: int, log_index: int, ts: int, tx_index: int, tx_hash: str, buyer_hash: str, sold_symbol: str, sold_units: num, bought_symbol: str, bought_units: num, usde_side: str, price_quote_per_usde_coin: num },
  findings: { key: str, value: json<unknown>(), table: str, note: opt(json<unknown>()) },
  kaskad_compare: { tx_hash: str, log_index: int, block: int, found: bool, user_equal: bool, liquidator_equal: bool, assets_equal: bool, debt_to_cover_equal: bool, collateral_seized_equal: bool, kaskad_debt_usd: num, chain_repaid_usd_oracle_pre: num, chain_repaid_usd_oracle_post: num, rel_diff_pre: num, rel_diff_post: num, usd_within_cent_post: bool },
  morpho_liquidations: { block: int, ts: int, tx_index: int, log_index: int, tx_hash: str, market_id: str, loan_symbol: str, collateral_symbol: str, usde_family: bool, oracle_class: opt(str), caller_hash: str, borrower_hash: str, repaid_assets_raw: raw, repaid_shares_raw: raw, seized_assets_raw: raw, bad_debt_assets_raw: raw, bad_debt_shares_raw: raw, repaid_units: num, seized_units: num, bad_debt_units: num, repaid_usd: opt(num), bad_debt_usd: opt(num), oracle_price_pre_raw: raw, oracle_price_post_raw: raw, seized_value_loan_units_pre: num, lltv: num, lif_code: num, lif_implied: num },
  morpho_markets: { id: str, loan_token: str, loan_symbol: str, loan_decimals: int, collateral_token: str, collateral_symbol: str, collateral_decimals: int, oracle: str, irm: str, lltv_wad: raw, lltv: num, created_block: int, usde_family: bool, collateral_chain: strs, scope: strs, start_block: int, total_supply_assets_start_raw: raw, total_borrow_assets_start_raw: raw, borrow_start_units: num, last_update_start: num, end_block: int, total_borrow_assets_end_raw: raw, borrow_end_units: num, liquidations: int, repaid_units: num, seized_units: num, bad_debt_units: num, repaid_usd: opt(num), bad_debt_usd: opt(num), oracle_type: str, oracle_class: opt(str), oracle_class_reason: opt(str), oracle_current: opt(str), oracle_price_start_raw: raw, oracle_price_min_raw: raw, oracle_price_min_block: int, oracle_price_end_raw: raw, oracle_min_vs_start: num },
  morpho_oracle_paths: { oracle: str, block: int, ts: int, grid_kind: str, price_raw: raw, price: num, scale_decimals: int, vs_start: num },
  morpho_oracles: { oracle: str, block: int, type: str, markets: strs, usde_family_markets: strs, collateral_leg_class: opt(str), collateral_leg_reason: str, current_oracle: opt(str), primary_oracle: opt(str), backup_oracle: opt(str), deviation_threshold_wad: opt(raw), base_vault: opt(str), base_vault_symbol: opt(str), base_vault_sample: opt(raw), quote_vault: opt(str), quote_vault_symbol: opt(str), quote_vault_sample: opt(raw), base_feeds: strs, quote_feeds: strs, scale_factor: opt(raw), price_raw: raw, base_leaves: json<unknown>(), quote_leaves: json<unknown>() },
  oracle_feeds: { address: str, block: int, type: str, description: opt(str), decimals: opt(int), latest_answer_raw: opt(raw), latest_answer: opt(num), prices_symbol: opt(str), class: str, class_reason: str, pointers: json<unknown>(), params: json<unknown>(), code_bytes: int, implementation: opt(str), leaves: json<unknown>(), used_by: strs },
  usde_depth: { pool: str, pool_name: str, block: int, ts: int, grid_kind: str, tick_ts: opt(int), usde_coin: str, quote_coin: str, balance_usde_coin: num, balance_quote_coin: num, get_p0_raw: raw, price_oracle0_raw: raw, dy_unit_sell_raw: raw, dy_unit_buy_raw: raw, mid_sell: num, mid_buy: num, usde_per_coin: num, quote_asset_per_coin: num, quote_usd: num, usde_usd_sell_1unit: num, usde_usd_buy_1unit: num, usde_usd_mid: num, dx_raw: json<unknown>(), dy_raw: json<unknown>(), avg_usd_per_usde: json<unknown>(), slippage_bps_vs_mid: json<unknown>() },
  usde_price_path: { block: int, ts: int, grid_kind: str, tick_ts: opt(int), deepest_pool: str, usde_usd_deepest: num, kit_pool: str, usde_usdc_kit_1unit: num, usde_usd_kit: num, membrane_app_minute_ts: opt(int), membrane_app_usde_onchain: opt(num), kit_minus_membrane_app: opt(num), chainlink_usde_usd: num },
} as const;

export const E3_TABLES = {
  anchors: { block: int, detail: opt(json<Record<string, unknown>>()), iso_utc: opt(str), name: str, source: str, tier: str, ts: opt(int) },
  calm_history: { block: int, curve_price_oracle0_raw: raw, grid: str, mm_share_price: num, mm_share_price_raw: raw, mm_vault: str, susde_usde_per_share: num, susde_usde_per_share_raw: raw, susds_apy: num, susds_chi_ray: raw, susds_ssr_ray: raw, target_ts: int, ts: int, usdc_borrow_rate: num, usdc_debt_raw: raw, usdc_liquidity_index_ray: raw, usdc_supply_rate: num, usdc_utilization: num, usdc_vub_raw: raw, usde_usdc_ema: num, usde_usdc_get_dy: num, usde_usdc_get_dy_raw: raw, usdt_borrow_rate: num, usdt_debt_raw: raw, usdt_supply_rate: num, usdt_utilization: num, usdt_vub_raw: raw },
  config_events: { asset: str, block: int, data_hex: opt(str), data_words: strs, emitter: str, event: str, log_index: int, topics_rest: json<unknown>(), ts: int, tx_hash: str, tx_index: int },
  crosscheck: { block: int, checked: raw, checked_on: str, column: str, error: opt(str), i: int, key: str, match: bool, served_by: str, sig: str, stored: raw, table: str, to: str },
  emodes_start: { block: int, bonus_bps: int, borrowable_ids: nums, borrowable_symbols: strs, collateral_ids: nums, collateral_symbols: strs, ethena: bool, id: int, label: str, lt_bps: int, ltv_bps: int },
  flows: { kind: str, block: int, tx_hash: str, tx_index: int, log_index: int, reserve: opt(str), user: opt(str), on_behalf_of: opt(str), to: opt(str), amount_raw: opt(raw), interest_rate_mode: opt(num), borrow_rate_ray: opt(raw), referral_code: opt(num), use_atokens: opt(bool), collateral_asset: opt(str), debt_asset: opt(str), asset_role: opt(str), debt_to_cover_raw: opt(raw), liquidated_collateral_raw: opt(raw), liquidator: opt(str), receive_atoken: opt(bool), target: opt(str), initiator: opt(str), premium_raw: opt(raw), ts: int },
  metamorpho_hourly: { accrual_gap_raw: raw, asset_balance_raw: raw, asset_decimals: int, block: int, idle_assets_raw: raw, lost_assets_raw: opt(raw), market_assets_raw: raw, queue_walk_available: num, queue_walk_available_raw: raw, share_price: num, share_price_assets_raw: raw, share_price_probe_shares_raw: raw, supply_queue_length: int, total_assets: num, total_assets_raw: raw, total_supply_raw: raw, ts: int, vault: str, vault_decimals: int, version: str, withdraw_queue_length: int },
  metamorpho_markets_hourly: { block: int, cap_raw: raw, enabled: bool, idle_market: bool, market_borrow_raw: raw, market_id: str, market_last_update: raw, market_liquidity_raw: raw, market_supply_raw: raw, supply_assets_raw: raw, supply_index: opt(int), supply_shares_raw: raw, ts: int, vault: str, withdraw_index: int, withdrawable_raw: raw },
  metamorpho_ranking_start: { block: int, createdBlock: num, factoryVersion: str, name: str, rank: int, symbol: str, totalAssets: raw, vault: str },
  metamorpho_vault_start: { block: int, cap_raw: raw, collateral_token: str, enabled: bool, idle_market: bool, irm: str, lltv_wad: raw, loan_token: str, market_borrow_raw: raw, market_id: str, market_last_update: raw, market_supply_raw: raw, oracle: str, removable_at: raw, supply_assets: num, supply_assets_raw: raw, supply_index: int, supply_shares_raw: raw, vault: str, withdraw_index: int },
  positions_start: { account_collateral_usd: num, account_debt_usd: num, account_ltv_max: num, available_borrows_usd: num, block: int, chain_id: int, close_ts: opt(int), cluster_id: opt(str), collateral: str, collateral_assets: json<AaveAssetAmount[]>(), collateral_check_rel: num, collateral_usd: num, debt_asset: str, debt_assets: json<AaveAssetAmount[]>(), debt_usd: num, deployed_usd: opt(num), emode_ethena: bool, emode_id: int, emode_label: opt(str), event_id: str, health_factor: num, lltv_or_lt: num, ltv: num, open_ts: opt(int), other_debt_usd: num, position_key: str, protocol: str, size_usd: num, task_list_collateral_usd: num, usd_yielding_collateral_usd: num, usdc_debt_usd: num, usdt_debt_usd: num, user: str, venue_id: str, wallet_hash: str },
  reserve_state: { accrued_to_treasury: num, accrued_to_treasury_scaled: raw, active: bool, atoken_supply_raw: raw, available_liq: num, below_optimal: bool, block: int, borrow: num, borrow_cap: num, borrow_cap_tokens: num, borrow_rate: num, borrowing_enabled: bool, cdt_buffer: opt(num), cooldown_s: opt(num), debt_raw: raw, deficit: num, deficit_raw: raw, depth_curve: opt(json<unknown>()), flash_loan_enabled: bool, frozen: bool, ir_base_bps: int, ir_optimal_bps: int, ir_slope1_bps: int, ir_slope2_bps: int, kind: str, last_update_ts: int, liquidation_bonus_bps: int, liquidation_threshold_bps: int, liquidity_index_ray: raw, liquidity_rate_ray: raw, ln_implied_rate: opt(num), ltv_bps: int, mid_px_usd: opt(num), nav_px_usd: opt(num), normalized_income_ray: raw, optimal_usage_ratio: num, oracle_px_usd: num, paused: bool, proxy: str, proxy_err_usd: opt(num), queue_depth: opt(num), reserve_factor_bps: int, strategy: str, supply: num, supply_cap: num, supply_cap_tokens: num, supply_rate: num, ts: int, tx_index_range: opt(str), unbacked_raw: raw, underlying_balance: num, underlying_balance_raw: raw, usdc_idle: opt(num), utilization: num, variable_borrow_index_ray: raw, variable_borrow_rate_ray: raw, venue_id: str, vub_raw: raw },
  reserves_start: { a_token: str, active: bool, asset: str, block: int, borrow_cap_tokens: num, borrowing_enabled: bool, decimals: int, emode_borrowable_in: nums, emode_collateral_in: nums, ethena_family: bool, frozen: bool, id: int, in_task_list: bool, liquidation_bonus_bps: int, liquidation_threshold_bps: int, ltv_bps: int, oracle_price_usd: num, paused: bool, price_base_raw: raw, supply_cap_tokens: num, symbol: str, usd_yielding: bool, variable_debt_token: str },
  susde_cooldown: { block: int, cooldown_s: int, kind: str, previous_s: opt(int), ts: int, usde_per_share: opt(num) },
  underlying_prices: { block: int, ts: int, pool: str, quote_symbol: str, dy_unit_sell_raw: raw, dy_unit_buy_raw: raw, price_oracle0_raw: opt(raw), usde_usd_sell_1unit: num, usde_usd_buy_1unit: opt(num), usde_usd_mid: opt(num), vault_rates_raw: json<Record<string, string>>(), vault_rates: json<Record<string, number>>() },
  usdc_utilization: { below_optimal: bool, block: int, debt_raw: raw, kind: str, last_update_ts: int, liquidity_rate_ray: raw, optimal_bps: int, rdu_count: int, rdu_rate_match: bool, strategy: str, ts: int, tx_index_max: num, tx_index_min: num, utilization: num, variable_borrow_rate_ray: raw, vub_raw: raw },
  usdc_utilization_daily: { above_optimal_s: int, above_optimal_share: num, day: str, max_utilization: num, min_vub_raw: raw, points: int, seconds: int, utilization_tw: num },
} as const;

export const E4_TABLES = {
  blocks: { block: int, hash: str, parent_hash: str, roles: strs, ts: int },
  calm_history: { block: int, ts: int, kind: str, label: str, target_ts: int, usdc_borrow_rate: num, usdc_supply_rate: num, usdc_utilization: num, usdc_rate_at_target_apr: num, usdc_total_supply_raw: raw, usdc_total_borrow_raw: raw, usdt_borrow_rate: num, usdt_supply_rate: num, usdt_utilization: num, usdt_rate_at_target_apr: num, usdt_total_supply_raw: raw, usdt_total_borrow_raw: raw, pendle_ln_implied_rate_raw: raw, pendle_implied_apy: num, pendle_implied_apy_twap900: num, pendle_implied_apy_twap3600: num, pendle_pt_px_spot: num, sy_exchange_rate_raw: raw, pendle_total_pt_raw: raw, pendle_total_sy_raw: raw, usdc_vault: str, usdc_vault_total_assets_raw: raw, usdc_vault_total_supply_raw: raw, usdc_vault_share_price: num, usdc_vault_apy_since_prev: opt(num), usdt_vault: str, usdt_vault_total_assets_raw: raw, usdt_vault_total_supply_raw: raw, usdt_vault_share_price: num, usdt_vault_apy_since_prev: opt(num), curve_price_oracle_raw: raw, curve_get_p_raw: raw, curve_stored_rate_reusd_raw: raw, reusd_nav_usdc: num, reusd_px_usdc_ema: num, reusd_px_usdc_spot: num, oracle_price_raw: raw, oracle_px: num },
  contracts: { role: str, address: str, block: int, code_bytes: int, identity_sig: str, identity: strs, ok: bool },
  crosscheck: { check_id: int, kind: str, table: str, block: int, target: str, sig: str, field: str, written: str, second_value: str, primary_host: str, second_host: str, return_data_equal: bool, value_equal: bool, match: bool },
  curve_state: { venue_id: str, block: int, ts: int, cadence: str, hour: opt(int), balance_reusd_raw: raw, balance_usdc_raw: raw, balance_reusd: num, balance_usdc: num, stored_rate_reusd_raw: raw, stored_rate_usdc_raw: raw, reusd_nav_usdc: num, A: raw, A_precise: raw, fee_1e10: raw, offpeg_fee_multiplier_1e10: raw, ma_exp_time: raw, price_oracle_raw: raw, get_p_raw: raw, last_price_raw: raw, ema_price_raw: raw, virtual_price_raw: raw, lp_supply_raw: raw, dy_1_reusd_to_usdc_raw: raw, dy_1_usdc_to_reusd_raw: raw, reusd_px_usdc_ema: num, reusd_px_usdc_spot: num, reusd_market_over_nav: num, tvl_usdc: num },
  flows: { block: int, ts: int, tx_index: int, log_index: int, tx_hash: str, market: str, kind: str, caller_hash: str, owner_hash: str, owner_kind: str, owner_address: opt(str), receiver_hash: opt(str), assets_raw: opt(raw), shares_raw: opt(raw), assets_units: opt(num), repaid_assets_raw: opt(raw), repaid_shares_raw: opt(raw), seized_assets_raw: opt(raw), bad_debt_assets_raw: opt(raw), bad_debt_shares_raw: opt(raw) },
  liquidations: { block: int, ts: int, tx_index: int, log_index: int, tx_hash: str, market: str, caller_hash: str, borrower_hash: str, repaid_assets_raw: raw, repaid_shares_raw: raw, seized_assets_raw: raw, bad_debt_assets_raw: raw, bad_debt_shares_raw: raw, repaid_usd: num, seized_pt_units: num, bad_debt_usd: num, oracle_price_raw: raw, oracle_px: num, seized_value_usd: num, incentive_usd: num, lif_implied: num, lif_code: num },
  market_state: { venue_id: str, block: int, ts: int, tx_index_range: opt(str), supply: num, borrow: num, available_liq: num, underlying_balance: opt(num), deficit: opt(num), utilization: num, supply_rate: num, borrow_rate: num, optimal_usage_ratio: opt(num), paused: opt(bool), frozen: opt(bool), active: opt(bool), borrowing_enabled: opt(bool), accrued_to_treasury: opt(num), supply_cap: opt(num), borrow_cap: opt(num), queue_depth: opt(num), cooldown_s: opt(num), ln_implied_rate: opt(num), mid_px_usd: opt(num), nav_px_usd: opt(num), depth_curve: opt(json<unknown>()), cdt_buffer: opt(num), usdc_idle: opt(num), proxy: str, proxy_err_usd: opt(num), market: str, cadence: str, hour: opt(int), loan_decimals: int, total_supply_assets: raw, total_supply_shares: raw, total_borrow_assets: raw, total_borrow_shares: raw, last_update: num, fee_wad: raw, available_raw: raw, borrow_rate_view_wad: raw, rate_at_target_wad: raw, rate_at_target_apr: num, total_supply_assets_accrued: raw, total_borrow_assets_accrued: raw, supply_accrued: num, borrow_accrued: num },
  market_suppliers_t0: { market: str, address_hash: str, address: opt(str), kind: str, parent_vault: opt(str), supply_shares: raw, supply_assets_raw: raw, supply_assets: num, share_of_market_supply: num, block: int },
  metamorpho_largest_state: { venue_id: str, block: int, ts: int, tx_index_range: opt(str), supply: num, borrow: opt(num), available_liq: num, underlying_balance: opt(num), deficit: opt(num), utilization: opt(num), supply_rate: opt(num), borrow_rate: opt(num), optimal_usage_ratio: opt(num), paused: opt(bool), frozen: opt(bool), active: opt(bool), borrowing_enabled: opt(bool), accrued_to_treasury: opt(num), supply_cap: opt(num), borrow_cap: opt(num), queue_depth: opt(num), cooldown_s: opt(num), ln_implied_rate: opt(num), mid_px_usd: opt(num), nav_px_usd: opt(num), depth_curve: opt(json<unknown>()), cdt_buffer: opt(num), usdc_idle: opt(num), proxy: str, proxy_err_usd: opt(num), market: str, vault: str, cadence: str, total_assets_raw: raw, total_supply_raw: raw, share_price: num, asset_balance_raw: raw, lost_assets_raw: opt(raw), queue_length: int, queue_changed_at_t0_snapshot: bool, e4_withdraw_index: int, e4_supply_assets_raw: raw, e4_market_available_raw: raw, idle_assets_raw: raw, market_assets_raw: raw, walk_liquidity_raw: raw, walk_before_e4_raw: raw, queue: json<MetaMorphoQueueEntry[]>() },
  metamorpho_vaults_t0: { market: str, vault: str, venue_id: str, rank: int, is_largest: bool, version: str, factory: str, name: str, symbol: str, asset: str, asset_decimals: int, vault_decimals: int, withdraw_index: int, withdraw_queue_length: int, supply_index: opt(int), cap_raw: raw, supply_shares: raw, supply_assets_raw: raw, supply_assets: num, share_of_market_supply: num, total_assets_raw: raw, total_assets: num, total_supply_raw: raw, idle_assets_raw: raw, idle_assets: num, asset_balance_raw: raw, lost_assets_raw: opt(raw), accrual_gap_raw: raw, walk_liquidity_raw: raw, walk_liquidity: num, withdraw_queue: strs, supply_queue: strs, block: int },
  morpho_markets: { collateral_decimals: int, collateral_symbol: str, collateral_token: str, created_block: int, created_tx: str, id: str, irm: str, lif_wad: raw, lltv: num, lltv_wad: raw, loan_decimals: int, loan_symbol: str, loan_token: str, market: str, oracle: str, oracle_base_feed_1: str, oracle_feed_description: str, oracle_other_feeds: json<unknown>(), oracle_scale_factor: raw, venue_id: str },
  oracle: { block: int, ts: int, cadence: str, hour: opt(int), oracle: str, price_raw: raw, price: num },
  pendle_implied_rate: { block: int, log_index: int, ts: int, ln_rate_raw: raw, implied_apy: num },
  pendle_market: { venue_id: str, market: str, factory: str, version: raw, router: str, sy: str, pt: str, yt: str, expiry: int, expiry_iso: str, sy_decimals: int, pt_decimals: int, yt_decimals: int, sy_asset_type: num, sy_asset: str, sy_asset_decimals: int, sy_yield_token: str, deploy_block: int, creation_tx: str, scalar_root: raw, initial_anchor: raw, ln_fee_rate_root_creation: raw, ln_fee_rate_root_non_override: raw, ln_fee_rate_root_router: raw, reserve_fee_percent: num, treasury: str },
  pendle_state: { venue_id: str, block: int, ts: int, tx_index_range: opt(str), supply: opt(num), borrow: opt(num), available_liq: opt(num), underlying_balance: opt(num), deficit: opt(num), utilization: opt(num), supply_rate: opt(num), borrow_rate: opt(num), optimal_usage_ratio: opt(num), paused: opt(bool), frozen: opt(bool), active: opt(bool), borrowing_enabled: opt(bool), accrued_to_treasury: opt(num), supply_cap: opt(num), borrow_cap: opt(num), queue_depth: opt(num), cooldown_s: opt(num), ln_implied_rate: num, mid_px_usd: num, nav_px_usd: opt(num), depth_curve: opt(json<unknown>()), cdt_buffer: opt(num), usdc_idle: opt(num), proxy: str, proxy_err_usd: opt(num), cadence: str, hour: opt(int), total_pt_raw: raw, total_sy_raw: raw, total_lp_raw: raw, scalar_root: raw, expiry: int, ln_fee_rate_root: raw, reserve_fee_percent: num, last_ln_implied_rate_raw: raw, observation_index: int, observation_cardinality: int, observation_cardinality_next: num, ln_twap_900_raw: raw, ln_twap_3600_raw: raw, implied_apy: num, implied_apy_twap900: num, implied_apy_twap3600: num, pt_px_spot: num, pt_px_twap900: num, pt_px_twap3600: num, sy_exchange_rate_raw: raw, py_index_current_raw: raw, py_index_stored_raw: raw, asset_per_sy: num, total_pt_units: num, total_sy_asset_units: num, pt_proportion: num, tau_years: num },
  pendle_swaps: { block: int, ts: int, tx_index: int, log_index: int, tx_hash: str, kind: str, addr1_hash: str, addr2_hash: opt(str), pt_to_market_raw: raw, sy_to_market_raw: raw, net_pt_out_raw: opt(raw), net_sy_out_raw: opt(raw), net_sy_fee_raw: opt(raw), net_sy_to_reserve_raw: opt(raw), net_lp_raw: opt(raw), pt_to_market_units: num, sy_to_market_units: num },
  position_episodes: { market: str, wallet_hash: str, open_block: int, open_ts: int, close_block: opt(int), close_ts: opt(int), closed_by: opt(str), holding_days: opt(num), max_borrow_shares: raw, open_at_t0: bool },
  positions_t0: { position_key: str, event_id: str, protocol: str, chain_id: int, venue_id: str, wallet_hash: str, collateral: str, debt_asset: str, ltv: num, lltv_or_lt: num, size_usd: num, deployed_usd: opt(num), cluster_id: str, open_ts: int, close_ts: opt(int), market: str, block: int, collateral_raw: raw, collateral_units: num, borrow_shares: raw, borrow_assets_stored_raw: raw, borrow_assets_raw: raw, debt_units: num, ltv_stored: num, health_factor: num, oracle_price_raw: raw, supply_shares: raw, open_block: int, is_looper_size: bool },
  positions_t0_checks: { block: int, borrow_rate_view_wad: raw, borrowers: int, collateral_only: num, diff_units_accrued: raw, diff_units_stored: raw, elapsed_s: int, loopers_size: num, market: str, shares_complete: bool, sum_borrow_assets_accrued: raw, sum_borrow_assets_stored: raw, sum_borrow_shares: raw, sum_collateral_raw: raw, total_borrow_accrued: num, total_borrow_assets_accrued: raw, total_borrow_assets_stored: raw, total_borrow_shares: raw, total_borrow_stored: num, users: int },
} as const;


export const CHAIN_SPECS = { e1: E1_TABLES, e3: E3_TABLES, e4: E4_TABLES } as const;
export type ChainEvent = keyof typeof CHAIN_SPECS;
export type ChainTableName<E extends ChainEvent> = keyof (typeof CHAIN_SPECS)[E] & string;
export type ChainRowOf<E extends ChainEvent, T extends ChainTableName<E>> =
  (typeof CHAIN_SPECS)[E][T] extends ColSpec ? RowOf<(typeof CHAIN_SPECS)[E][T]> : never;

/** Row types used across the build. */
export type E4PositionT0 = ChainRowOf<'e4', 'positions_t0'>;
export type E4Liquidation = ChainRowOf<'e4', 'liquidations'>;
export type E4MarketState = ChainRowOf<'e4', 'market_state'>;
export type E4Flow = ChainRowOf<'e4', 'flows'>;
export type E4PendleState = ChainRowOf<'e4', 'pendle_state'>;
export type E4PendleImpliedRate = ChainRowOf<'e4', 'pendle_implied_rate'>;
export type E4MetaMorphoState = ChainRowOf<'e4', 'metamorpho_largest_state'>;
export type E4CurveState = ChainRowOf<'e4', 'curve_state'>;
export type E4Calm = ChainRowOf<'e4', 'calm_history'>;
export type E4Episode = ChainRowOf<'e4', 'position_episodes'>;
export type E4Oracle = ChainRowOf<'e4', 'oracle'>;
export type E4Block = ChainRowOf<'e4', 'blocks'>;
export type E3PositionStart = ChainRowOf<'e3', 'positions_start'>;
export type E3ReserveState = ChainRowOf<'e3', 'reserve_state'>;
export type E3Utilization = ChainRowOf<'e3', 'usdc_utilization'>;
export type E3Flow = ChainRowOf<'e3', 'flows'>;
export type E3Calm = ChainRowOf<'e3', 'calm_history'>;
export type E3Anchor = ChainRowOf<'e3', 'anchors'>;
export type E3MetaMorphoHourly = ChainRowOf<'e3', 'metamorpho_hourly'>;
export type E3UnderlyingPrice = ChainRowOf<'e3', 'underlying_prices'>;

// ---------------------------------------------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------------------------------------------

const RAW_RE = /^-?\d+$/;

function kindOk(kind: ColKind, v: unknown): boolean {
  switch (kind) {
    case 'int': return typeof v === 'number' && Number.isSafeInteger(v);
    case 'num': return typeof v === 'number' && Number.isFinite(v);
    case 'raw': return typeof v === 'string' && RAW_RE.test(v);
    case 'str': return typeof v === 'string';
    case 'bool': return typeof v === 'boolean';
    case 'strs': return Array.isArray(v) && v.every((x) => typeof x === 'string');
    case 'nums': return Array.isArray(v) && v.every((x) => typeof x === 'number' && Number.isFinite(x));
    case 'json': return v !== undefined;
  }
}

/** Check rows against a spec: exactly the spec's columns, each value of its kind, null only where allowed. Throws. */
export function validateRows(where: string, spec: ColSpec, rows: readonly Record<string, unknown>[]): void {
  const cols = Object.keys(spec);
  const want = new Set(cols);
  rows.forEach((r, i) => {
    for (const k of Object.keys(r)) if (!want.has(k)) throw new Error(`chain: ${where} row ${i} has unexpected column ${k}`);
    for (const k of cols) {
      if (!(k in r)) throw new Error(`chain: ${where} row ${i} lacks column ${k}`);
      const c = spec[k]!;
      const v = r[k];
      if (v === null) {
        if (!c.nullable) throw new Error(`chain: ${where} row ${i} column ${k} is null (not nullable)`);
        continue;
      }
      if (!kindOk(c.kind, v)) throw new Error(`chain: ${where} row ${i} column ${k} is not ${c.kind}: ${JSON.stringify(v)?.slice(0, 80)}`);
    }
  });
}

function deepFreeze<T>(x: T): T {
  if (x !== null && typeof x === 'object' && !Object.isFrozen(x)) {
    Object.freeze(x);
    for (const v of Object.values(x as Record<string, unknown>)) deepFreeze(v);
  }
  return x;
}

// ---------------------------------------------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------------------------------------------

export interface ChainLoadOptions {
  /** Root holding <event>/ directories (default data/chain). */
  root?: string;
  /** Check each table's sha256 against provenance.json (default true). */
  verify?: boolean;
}

const cache = new Map<string, readonly unknown[]>();

/** Directory of one event's chain tables. */
export function chainEventDir(event: ChainEvent, root: string = CHAIN_DATA_ROOT): string {
  return join(root, event);
}

/** Load one table: verified against provenance, checked against its column spec, typed and frozen. Cached. */
export function loadChainTable<E extends ChainEvent, T extends ChainTableName<E>>(event: E, table: T, opts: ChainLoadOptions = {}): readonly ChainRowOf<E, T>[] {
  const dir = chainEventDir(event, opts.root);
  const verify = opts.verify ?? true;
  const key = `${dir}|${table}|${verify}`;
  const hit = cache.get(key);
  if (hit) return hit as readonly ChainRowOf<E, T>[];
  const spec = (CHAIN_SPECS[event] as Readonly<Record<string, ColSpec>>)[table];
  if (!spec) throw new Error(`chain: no spec for ${event}/${table}`);
  const rows = readChainTable(dir, table, { verify });
  validateRows(`${event}/${table}`, spec, rows);
  const out = deepFreeze(rows) as unknown as readonly ChainRowOf<E, T>[];
  cache.set(key, out);
  return out;
}

/** Clear the table cache (tests). */
export function clearChainCache(): void {
  cache.clear();
}

/** provenance.json of one event (null when absent). */
export function chainProvenance(event: ChainEvent, root: string = CHAIN_DATA_ROOT): Provenance | null {
  return readChainProvenance(chainEventDir(event, root));
}

/** Every table of an event that has a spec, and whether provenance lists exactly those tables. */
export function chainTableNames(event: ChainEvent): string[] {
  return Object.keys(CHAIN_SPECS[event]);
}

/**
 * Wallet-hash salt the puller used, per event, from the provenance labels ("wallet_hash salt: dev …" on the tables
 * that hold salted hashes). 'dev' = the repo's DEV_SALT: the hashes are NOT private. 'none' = no table of the event
 * carries a salted wallet hash. 'env' = salted with RCD_SALT at pull time.
 */
export function chainSaltSource(event: ChainEvent, root?: string): 'dev' | 'env' | 'none' {
  const p = chainProvenance(event, root);
  if (!p) throw new Error(`chain: no provenance for ${event}`);
  let src: 'dev' | 'env' | 'none' = 'none';
  for (const t of Object.values(p.tables)) {
    const labels = t.labels ?? {};
    for (const v of Object.values(labels)) {
      if (typeof v !== 'string') continue;
      if (/salt(ed)?:? dev|DEV_SALT/i.test(v)) src = 'dev';
      else if (/salt(ed)?:? env|RCD_SALT\)/i.test(v) && src === 'none') src = 'env';
    }
  }
  return src;
}

/** Load every table of an event (validation sweep; the build loads what it uses). */
export function loadAllChainTables(event: ChainEvent, opts: ChainLoadOptions = {}): Record<string, number> {
  const out: Record<string, number> = {};
  for (const t of chainTableNames(event)) out[t] = loadChainTable(event, t as ChainTableName<typeof event>, opts).length;
  return out;
}

/** BigInt of a raw column, or null. */
export function big(v: string | null): bigint | null {
  return v === null ? null : BigInt(v);
}

/** Raw integer string → float units (exact below 2^53, float rounding above). */
export function units(v: string, decimals: number): number {
  const b = BigInt(v);
  const neg = b < 0n;
  const a = neg ? -b : b;
  const base = 10n ** BigInt(decimals);
  const x = Number(a / base) + Number(a % base) / Number(base);
  return neg ? -x : x;
}
