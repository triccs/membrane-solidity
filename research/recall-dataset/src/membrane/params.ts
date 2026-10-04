// Membrane deploy parameters and window-class presets for the recall step (spec §3.1, §3.5, §4.1, §6.1).
//
// Every number here is either read from source (file:line cited, Membrane master @ 32056e97 unless marked
// "carry", which is origin/feat/curator-incentives-integration @ 236cdf97) or is a named modeling assumption
// with a comment that says so. Nothing else in src/membrane/ may hard-code a protocol number.

import type { MembraneConfig } from '../common/contracts.ts';
import type { PolicyScenario, ReturnLeg, WindowClass } from '../schema.ts';

// ---------------------------------------------------------------------------------------------------------
// Code constants (master @ 32056e97)
// ---------------------------------------------------------------------------------------------------------

/** Protocol liquidation fee at deploy: `LIQ_FEE = 1e16` (script/DeployFullSystem.s.sol:198). Cap 5%
 *  (`MAX_LIQ_FEE_LE = 5e16`, contracts/LiquidationEngine.sol:420). */
export const LIQ_FEE_DEPLOY = 0.01;
export const LIQ_FEE_CAP = 0.05;

/** Liquidation debt minimum at deploy: `setLiqDebtMinimum(2000e18)` (script/DeployFullSystem.s.sol:486). */
export const LIQ_DEBT_MINIMUM_DEPLOY = 2000;
/** Library default when nothing is set: `DEBT_MINIMUM = 100e18` (contracts/lib/DeploymentDefaults.sol:51), written
 *  by the engine constructor (LiquidationEngine.sol:734). The Stream-4 Solidity fixture runs on it: it constructs
 *  the engine with liqFee 5e16 and never calls setLiqDebtMinimum (test/Stream4/Stream4LEFixture.t.sol:133). */
export const LIQ_DEBT_MINIMUM_LIBRARY = 100;

/** Gas stipend: `STIPEND_REF_VALUE = 20e18` credit-value at `STIPEND_REF_BASEFEE = 5 gwei`, linear in basefee
 *  (contracts/LiquidationEngine.sol:447-448, `_gasStipendValue` :953-955). CDT = $1, so 20 credit-value = $20. */
export const STIPEND_REF_USD = 20;
export const STIPEND_REF_BASEFEE_GWEI = 5;

/** Chunk-to-gas floor: dMin = max(liqDebtMinimum, CHUNK_GAS_MULT × stipend) (LiquidationEngine.sol:454, :2718-2720). */
export const CHUNK_GAS_MULT = 50;

/** Keeper-fee ramp hard cap `FEE_RAMP_CAP = 2e17` (LiquidationEngine.sol:440). */
export const FEE_RAMP_CAP = 0.2;

/** `_applyFeeCap`: when caller + protocol fees exceed collateral value, the caller rate becomes
 *  min(ONE_PERCENT_RAW, C / repayValue) and the protocol rate 0 (LiquidationEngine.sol:423, :2561-2574). */
export const FEE_CAP_CALLER_RATE = 0.01;

/** Fixed gap between max LTV and borrow LTV: `BORROW_LTV_GAP = 3e16` (contracts/lib/Constants.sol:39). */
export const BORROW_LTV_GAP = 0.03;

/**
 * USDC token unit: USDC.decimals() = 6 (read on chain for every E3 / E4 venue). The DeploymentVault, the CuratorVault
 * and the Transmuter move whole USDC units, so a USDC amount below one unit is 0 on chain. The model's float USD
 * arithmetic leaves sub-unit residues (about 1e-12 after a vault is drained) that the contracts would never move; the
 * vault model zeroes every USDC amount below this unit (curatorVault.ts) and the engine counts a recall delivery only from
 * this size (MIN_DELIVERY_USD). MODELING TOLERANCE (audit 0.2.0), not a protocol parameter.
 */
export const USDC_UNIT_USD = 1e-6;
/** Smallest recall delivery the engine counts as a delivery (LiquidationEngine.sol:1489-1494 `delta > 0`): one USDC unit. */
export const MIN_DELIVERY_USD = USDC_UNIT_USD;
/** x, or 0 when x is below one token unit (sub-unit float residue). */
export function subUnitZero(x: number, unit: number = USDC_UNIT_USD): number {
  return x >= unit ? x : 0;
}

/** Liquidation delay W: `LIQUIDATION_DELAY_S = 8 hours` (script/DeployFullSystem.s.sol:199). */
export const LIQUIDATION_DELAY_S = 28_800;

/** Post-cascade "fully liquidated" threshold: `RESIDUAL_DUST_VALUE = 1e18` (~$1)
 *  (contracts/lib/DeploymentDefaults.sol:35; read at LiquidationEngine.sol:1158). */
export const RESIDUAL_DUST_USD = 1;

/** Venue ban after a failed recall (spec §3.4). master: `VENUE_BAN_DURATION = 1 days`, pointer removed by
 *  swap-and-pop with its coverage stamp, bannedUntil overwritten (contracts/Cdp.sol:249, `markVenueLiquidationFailed`
 *  :3510-3538). carry: `12 hours`, pointer and coverage kept, ban extended to max(current, new) (carry
 *  contracts/Cdp.sol:285, :3335-3344). A `carry` line runs master's ban; the Carry ban is only the carry_ban_12h
 *  sensitivity (spec §3.3 "What a carry line runs", §3.4). */
export const BAN_S_MASTER = 86_400;
export const BAN_S_CARRY = 43_200;

/** Ceilings. `MAX_LTV_HARD_CAP = 9e17` (Constants.sol:23) is the delayed-class cap; `NO_DELAY_LTV_HARD_CAP =
 *  96e16` (Constants.sol:32) the no-delay cap; `MAX_STARTING_LTV = 4e17` (Constants.sol:189) the autonomous
 *  onboarding temp_ltv ceiling. */
export const MAX_LTV_HARD_CAP = 0.9;
export const NO_DELAY_LTV_HARD_CAP = 0.96;
export const MAX_STARTING_LTV = 0.4;

/** Delay buffers w (`max_threshold_to_delay`). No-delay listings stamp 0 when cap > 90%
 *  (script/DeployFullSystem.s.sol:1127); owner-path delayed listings use `LAUNCH_THRESHOLD_TO_DELAY = 4e16`
 *  (:254); autonomous `maybeOnboard` stamps `95e16` (contracts/Collateral.sol:348). */
export const W_NO_DELAY = 0;
export const W_OWNER_DELAYED = 0.04;
export const W_AUTONOMOUS = 0.95;

/** Transmuter usage fee at deploy `usage_fee: 1e16` (script/DeployFullSystem.s.sol:582) and cap
 *  `MAX_USAGE_FEE = 5e16` (Constants.sol:43). The public paired→CDT fee is
 *  usage_fee + (MAX_USAGE_FEE − usage_fee)·u² (contracts/Transmuter.sol:2394-2405). */
export const TM_USAGE_FEE_DEPLOY = 0.01;
export const MAX_USAGE_FEE = 0.05;

/** The CuratorVault probe haircut: `retrievableCdt` haircuts convertible USDC by MAX_USAGE_FEE
 *  (master contracts/vaults/CuratorVault.sol:1545-1551; carry CuratorIncentiveFacet.sol:489-491, B15). */
export const PROBE_HAIRCUT = MAX_USAGE_FEE;

/** DeploymentVault buffer at init: `bufferBps = 500`, `bufferCdtBps = 5000` (half pre-converted to CDT)
 *  (contracts/vaults/DeploymentVaultBase.sol:254-255). */
export const DV_BUFFER_BPS = 500;
export const DV_BUFFER_CDT_SHARE = 0.5;

/** Ethereum slot time. The keeper-latency grid's "1 block" (spec §4.1) is modeled as this many seconds: a call
 *  lands on the first tick at or after t_breach + ONE_BLOCK_S. Modeling assumption, not a contract value. */
export const ONE_BLOCK_S = 12;

/** Keeper-latency grids of spec §4.1 (seconds). Grid values, not defaults: makeConfig requires both. */
export const K_FIRST_GRID_S: readonly number[] = [ONE_BLOCK_S, 60, 600];
export const K_EXP_GRID_S: readonly number[] = [ONE_BLOCK_S, 3600];

/** Mid-window call spacing `k_poke` = 3,600 s (spec §4.1 "Mid-window calls"): calls at the first block at or after
 *  t_arm + n·k_poke for each n ≥ 1 with n·k_poke < W, i.e. n = 1…7 at W = 8h. A spec value, not a contract value. */
export const K_POKE_S = 3600;

/** Stipend in USD at a basefee (gwei): linear, `STIPEND_REF_VALUE * basefee / STIPEND_REF_BASEFEE`
 *  (LiquidationEngine.sol:953-955). basefee 0 ⇒ 0 (the Solidity test fixtures). */
export function stipendAtBasefee(basefeeGwei: number): number {
  return (STIPEND_REF_USD * basefeeGwei) / STIPEND_REF_BASEFEE_GWEI;
}

// ---------------------------------------------------------------------------------------------------------
// Window-class presets (spec §3.1)
// ---------------------------------------------------------------------------------------------------------

export interface WindowPreset {
  windowClass: Exclude<WindowClass, 'n/a'>;
  w: number;
  /** true ⇒ the engine runs instant mode: threshold = M, fee reference = M, no timer. */
  instant: boolean;
  source: string;
}

export const WINDOW_PRESETS: Readonly<Record<Exclude<WindowClass, 'n/a'>, WindowPreset>> = {
  no_delay: {
    windowClass: 'no_delay', w: W_NO_DELAY, instant: true,
    source: 'cap > 90% stamps max_threshold_to_delay = 0 (script/DeployFullSystem.s.sol:1127; ' +
      'contracts/Collateral.sol:424-432); a zero window rides instant mode (LiquidationEngine.sol:1572)',
  },
  delayed_w04: {
    windowClass: 'delayed_w04', w: W_OWNER_DELAYED, instant: false,
    source: 'owner-path delayed listing, LAUNCH_THRESHOLD_TO_DELAY = 4e16 (script/DeployFullSystem.s.sol:254); ' +
      'T = M(1 + w) (LiquidationEngine._immediateThreshold :2554-2557)',
  },
  delayed_w95: {
    windowClass: 'delayed_w95', w: W_AUTONOMOUS, instant: false,
    source: 'autonomous maybeOnboard stamps max_threshold_to_delay = 95e16 (contracts/Collateral.sol:348)',
  },
  delayed_optin_instant: {
    windowClass: 'delayed_optin_instant', w: W_OWNER_DELAYED, instant: true,
    source: 'delayed-class owner opt-in setInstantLiquidationMode (LiquidationEngine.sol:890-901); ' +
      'instant mode reads _instantMode[key] (:1572)',
  },
};

/** Ban duration by return leg and policy (spec §3.3, §3.4): master's 1-day ban on every line, carry included; the
 *  Carry branch's 12h ban only under the carry_ban_12h sensitivity. */
export function banSecondsFor(leg: ReturnLeg, policy: PolicyScenario = 'baseline'): number {
  if (leg === 'dex_nonusdc') throw new Error('banSecondsFor: return leg dex_nonusdc has no code base (a counterfactual)');
  if (policy === 'carry_ban_12h') {
    if (leg !== 'carry') throw new Error('banSecondsFor: carry_ban_12h is a carry-line sensitivity (spec §3.3)');
    return BAN_S_CARRY;
  }
  return BAN_S_MASTER;
}

/** Ban rule by policy (spec §3.4): 'carry' (pointer kept, ban extended) only under carry_ban_12h, else 'master'. */
export function banRuleFor(policy: PolicyScenario = 'baseline'): MembraneConfig['banRule'] {
  return policy === 'carry_ban_12h' ? 'carry' : 'master';
}

/**
 * Engine lanes for a `carry` line. The Carry branch forks from master before the 2026-09-17/19 liquidation
 * changes: it has no no-delay class, no paid recall-only lane and no monotone check (spec B18; carry
 * LiquidationEngine.sol:1422-1478). The spec rules that a `carry` line runs master's liquidation engine and listings
 * (the 96% no-delay class, the paid recall-only lane, the monotone check and the 1-day ban, spec §3.3) with the
 * Carry branch's vault and return leg (fee-free, inventory-only, uncaught conversion failure). No branch holds this
 * combination until a merge (B18). Outputs on carry lines carry this label.
 */
export const CARRY_ENGINE_LANES = 'master_lanes_and_ban_with_carry_return_leg' as const;

/** The two OQ-2 counterfactuals (spec §4.1, §8.2): a §4.1 mid-window call commits its recall (no sale, timer
 *  unchanged). `_paid` also charges the keeper and protocol fee on the recall. */
export const COMMIT_PARTIAL_RECALL_POLICIES: readonly PolicyScenario[] = ['commit_partial_recall_unpaid', 'commit_partial_recall_paid'];
export function commitsPartialRecall(policy: PolicyScenario): boolean {
  return policy === 'commit_partial_recall_unpaid' || policy === 'commit_partial_recall_paid';
}

// ---------------------------------------------------------------------------------------------------------
// Config factory
// ---------------------------------------------------------------------------------------------------------

/** Fields with no code-backed default: the caller must name them for every cell (spec §4.7). */
export type RequiredConfigKeys = 'windowClass' | 'M' | 'returnLeg' | 'tm' | 'kFirstS' | 'kExpS';

export type ConfigInput = Pick<MembraneConfig, RequiredConfigKeys> & Partial<Omit<MembraneConfig, RequiredConfigKeys>>;

/**
 * Build a MembraneConfig. Code-backed fields default to the master deploy values above; `w` defaults to the
 * window-class preset, `banS` / `banRule` to master's 1-day ban with pointer removal (the carry_ban_12h policy
 * selects the Carry ban). Required (no silent default): windowClass, M, returnLeg, tm, kFirstS, kExpS.
 */
export function makeConfig(input: ConfigInput): MembraneConfig {
  const missing = (['windowClass', 'M', 'returnLeg', 'tm', 'kFirstS', 'kExpS'] as const)
    .filter((k) => (input as Record<string, unknown>)[k] === undefined);
  if (missing.length > 0) throw new Error(`makeConfig: missing required field(s): ${missing.join(', ')}`);
  if (input.windowClass === 'n/a') throw new Error('makeConfig: windowClass n/a is not a Membrane cell');
  const preset = WINDOW_PRESETS[input.windowClass];
  const policy = input.policy ?? 'baseline';
  const cfg: MembraneConfig = {
    windowClass: input.windowClass,
    M: input.M,
    gap: input.gap ?? BORROW_LTV_GAP,
    w: input.w ?? preset.w,
    delayS: input.delayS ?? LIQUIDATION_DELAY_S,
    liqFee: input.liqFee ?? LIQ_FEE_DEPLOY,
    rampCap: input.rampCap ?? FEE_RAMP_CAP,
    stipendUsd: input.stipendUsd ?? STIPEND_REF_USD,
    liqDebtMinimum: input.liqDebtMinimum ?? LIQ_DEBT_MINIMUM_DEPLOY,
    chunkGasMult: input.chunkGasMult ?? CHUNK_GAS_MULT,
    returnLeg: input.returnLeg,
    policy,
    tm: input.tm,
    kFirstS: input.kFirstS,
    kExpS: input.kExpS,
    banS: input.banS ?? banSecondsFor(input.returnLeg, policy),
    banRule: input.banRule ?? banRuleFor(policy),
  };
  validateConfig(cfg);
  return cfg;
}

export function validateConfig(cfg: MembraneConfig): void {
  const bad = (m: string): never => { throw new Error(`MembraneConfig: ${m}`); };
  if (!(cfg.M > 0 && cfg.M < 1)) bad(`M must be in (0,1), got ${cfg.M}`);
  if (!(cfg.gap >= 0 && cfg.gap < cfg.M)) bad(`gap must be in [0, M), got ${cfg.gap}`);
  if (!(cfg.w >= 0)) bad(`w must be >= 0, got ${cfg.w}`);
  if (cfg.windowClass === 'no_delay' && cfg.w !== 0) bad('no_delay requires w = 0');
  if (!(cfg.liqFee >= 0 && cfg.liqFee <= LIQ_FEE_CAP)) bad(`liqFee must be in [0, ${LIQ_FEE_CAP}]`);
  if (!(cfg.rampCap >= 0 && cfg.rampCap <= 1)) bad('rampCap must be in [0,1]');
  if (!(cfg.stipendUsd >= 0)) bad('stipendUsd must be >= 0');
  if (!(cfg.liqDebtMinimum >= 0)) bad('liqDebtMinimum must be >= 0');
  if (!(cfg.delayS > 0)) bad('delayS must be > 0');
  if (!(cfg.kFirstS >= 0) || !(cfg.kExpS >= 0)) bad('keeper latencies must be >= 0');
  if (!(cfg.banS > 0)) bad('banS must be > 0');
  if (cfg.banRule !== 'master' && cfg.banRule !== 'carry') bad(`banRule must be master | carry, got ${String(cfg.banRule)}`);
  if (cfg.returnLeg === 'dex_nonusdc') bad('return leg dex_nonusdc is a counterfactual this engine does not model');
  if (cfg.policy === 'carry_ban_12h' && cfg.returnLeg !== 'carry') bad('carry_ban_12h is a carry-line sensitivity (spec §3.3)');
}

/** Whether the engine runs instant mode for this config (no timer; threshold and fee reference = M). */
export function isInstantMode(cfg: MembraneConfig): boolean {
  return cfg.w === 0 || cfg.windowClass === 'delayed_optin_instant';
}

/** Immediate threshold T = M·(1 + w) (LiquidationEngine._immediateThreshold :2554-2557); M in instant mode. */
export function immediateThreshold(cfg: MembraneConfig): number {
  return isInstantMode(cfg) ? cfg.M : cfg.M * (1 + cfg.w);
}

/**
 * Effective restore gap g (B = M − g). baseline: BORROW_LTV_GAP. Policy `restore_gap_scaled` (OQ-15 F2,
 * counterfactual): g = min(0.03, (1 − M)/4).
 */
export function effectiveGap(cfg: MembraneConfig): number {
  if (cfg.policy === 'restore_gap_scaled') return Math.min(cfg.gap, (1 - cfg.M) / 4);
  return cfg.gap;
}

/** Effective chunk minimum dMin = max(liqDebtMinimum, CHUNK_GAS_MULT × stipend) (LiquidationEngine.sol:2718-2720). */
export function effectiveDebtMinimum(cfg: MembraneConfig): number {
  return Math.max(cfg.liqDebtMinimum, cfg.chunkGasMult * cfg.stipendUsd);
}
