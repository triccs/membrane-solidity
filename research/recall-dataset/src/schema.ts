// Row types for the Recall Coverage Dataset (spec §7.1, docs/RESEARCH-RECALL-COVERAGE-DATASET.md).
// Units: USD as float; rates as APR float; LTVs as float 0–1; time as UTC seconds; blocks as integers.
// A missing value is null, never zero.

export type EventId = 'EV-1' | 'EV-2' | 'EV-3' | 'EV-4' | 'EV-4s';
export type EventClass = 'wick' | 'venue_freeze' | 'util_lock' | 'oracle_dip';
/** Spec §7.1 proxy levels, in order none < hourly < bound_best < bound_worst. Nothing else is a proxy level. */
export type Proxy = 'none' | 'hourly' | 'bound_best' | 'bound_worst';
/**
 * Provenance tags that are NOT §7.1 proxy levels: spec §7.1 names them labels ("Provenance tags without an error bound
 * are labels, not proxy levels"): a value read on a fork replay (a block-pinned eth_call against a forked state, e.g.
 * Wamia's EV-4 replay) or a block number estimated from the 12 s slot time (e.g. EV-4s end_block). A row built on one
 * keeps the proxy level its inputs earn and carries the tag as a label (MANIFEST.json `proxies` / `label_counts`).
 */
export const PROVENANCE_LABELS = {
  fork_replay: 'provenance:fork_replay',
  slot_estimated: 'provenance:slot_estimated',
} as const;
export type ProvenanceLabel = (typeof PROVENANCE_LABELS)[keyof typeof PROVENANCE_LABELS];
export type Protocol = 'aave' | 'morpho' | 'membrane';
export type WindowClass = 'no_delay' | 'delayed_w04' | 'delayed_w95' | 'delayed_optin_instant' | 'n/a';
export type ReturnLeg = 'master' | 'carry' | 'dex_nonusdc';
export type RateScenario = 'MR-CODE' | 'MR-CARRY' | 'MR-DESIGN-a-seed' | 'MR-DESIGN-a-track' | 'n/a';
export type StressScenario = 'off' | 'gate_u95' | 'gate_u100' | 'n/a';
export type BondScenario = 'none' | 'carry_code' | 'carry_design' | 'n/a';
export type OvScenario = 'ov0' | 'ova' | 'n/a';
export type TmScenario = 'TM-unbound' | 'TM-launch-1' | 'TM-launch-10' | 'onchain' | 'n/a';
/** Spec §7.1 `replays.policy_scenario`, exactly (OQ-2 commit_partial_recall_*; §3.3/§3.4 carry_ban_12h). */
export type PolicyScenario =
  | 'baseline' | 'probe_fixed' | 'commit_partial_recall_unpaid' | 'commit_partial_recall_paid'
  | 'restore_to_M_nodelay' | 'restore_gap_scaled' | 'borrow_limit_at_B' | 'delayed_usd_segment' | 'recall_to_cure'
  | 'recall_to_B' | 'bonded_spread_floor' | 'carry_ban_12h' | 'susde_dv_fixed';
export const POLICY_SCENARIOS: readonly PolicyScenario[] = [
  'baseline', 'probe_fixed', 'commit_partial_recall_unpaid', 'commit_partial_recall_paid', 'restore_to_M_nodelay',
  'restore_gap_scaled', 'borrow_limit_at_B', 'delayed_usd_segment', 'recall_to_cure', 'recall_to_B', 'bonded_spread_floor',
  'carry_ban_12h', 'susde_dv_fixed',
];
export type BorrowerPolicy = 'none' | 'self_repay_0.5pp' | 'self_repay_1pp';
export type FillRule = 'front' | 'prorata' | 'back' | 'contractual';
export type SizeLine = '1x' | '10x' | '100x' | 'cap';
export type ServeRank = 'only' | 'first' | 'median' | 'last';
export type LtvMap = 'same_ltv' | 'same_buffer' | 'own_safe_ltv';
export type Mechanism = 'spec' | 'census_compat';
export type OracleId =
  | 'incumbent' | 'membrane_core' | 'membrane_esa_max15' | 'membrane_esa_max25' | 'membrane_esa_max50'
  | 'fixed_curve' | 'capped_discount_max' | 'capped_discount_p99';
export type Bound = 'best' | 'worst' | 'none';

export interface VenueRow {
  venue_id: string; chain_id: number; layer: 'external' | 'dv' | 'curator_vault'; protocol: string;
  dv_variant: 'aave-v3' | 'erc4626' | 'yearn-v2' | 'susde' | null; parent_venue_id: string | null;
  queue_index: number | null; adapter_type: string; asset: string; exit_asset: string; exit_chain: string[];
  exit_path: string; maturity_ts: number | null; underlying: string | null;
  band: 'instant' | 'cooling' | 'illiquid'; membrane_reachable: boolean;
  fill_rule_contractual: 'none' | 'fifo' | 'prorata_epoch';
  venue_cap_usd: number | null; aum_cap_usd: number | null; dv_buffer_bps: number | null;
}

export interface EventRow {
  event_id: EventId; name: string; chain_ids: number[]; start_ts: number; end_ts: number;
  start_block: number; end_block: number; class: EventClass; path: 'real' | 'synthetic_repricing'; notes: string;
}

export interface VenueStateRow {
  venue_id: string; block: number; ts: number; tx_index_range: string | null;
  supply: number | null; borrow: number | null; available_liq: number | null; underlying_balance: number | null;
  deficit: number | null; utilization: number | null; supply_rate: number | null; borrow_rate: number | null;
  optimal_usage_ratio: number | null; paused: boolean | null; frozen: boolean | null;
  /** Aave reserve flags (ReserveConfiguration `active`, `borrowingEnabled`); null for venues without them. */
  active: boolean | null; borrowing_enabled: boolean | null;
  /** Aave `accruedToTreasury` (scaled) × liquidity index, in USD: reserve interest owed to the treasury and not yet
   *  minted. null for venues without it. */
  accrued_to_treasury: number | null;
  supply_cap: number | null; borrow_cap: number | null; queue_depth: number | null; cooldown_s: number | null;
  ln_implied_rate: number | null; mid_px_usd: number | null; nav_px_usd: number | null;
  depth_curve: Record<string, number> | null; cdt_buffer: number | null; usdc_idle: number | null;
  proxy: Proxy; proxy_err_usd: number | null;
}

/** Spec §7.1 `transmuter_state` (formerly ReturnLegRow; the task's "return_leg" table). PK (block, scenario). */
export interface TransmuterStateRow {
  block: number; ts: number; cumulative_paired_deposited: number | null; cumulative_paired_swapped_in: number | null;
  transmuter_cdt: number | null; senior_refill_escrow: number | null; usage_fee: number; util_fee: number;
  scenario: TmScenario;
}

export interface OraclePathRow {
  event_id: EventId; oracle_id: OracleId; block: number; ts: number; price_usd: number;
  market_px_usd: number | null; unpriceable: boolean; proxy: Proxy;
}

export interface ExitCurveRow {
  venue_id: string; event_id: EventId; start_block: number; window_s: number; slippage_bps: number;
  slippage_ref: 'nav' | 'mid'; aggregate_need_usd: number; fill_rule: FillRule; amm_recovery: 'none' | 'full' | null;
  membrane_position_usd: number | null; returnable_usd: number; transmuter_fee_bps: number | null;
  proxy: Proxy; proxy_err_usd: number | null;
}

export interface PositionRow {
  /** venue_id: the venue the position borrows from (incumbent market or reserve), a `venues` key. Part of the §11
   *  step 3 cluster key (spec §7.1 column notes). */
  position_key: string; event_id: EventId; protocol: Protocol; chain_id: number; venue_id: string; wallet_hash: string;
  collateral: string; debt_asset: string; ltv: number; lltv_or_lt: number; size_usd: number;
  deployed_usd: number | null; cluster_id: string; open_ts: number | null; close_ts: number | null;
}

export interface ReplayRow {
  replay_id: string; cell_key: string; mechanism: Mechanism; return_leg: ReturnLeg | 'n/a';
  event_id: EventId; cluster_id: string; protocol: Protocol; collateral: string; venue_id: string;
  curator_vault_id: string | null; ltv: number; ltv_map: LtvMap; infeasible: boolean; venue_proxy: boolean;
  size_line: SizeLine; serve_rank: ServeRank; size_usd: number; p_over_d: number | null;
  window_class: WindowClass; m_used: 'temp_ltv' | 'cap' | 'n/a'; m_value: number | null; oracle_id: OracleId;
  rate_scenario: RateScenario; stress_scenario: StressScenario; bond_scenario: BondScenario;
  ov_scenario: OvScenario; tm_scenario: TmScenario; policy_scenario: PolicyScenario;
  borrower_policy: BorrowerPolicy; fill_rule: FillRule; k_first_s: number | null; k_exp_s: number | null;
  t_breach_ts: number | null; t_arm_ts: number | null; t_sale_ts: number | null; breach_to_sale_s: number | null;
  n_calls: number; cured: boolean | null; cure_margin_usd: number | null; r_cure_usd: number | null;
  r_liq_usd: number | null; recalled_usd: number; recall_rolled_back_usd: number; raised_ltv_revert: boolean;
  conversion_revert_ban: boolean; landing_ltv: number | null; exposed_usd: number; exposed_consistent_usd: number | null;
  rc: number | null; keeper_fee_usd: number; stipend_usd: number; protocol_fee_usd: number;
  transmuter_fee_usd: number; cdt_stranded_usd: number; liq_discount_usd: number; bad_debt_usd: number;
  venue_banned: boolean;
  /** §4.4: carry lines only (carry and dex_nonusdc); null on master, incumbent and census rows. */
  bond_required_usd: number | null; bridge_required_usd: number | null;
  salr_bps: number | null; calm_gap_bps_yr: number | null; holding_days_median: number | null;
  proxy: Proxy; proxy_err_usd: number | null; bound: Bound;
}

/**
 * Spec §7.1 verdicts: pass | near_miss | miss | incomplete | n/a (n/a only on gate 1 `change = spec` rows).
 * `incomplete`: a clean-story test cannot be decided from the data held (no MR-DESIGN sibling, no SALR or calm history,
 * or the §11 Material case with h unknown and signs that differ), instead of an invented pass or miss (score.ts).
 */
export type HypothesisVerdict = 'pass' | 'near_miss' | 'miss' | 'n/a' | 'incomplete';
/** Spec §7.1: raw | committed on gate 1 rows (§8.2 tiers); n/a on every other row. */
export type HypothesisTier = 'raw' | 'committed' | 'n/a';

export interface HypothesisRow {
  hyp_id: string; ts: number; rung: number; change: string; cell_key: string; result: string;
  verdict: HypothesisVerdict; tier: HypothesisTier; notes: string;
}

/** Stable cell key (spec §7.1): the dimensions a cell's replays must never blend across. */
export function cellKey(r: Pick<ReplayRow,
  'mechanism' | 'return_leg' | 'stress_scenario' | 'bond_scenario' | 'event_id' | 'cluster_id' | 'protocol' |
  'collateral' | 'venue_id' | 'curator_vault_id' | 'ltv_map' | 'size_line' | 'serve_rank' | 'window_class' |
  'm_used' | 'oracle_id' | 'rate_scenario' | 'ov_scenario' | 'tm_scenario' | 'policy_scenario' |
  'borrower_policy' | 'fill_rule' | 'bound'> & { ltv_band: string }): string {
  return [r.mechanism, r.return_leg, r.stress_scenario, r.bond_scenario, r.event_id, r.cluster_id, r.protocol,
    r.collateral, r.venue_id, r.curator_vault_id ?? '-', r.ltv_band, r.ltv_map, r.size_line, r.serve_rank,
    r.window_class, r.m_used, r.oracle_id, r.rate_scenario, r.ov_scenario, r.tm_scenario, r.policy_scenario,
    r.borrower_policy, r.fill_rule, r.bound].join('|');
}
