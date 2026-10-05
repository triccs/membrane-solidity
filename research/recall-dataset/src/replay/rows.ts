// Row helpers shared by the E4, E3 and E1 replays (spec §7.1 `replays`, `hypotheses`).
//
// cell_key: spec §7.1 defines it as "the hash of (mechanism, return_leg, …, bound)"; src/schema.ts `cellKey` builds the
// joined tuple, and this file stores its sha256 prefix so the key is a hash, as the spec says, and short. The tuple
// itself is recoverable from the replay row's own columns plus the LTV band (ltvBand(m_value, ltv) for Membrane rows).

import { createHash } from 'node:crypto';
import type { HypothesisRow, PositionRow, Proxy, ReplayRow, TransmuterStateRow, VenueStateRow } from '../schema.ts';
import { cellKey } from '../schema.ts';
import type { ReplayOutcomeFields } from '../membrane/episode.ts';

/** Hex chars kept from sha256 for cell keys and replay ids (80 bits: collision-free at this dataset's size). */
export const KEY_HEX = 20;

export function sha(s: string, n: number = KEY_HEX): string {
  return createHash('sha256').update(s).digest('hex').slice(0, n);
}

export type CellDims = Parameters<typeof cellKey>[0];

/** The stored cell key: 'c-' + sha256(cellKey tuple). */
export function cellKeyHash(d: CellDims): string {
  return `c-${sha(cellKey(d))}`;
}

/** Deterministic replay id from the cell key and what varies inside a cell (member, keeper latency). */
export function replayId(cell: string, member: string, kFirstS: number | null, kExpS: number | null): string {
  return `r-${sha(`${cell}|${member}|${kFirstS ?? '-'}|${kExpS ?? '-'}`)}`;
}

/** Outcome columns of a replay with no keeper call (finishCursor with no episode, src/membrane/episode.ts). */
export function noCallOutcome(): ReplayOutcomeFields {
  return {
    t_breach_ts: null, t_arm_ts: null, t_sale_ts: null, breach_to_sale_s: null, n_calls: 0, cured: null,
    cure_margin_usd: null, r_cure_usd: null, r_liq_usd: null, recalled_usd: 0, recall_rolled_back_usd: 0,
    raised_ltv_revert: false, conversion_revert_ban: false, landing_ltv: null, exposed_usd: 0, exposed_consistent_usd: 0,
    rc: null, keeper_fee_usd: 0, stipend_usd: 0, protocol_fee_usd: 0, transmuter_fee_usd: 0, cdt_stranded_usd: 0,
    liq_discount_usd: 0, bad_debt_usd: 0, venue_banned: false,
  };
}

export const OUTCOME_KEYS: readonly (keyof ReplayOutcomeFields)[] = Object.keys(noCallOutcome()) as (keyof ReplayOutcomeFields)[];

export function pickOutcome(src: ReplayOutcomeFields): ReplayOutcomeFields {
  const o = {} as Record<string, unknown>;
  for (const k of OUTCOME_KEYS) o[k] = src[k];
  return o as unknown as ReplayOutcomeFields;
}

/** Column order of the `replays` table (spec §7.1 order, restricted to src/schema.ts ReplayRow). */
export const REPLAY_COLUMNS: readonly (keyof ReplayRow)[] = [
  'replay_id', 'cell_key', 'mechanism', 'return_leg', 'event_id', 'cluster_id', 'protocol', 'collateral', 'venue_id',
  'curator_vault_id', 'ltv', 'ltv_map', 'infeasible', 'venue_proxy', 'size_line', 'serve_rank', 'size_usd', 'p_over_d',
  'window_class', 'm_used', 'm_value', 'oracle_id', 'rate_scenario', 'stress_scenario', 'bond_scenario', 'ov_scenario',
  'tm_scenario', 'policy_scenario', 'borrower_policy', 'fill_rule', 'k_first_s', 'k_exp_s', 't_breach_ts', 't_arm_ts',
  't_sale_ts', 'breach_to_sale_s', 'n_calls', 'cured', 'cure_margin_usd', 'r_cure_usd', 'r_liq_usd', 'recalled_usd',
  'recall_rolled_back_usd', 'raised_ltv_revert', 'conversion_revert_ban', 'landing_ltv', 'exposed_usd',
  'exposed_consistent_usd', 'rc', 'keeper_fee_usd', 'stipend_usd', 'protocol_fee_usd', 'transmuter_fee_usd',
  'cdt_stranded_usd', 'liq_discount_usd', 'bad_debt_usd', 'venue_banned', 'bond_required_usd', 'bridge_required_usd',
  'salr_bps', 'calm_gap_bps_yr', 'holding_days_median', 'proxy', 'proxy_err_usd', 'bound',
];

/** Column order of the `hypotheses` table (spec §7.1, `tier` after `verdict`). */
export const HYPOTHESIS_COLUMNS: readonly (keyof HypothesisRow)[] = [
  'hyp_id', 'ts', 'rung', 'change', 'cell_key', 'result', 'verdict', 'tier', 'notes',
];

/** Column order of the `positions` table (spec §7.1 order; venue_id after chain_id, see src/schema.ts PositionRow). */
export const POSITION_COLUMNS: readonly (keyof PositionRow)[] = [
  'position_key', 'event_id', 'protocol', 'chain_id', 'venue_id', 'wallet_hash', 'collateral', 'debt_asset', 'ltv',
  'lltv_or_lt', 'size_usd', 'deployed_usd', 'cluster_id', 'open_ts', 'close_ts',
];

/** Column order of the `venue_state` table (spec §7.1 order; the Aave flags and accrued_to_treasury, see schema.ts). */
export const VENUE_STATE_COLUMNS: readonly (keyof VenueStateRow)[] = [
  'venue_id', 'block', 'ts', 'tx_index_range', 'supply', 'borrow', 'available_liq', 'underlying_balance', 'deficit',
  'utilization', 'supply_rate', 'borrow_rate', 'optimal_usage_ratio', 'paused', 'frozen', 'active', 'borrowing_enabled',
  'accrued_to_treasury', 'supply_cap', 'borrow_cap', 'queue_depth', 'cooldown_s', 'ln_implied_rate', 'mid_px_usd',
  'nav_px_usd', 'depth_curve', 'cdt_buffer', 'usdc_idle', 'proxy', 'proxy_err_usd',
];

/** Column order of the `transmuter_state` table (spec §7.1). */
export const TRANSMUTER_STATE_COLUMNS: readonly (keyof TransmuterStateRow)[] = [
  'block', 'ts', 'cumulative_paired_deposited', 'cumulative_paired_swapped_in', 'transmuter_cdt', 'senior_refill_escrow',
  'usage_fee', 'util_fee', 'scenario',
];

/**
 * The MANIFEST `verdict_counts` key of a hypotheses row: `<prefix>:<change>` for clean-story rows (prefix = the hyp_id's
 * first segment: e4, e3, e1) and `gate1:<tier>:<change>` for gate 1 rows, so the committed and raw tiers are counted
 * apart (spec §7.1: each tier writes its own two rows per census row).
 */
export function verdictCountKey(h: Pick<HypothesisRow, 'hyp_id' | 'change' | 'tier'>): string {
  const prefix = h.hyp_id.split(':')[0]!;
  return prefix === 'gate1' ? `gate1:${h.tier}:${h.change}` : `${prefix}:${h.change}`;
}

/** A proxy register entry (MANIFEST.json `proxies`): every assumption an output rests on, where it applies, and its side. */
export interface ProxyEntry {
  id: string;
  side: Proxy | 'label';
  value: string;
  appliesTo: string;
  source: string;
}
