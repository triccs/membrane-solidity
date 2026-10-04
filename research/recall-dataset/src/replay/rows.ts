// Row helpers shared by the E4 and E1 replays (spec §7.1 `replays`, `hypotheses`).
//
// cell_key: spec §7.1 defines it as "the hash of (mechanism, return_leg, …, bound)"; src/schema.ts `cellKey` builds the
// joined tuple, and this file stores its sha256 prefix so the key is a hash, as the spec says, and short. The tuple
// itself is recoverable from the replay row's own columns plus the LTV band (ltvBand(m_value, ltv) for Membrane rows).

import { createHash } from 'node:crypto';
import type { HypothesisRow, Proxy, ReplayRow } from '../schema.ts';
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
  'cdt_stranded_usd', 'liq_discount_usd', 'bad_debt_usd', 'venue_banned', 'salr_bps', 'calm_gap_bps_yr',
  'holding_days_median', 'proxy', 'proxy_err_usd', 'bound',
];

/**
 * `hypotheses` row as written (spec §7.1). Two columns the shared schema lacks are added here: `tier` (gate 1 rows;
 * 'n/a' elsewhere) and the verdict 'n/a' (gate 1 `change = spec` rows). Requested as a src/schema.ts change.
 */
export type HypothesisOut = Omit<HypothesisRow, 'verdict'> & {
  verdict: HypothesisRow['verdict'] | 'n/a';
  tier: 'raw' | 'committed' | 'n/a';
};

export const HYPOTHESIS_COLUMNS: readonly (keyof HypothesisOut)[] = [
  'hyp_id', 'ts', 'rung', 'change', 'cell_key', 'result', 'verdict', 'tier', 'notes',
];

/** A proxy register entry (MANIFEST.json `proxies`): every assumption an output rests on, where it applies, and its side. */
export interface ProxyEntry {
  id: string;
  side: Proxy | 'label';
  value: string;
  appliesTo: string;
  source: string;
}
