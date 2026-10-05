// Membrane recall coverage estimator: one position, one stress scenario.
//
// Plain JavaScript ES module. No imports, no dependencies; it runs unchanged in Node (`import { estimate } from
// './estimator.js'`) and in a browser (`<script type="module">`). Types are JSDoc only.
//
// What it does. Given one position (collateral C, debt D, deployed principal P) and one scenario (a price path, the
// external venue's liquidity, a sale discount, keeper latencies), it runs the position through:
//   1. Membrane's liquidation path on master 32056e97 (or a `carry` line: master 32056e97 liquidation with the Carry
//      236cdf97 return leg; not one system on any branch yet), with recall from a CuratorVault -> DeploymentVault ->
//      external venue, and
//   2. the incumbent rule liquidators (Aave v3 and Morpho Blue) on the same position and the same path.
// The recall ask is an input (`askSizing`, spec OQ-18, §8.2 "Recall sizing"): 'full_debt' is master today (up to the whole
// debt, the default); 'to_B' is the owner's direction of 2026-10-05 (D − B·C; not built); 'to_cure' is the spec §8.2
// lower bound (land at M after the cure lane's fees; not built). They are the package engine's policy_scenario baseline,
// recall_to_B and recall_to_cure.
// It returns the replay fields of spec §7.1 (breach time, calls, E recalled, cure flag, X sold, RC, fees, landing LTV,
// the monotone-lock flag, bad debt), the incumbent outcome, a plain-language list of steps (`why`) and conclusions
// written as claim / how / evidence / what would refute it / scope.
//
// How it is built. The core is a line-by-line port of the dataset package's engine, so it can be cross-checked:
//   src/membrane/engine.ts       liquidateCall (Cdp gate, Step 1.5 recall, Step 2 lanes, Step 9 fees, sell wall, monotone check)
//   src/membrane/episode.ts      the keeper schedule of spec §4.1 (breach, k_first, arm, mid-window calls, expiry, retries)
//   src/membrane/curatorVault.ts the CuratorVault probe and repayUserDebt, one DeploymentVault queue entry (B1, B7, B15, B16)
//   src/membrane/transmuter.ts   the master / carry return leg
//   src/incumbents/morphoBlue.ts morphoRuleLiquidator (full close at the first HF < 1, LIF)
//   src/incumbents/aaveV3.ts     aaveRuleLiquidator (close factor, bonus, dust rule)
// test/estimator.engine.test.ts runs seeded random cases and named edge cases through both and requires every output
// field to agree within 1e-9 relative. Contract citations are to master @ 32056e97 unless marked carry @ 236cdf97.
// Spec = docs/RESEARCH-RECALL-COVERAGE-DATASET.md.

// =====================================================================================================================
// Parameters (each value is read from code; the file:line is the source; src/membrane/params.ts holds the same values)
// =====================================================================================================================

/** Code bases a line can name (spec §3.3). */
export const CODE_BASE = Object.freeze({
  master: 'master 32056e97',
  carry: 'master 32056e97 liquidation with the Carry 236cdf97 return leg, bonds and rates (not one system on any branch yet)',
});

/** Protocol constants, master @ 32056e97. Each one equals the same-named export of src/membrane/params.ts (tested). */
export const PARAMS = Object.freeze({
  /** `LIQ_FEE = 1e16` (script/DeployFullSystem.s.sol:198); cap `MAX_LIQ_FEE_LE = 5e16` (LiquidationEngine.sol:420). */
  LIQ_FEE_DEPLOY: 0.01,
  LIQ_FEE_CAP: 0.05,
  /** `setLiqDebtMinimum(2000e18)` (script/DeployFullSystem.s.sol:486). */
  LIQ_DEBT_MINIMUM_DEPLOY: 2000,
  /** `STIPEND_REF_VALUE = 20e18` at 5 gwei, linear in basefee (LiquidationEngine.sol:447-448, :953-955). */
  STIPEND_REF_USD: 20,
  STIPEND_REF_BASEFEE_GWEI: 5,
  /** dMin = max(liqDebtMinimum, 50 × stipend) (LiquidationEngine.sol:454, :2718-2720). */
  CHUNK_GAS_MULT: 50,
  /** `FEE_RAMP_CAP = 2e17` (LiquidationEngine.sol:440). */
  FEE_RAMP_CAP: 0.2,
  /** `_applyFeeCap`: caller rate → min(1%, C/base), protocol → 0 when the fees exceed C (LiquidationEngine.sol:423, :2561-2574). */
  FEE_CAP_CALLER_RATE: 0.01,
  /** `BORROW_LTV_GAP = 3e16` (contracts/lib/Constants.sol:39): B = M − 0.03, the sale's restore target. Not a borrow limit (OQ-16). */
  BORROW_LTV_GAP: 0.03,
  /** One USDC unit (USDC.decimals() = 6): a smaller float residue never moves on chain (params.ts USDC_UNIT_USD). */
  USDC_UNIT_USD: 1e-6,
  /** `LIQUIDATION_DELAY_S = 8 hours` (script/DeployFullSystem.s.sol:199). */
  LIQUIDATION_DELAY_S: 28_800,
  /** `RESIDUAL_DUST_VALUE = 1e18` (~$1) (contracts/lib/DeploymentDefaults.sol:35; LiquidationEngine.sol:1158). */
  RESIDUAL_DUST_USD: 1,
  /** `VENUE_BAN_DURATION = 1 days` (Cdp.sol:249): master's ban, used on every line (spec §3.3, §3.4). */
  BAN_S_MASTER: 86_400,
  /** Delay buffers w: 0 no-delay (DeployFullSystem.s.sol:1127), 4% owner-path (:254), 95% autonomous (Collateral.sol:348). */
  W_NO_DELAY: 0,
  W_OWNER_DELAYED: 0.04,
  W_AUTONOMOUS: 0.95,
  /** Transmuter `usage_fee: 1e16` (DeployFullSystem.s.sol:582) and `MAX_USAGE_FEE = 5e16` (Constants.sol:43). */
  TM_USAGE_FEE_DEPLOY: 0.01,
  MAX_USAGE_FEE: 0.05,
  /** The CuratorVault probe haircut = MAX_USAGE_FEE (CuratorVault.sol:1545-1551; carry CuratorIncentiveFacet.sol:489-491, B15). */
  PROBE_HAIRCUT: 0.05,
  /** DeploymentVault buffer `bufferBps = 500`, `bufferCdtBps = 5000` (DeploymentVaultBase.sol:254-255). */
  DV_BUFFER_BPS: 500,
  DV_BUFFER_CDT_SHARE: 0.5,
  /** Slot time; the keeper grid's "1 block" (params.ts ONE_BLOCK_S, a modeling value). */
  ONE_BLOCK_S: 12,
  /** Mid-window call spacing k_poke (spec §4.1). */
  K_POKE_S: 3600,
  /** Ceilings: MAX_LTV_HARD_CAP 0.9, NO_DELAY_LTV_HARD_CAP 0.96, MAX_STARTING_LTV 0.4 (Constants.sol:23, :32, :189). */
  MAX_LTV_HARD_CAP: 0.9,
  NO_DELAY_LTV_HARD_CAP: 0.96,
  MAX_STARTING_LTV: 0.4,
});

/** Float tolerance on "L′ ≤ M" and the monotone check (engine.ts LTV_REL_EPS); not a protocol value. */
export const LTV_REL_EPS = 1e-12;

/**
 * The Step 1.5 recall ask (spec §3.2, §8.2 "Recall sizing", OQ-18): the target every venue is asked against,
 * ask_v = min(retrievable_v, target − repaid) (LiquidationEngine.sol:1451-1454). Each maps to the package engine's
 * `policy_scenario` (src/membrane/engine.ts liquidateCall `recallTarget`); everything after Step 1.5 is master's code
 * under all three. `rule` and `status` equal engine.ts RECALL_TO_B_SIZING / RECALL_TO_B_STATUS and RECALL_TO_CURE_SIZING
 * (tested).
 *  - full_debt: master 32056e97 today. Step 1.5 runs with `p.repayTarget = td`, the whole debt (:1314-1320); Step 2
 *    narrows the target to _getRepayQuantities (L down to B) only after the recall (:1748-1761, :2700-2737).
 *  - to_B: the owner's direction of 2026-10-05, verbatim: "The engine needs to only ask for what needs to be liquidated,
 *    not full debt." and "I should ask for the liquidation amount which is current LTV down to borrowable LTV." NOT
 *    BUILT. Target D − B·C at the call's pre-recall state. A recall leaves C in place, so landing at B needs
 *    D − B·C = D(L − B)/L; a sale needs D(L − B)/(L(1 − B)) because it sells collateral as it repays. `pre_fee_no_dmin`:
 *    the target adds no fee and has no dMin floor; OQ-18 (a) and (b) are open, so this is a labelled modelling choice,
 *    not a ruling (it matches master's sale target, which ignores fees, :2700-2702). The cure test reads L′ before the
 *    fees (:1623), so a delivered target lands at B·C/(C − fees): about B on a large position, above M on a small one.
 *  - to_cure: the spec §8.2 counterfactual lower bound (`recall_to_cure`), NOT BUILT: the least recall that lands the
 *    position at M after the recall-only lane's fees (`cure_after_fees`), in CDT before the Transmuter fee. Spec §8.2
 *    sizes recall_to_cure to R_cure; this target is larger, so it is not the smallest ask that cures at the call (a
 *    recorded deviation: data/MANIFEST.json shared_schema_gaps); on master the delivered E falls short of it by the
 *    Transmuter fee and the cure lands just above M.
 */
export const ASK_SIZING = Object.freeze({
  full_debt: Object.freeze({ policy: 'baseline', rule: 'full_debt', status: 'master_32056e97_today',
    label: 'up to the whole debt (master 32056e97 today)',
    source: 'Step 1.5 runs with repayTarget = the whole debt (LiquidationEngine.sol:1314-1320) and asks each venue min(retrievable, D − repaid) (:1451-1454); Step 2 narrows the target to L → B only after the recall (:1748-1761, :2700-2737)' }),
  to_B: Object.freeze({ policy: 'recall_to_B', rule: 'pre_fee_no_dmin', status: 'owner_direction_2026-10-05_not_built',
    label: 'down to B, D − B·C (the owner\'s direction of 2026-10-05, OQ-18; not built)',
    source: 'spec OQ-18 and §8.2 "Recall sizing"; src/membrane/engine.ts recallToBTarget = max(0, D − B·C) at the pre-recall state; pre-fee, no dMin floor (OQ-18 (a), (b) open)' }),
  to_cure: Object.freeze({ policy: 'recall_to_cure', rule: 'cure_after_fees', status: 'counterfactual_lower_bound_not_built',
    label: 'to the cure: land at M after the cure lane\'s fees (recall_to_cure, a counterfactual lower bound; not built)',
    source: 'spec §8.2 "Recall sizing" (which sizes recall_to_cure to R_cure; this target, sized after the cure-lane fees and before the Transmuter fee, is a recorded deviation: data/MANIFEST.json shared_schema_gaps); src/membrane/engine.ts recallToCureSize (RECALL_TO_CURE_SIZING cure_after_fees)' }),
});

/**
 * Window classes (spec §3.1; params.ts WINDOW_PRESETS). `defaultM` is the class's headline line point of the dataset grid
 * (spec MQ-5): no-delay 0.96 (the cap; 0.88 is the other point), owner-path delayed 0.90 (0.86 the other), autonomous
 * 0.40 (MAX_STARTING_LTV, the onboarding temp_ltv).
 */
export const WINDOW_CLASSES = Object.freeze({
  no_delay: { w: PARAMS.W_NO_DELAY, instant: true, defaultM: 0.96, otherM: [0.88],
    source: 'cap > 90% stamps max_threshold_to_delay = 0 (DeployFullSystem.s.sol:1127; Collateral.sol:424-432); a zero window rides instant mode (LiquidationEngine.sol:1572)' },
  delayed_w04: { w: PARAMS.W_OWNER_DELAYED, instant: false, defaultM: 0.9, otherM: [0.86],
    source: 'owner-path delayed listing, LAUNCH_THRESHOLD_TO_DELAY = 4e16 (DeployFullSystem.s.sol:254); T = M(1 + w) (LiquidationEngine._immediateThreshold :2554-2557)' },
  delayed_w95: { w: PARAMS.W_AUTONOMOUS, instant: false, defaultM: 0.4, otherM: [],
    source: 'autonomous maybeOnboard stamps max_threshold_to_delay = 95e16 (Collateral.sol:348); M = MAX_STARTING_LTV 0.40 in the 90-day onboarding window (Constants.sol:189)' },
  delayed_optin_instant: { w: PARAMS.W_OWNER_DELAYED, instant: true, defaultM: 0.9, otherM: [0.86],
    source: 'delayed-class owner opt-in setInstantLiquidationMode (LiquidationEngine.sol:890-901); instant mode reads _instantMode[key] (:1572)' },
});

/** Incumbent rule constants (src/incumbents/aaveV3.ts, morphoBlue.ts). */
export const INCUMBENT_PARAMS = Object.freeze({
  /** Aave v3.3+ `DEFAULT_LIQUIDATION_CLOSE_FACTOR = 0.5e4` (aave-v3-origin@8305565ae3 LiquidationLogic.sol:43). */
  AAVE_DEFAULT_CLOSE_FACTOR: 0.5,
  /** `CLOSE_FACTOR_HF_THRESHOLD = 0.95e18` (LiquidationLogic.sol:49). */
  AAVE_CLOSE_FACTOR_HF_THRESHOLD: 0.95,
  /** `MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD = 2000e8` (LiquidationLogic.sol:56) and `MIN_LEFTOVER_BASE` = half (:64). */
  AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD: 2000,
  AAVE_MIN_LEFTOVER_BASE_USD: 1000,
  AAVE_FLOAT_REL_TOL: 1e-12,
  /** Morpho Blue `LIQUIDATION_CURSOR = 0.3e18`, `MAX_LIQUIDATION_INCENTIVE_FACTOR = 1.15e18` (morpho-blue@8e26ca6a8d ConstantsLib.sol:11,14). */
  MORPHO_LIQUIDATION_CURSOR: 0.3,
  MORPHO_MAX_LIF: 1.15,
  SECONDS_PER_YEAR: 365 * 86_400,
});

/**
 * Defaults for every input the caller leaves out, with where each comes from. `estimate` lists the ones it used in
 * `output.defaultsUsed`.
 */
export const DEFAULTS = Object.freeze({
  windowClass: { value: 'no_delay', source: 'spec §3.1: USD collateral is listed no-delay at the 96% cap on master launch' },
  returnLeg: { value: 'master', source: 'spec §3.3: master 32056e97 is the dataset baseline' },
  askSizing: { value: 'full_debt', source: 'master 32056e97 today: Step 1.5 asks up to the whole debt (LiquidationEngine.sol:1314-1320, :1451-1454); to_B (owner direction 2026-10-05, OQ-18) and to_cure (spec §8.2) are not built' },
  deployedUsd: { value: 'D', source: 'spec §11 step 3: the counterpart deploys its whole debt (P = D)' },
  dv: { value: '2.5% of P USDC idle + 2.5% of P CDT buffer', source: 'DeploymentVaultBase.sol:254-255 (bufferBps 500, half pre-converted); curatorVault.ts buildSyntheticCuratorVault (b0)' },
  cvUsdcIdleUsd: { value: 0, source: 'spec §6.1 synthetic vault, variant b0 (bufferTargetWad 0)' },
  venue: { value: 'unlimited liquidity', source: 'no venue input: the external venue never binds (state this when quoting)' },
  shareOfVenue: { value: 1, source: 'one position; no other claimant on the venue' },
  probeExcessUsd: { value: 0, source: 'a correct probe (ERC-4626 maxWithdraw over MetaMorpho is executable); Aave B1 adds USDC.balanceOf(aToken) − virtualUnderlyingBalance' },
  transmuter: { value: 'TM-unbound', source: 'spec §6.1: caps never bind; master fee = usage_fee 1% at u = 0' },
  saleDiscountPct: { value: 0.5, source: 'src/replay/e3.ts E3_SALE_DISCOUNT_PROXY (constant 50 bps sell-wall discount, bound_best)' },
  kFirstS: { value: 12, source: 'spec §4.1 grid: k_first = 1 block (params.ts ONE_BLOCK_S)' },
  kExpS: { value: 12, source: 'spec §4.1 grid: k_exp = 1 block' },
  tickS: { value: 12, source: 'one block per tick (params.ts ONE_BLOCK_S)' },
  morphoLltv: { value: 0.915, source: 'E4 PT-reUSD-10DEC2026/USDC market LLTV (data/chain/e4/morpho_markets.jsonl)' },
  aaveLt: { value: 0.92, source: 'Aave Core e-mode 2 "sUSDe Stablecoins" lt_bps 9200 (data/chain/e3/emodes_start.jsonl)' },
  aaveBonus: { value: 1.04, source: 'Aave Core e-mode 2 bonus_bps 10400 (data/chain/e3/emodes_start.jsonl)' },
  aaveProtocolFee: { value: 0.1, source: 'sUSDe liquidation_protocol_fee_bps 1000 (data/chain/e1/aave_params.jsonl)' },
  aaveCallsPerTick: { value: 1, source: 'modeling choice: one liquidation call per tick while HF < 1 (aaveV3.ts AaveRuleConfig.maxCallsPerTick)' },
  borrowAprPct: { value: 0, source: 'no interest inside the event (state this when quoting)' },
});

// =====================================================================================================================
// Small helpers
// =====================================================================================================================

/** @param {number} x @param {number} [unit] */
function subUnitZero(x, unit = PARAMS.USDC_UNIT_USD) { return x >= unit ? x : 0; }

/** @param {number} x @param {number} lo @param {number} hi */
function clamp(x, lo, hi) {
  if (!(x > lo)) return lo;
  return x > hi ? hi : x;
}

/**
 * Value of a step series at t: the last point with t_i ≤ t; before the first point, `before`.
 * @param {{t:number, v:number}[]} pts sorted by t
 * @param {number} t @param {number} before
 */
function stepAt(pts, t, before) {
  if (pts.length === 0 || t < pts[0].t) return before;
  let lo = 0;
  let hi = pts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (pts[mid].t <= t) lo = mid; else hi = mid - 1;
  }
  return pts[lo].v;
}

/**
 * The smallest f(item) over a list, by a loop (Math.min(...list) overflows the call stack above ~120k items).
 * @template T @param {T[]} list @param {(x: T) => number} f
 */
function minOf(list, f) {
  let m = Infinity;
  for (const x of list) { const v = f(x); if (v < m) m = v; }
  return m;
}

/**
 * Breaches on a flat-debt path before the first keeper call, with how each ended (the keeper cursor rule of
 * episode.ts / stepCursor below): 'call' (a tick at or after t_breach + k_first still has L > M: the first call is sent
 * there and the walk stops, since the call changes the state), 'wick' (a tick at or after t_breach + k_first has L ≤ M:
 * the breach clears with no call), 'clock_end' (the run has no tick at or after t_breach + k_first).
 * @param {{ts:number, collateralPx:number}[]} ticks @param {number} D @param {number} C @param {number} M @param {number} kFirstS
 */
function breachWalk(ticks, D, C, M, kFirstS) {
  const spans = [];
  let open = null;
  for (const tk of ticks) {
    const L = D / (C * tk.collateralPx);
    if (L > M) {
      if (open === null) open = { tBreach: tk.ts, ltvAtBreach: L };
      if (tk.ts >= open.tBreach + kFirstS) { spans.push({ ...open, kind: 'call', tEnd: tk.ts, ltvAtEnd: L }); return spans; }
    } else if (open !== null && tk.ts >= open.tBreach + kFirstS) {
      spans.push({ ...open, kind: 'wick', tEnd: tk.ts, ltvAtEnd: L });
      open = null;
    }
  }
  if (open !== null) {
    const last = ticks[ticks.length - 1];
    spans.push({ ...open, kind: 'clock_end', tEnd: last.ts, ltvAtEnd: D / (C * last.collateralPx) });
  }
  return spans;
}

/**
 * The monotone lock band with E = 0: the smallest L at which the keeper ramp plus liqFee per repaid dollar reach the
 * monotone bound 1/L − 1 (spec §3.2), with the ramp min((L − ref)/L, rampCap) (LiquidationEngine.sol:1821-1830, cap
 * FEE_RAMP_CAP :440). The haircut rises with L, so the band is the root of the regime it falls in: at or below ref the
 * ramp is 0 and the root is 1/(1 + liqFee); between ref and ref/(1 − cap) it is (1 + ref)/(2 + liqFee); once the cap
 * binds it is 1/(1 + cap + liqFee). It ignores the stipend and the sale discount, which each lower the band.
 * @param {number} ref M (instant mode) or T (delayed) @param {number} liqFee @param {number} rampCap
 */
export function lockBandLtv(ref, liqFee, rampCap) {
  const flat = 1 / (1 + liqFee);
  if (flat <= ref) return flat;
  const uncapped = (1 + ref) / (2 + liqFee);
  const capFrom = rampCap < 1 ? ref / (1 - rampCap) : Infinity;
  if (uncapped <= capFrom) return uncapped;
  return 1 / (1 + rampCap + liqFee);
}

/** @param {number} x */
export function fmtUsd(x) {
  if (x === null || x === undefined || Number.isNaN(x)) return 'n/a';
  if (x === Infinity) return 'unlimited';
  // A float residue below half a cent (for example seized − repaid = −1e-16) prints as $0.00, never −$0.00.
  const s = x < 0 && x <= -0.005 ? '−' : '';
  const a = Math.abs(x);
  if (a >= 1e6) return `${s}$${(a / 1e6).toFixed(2)}M`;
  if (a >= 1e4) return `${s}$${Math.round(a).toLocaleString('en-US')}`;
  if (a >= 100) return `${s}$${a.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
  return `${s}$${a.toFixed(2)}`;
}

/** @param {number} x fraction @param {number} [dp] */
export function fmtPct(x, dp = 2) {
  if (x === null || x === undefined || Number.isNaN(x)) return 'n/a';
  return `${(x * 100).toFixed(dp)}%`;
}

/** @param {number} x */
function fmtLtv(x) {
  if (x === null || x === undefined || Number.isNaN(x)) return 'n/a';
  if (x === Infinity) return '∞';
  return x.toFixed(4);
}

// =====================================================================================================================
// Config (params.ts makeConfig, baseline policy)
// =====================================================================================================================

/**
 * @typedef {Object} Cfg
 * @property {string} windowClass @property {number} M @property {number} gap @property {number} w @property {number} delayS
 * @property {number} liqFee @property {number} rampCap @property {number} stipendUsd @property {number} liqDebtMinimum
 * @property {number} chunkGasMult @property {'master'|'carry'} returnLeg @property {number} kFirstS @property {number} kExpS
 * @property {number} banS @property {'full_debt'|'to_B'|'to_cure'} askSizing  the Step 1.5 ask (ASK_SIZING)
 */

/** @param {Cfg} cfg */
function validateCfg(cfg) {
  const bad = (m) => { throw new Error(`estimator config: ${m}`); };
  if (!(cfg.M > 0 && cfg.M < 1)) bad(`M must be in (0,1), got ${cfg.M}`);
  if (!(cfg.gap >= 0 && cfg.gap < cfg.M)) bad(`gap must be in [0, M), got ${cfg.gap}`);
  if (!(cfg.w >= 0) || !Number.isFinite(cfg.w)) bad(`w must be finite and >= 0, got ${cfg.w}`);
  if (!(cfg.chunkGasMult >= 0) || !Number.isFinite(cfg.chunkGasMult)) bad(`chunkGasMult must be finite and >= 0, got ${cfg.chunkGasMult}`);
  if (!Number.isFinite(cfg.stipendUsd) || !Number.isFinite(cfg.liqDebtMinimum) || !Number.isFinite(cfg.delayS)) bad('stipendUsd, liqDebtMinimum and delayS must be finite');
  if (cfg.windowClass === 'no_delay' && cfg.w !== 0) bad('no_delay requires w = 0');
  if (!(cfg.liqFee >= 0 && cfg.liqFee <= PARAMS.LIQ_FEE_CAP)) bad(`liqFee must be in [0, ${PARAMS.LIQ_FEE_CAP}]`);
  if (!(cfg.rampCap >= 0 && cfg.rampCap <= 1)) bad('rampCap must be in [0,1]');
  if (!(cfg.stipendUsd >= 0)) bad('stipendUsd must be >= 0');
  if (!(cfg.liqDebtMinimum >= 0)) bad('liqDebtMinimum must be >= 0');
  if (!(cfg.delayS > 0)) bad('delayS must be > 0');
  if (!(cfg.kFirstS >= 0 && Number.isFinite(cfg.kFirstS)) || !(cfg.kExpS >= 0 && Number.isFinite(cfg.kExpS))) bad('keeper latencies must be finite and >= 0');
  if (cfg.returnLeg !== 'master' && cfg.returnLeg !== 'carry') bad(`returnLeg must be master | carry, got ${cfg.returnLeg}`);
  if (!Object.prototype.hasOwnProperty.call(ASK_SIZING, cfg.askSizing)) bad(`askSizing must be full_debt | to_B | to_cure, got ${cfg.askSizing}`);
}

/** @param {Cfg} cfg */
function isInstantMode(cfg) { return cfg.w === 0 || cfg.windowClass === 'delayed_optin_instant'; }
/** @param {Cfg} cfg */
function immediateThreshold(cfg) { return isInstantMode(cfg) ? cfg.M : cfg.M * (1 + cfg.w); }
/** @param {Cfg} cfg */
function effectiveDebtMinimum(cfg) { return Math.max(cfg.liqDebtMinimum, cfg.chunkGasMult * cfg.stipendUsd); }

// =====================================================================================================================
// Engine math (engine.ts)
// =====================================================================================================================

/**
 * `_getRepayQuantities` (LiquidationEngine.sol:2663-2737) at CDT = $1: D·(L − B)/(L·(1 − B)) for L < 1 (clamped to D),
 * D for L ≥ 1; then the dMin rule (below dMin repay dMin if D − dMin ≥ dMin, else all of D).
 * @param {number} D @param {number} L @param {number} B @param {number} dMin
 */
export function repayQuantities(D, L, B, dMin) {
  if (!(D > 0)) return 0;
  if (L >= 1) return D;
  const gap = L > B ? L - B : 0;
  let frac = L > 0 ? gap / L : 0;
  frac = frac / (B < 1 ? 1 - B : 1);
  if (frac > 1) frac = 1;
  let rv = frac * D;
  if (dMin !== 0 && rv < dMin) {
    if (D < dMin) rv = D;
    else if (D - dMin >= dMin) rv = dMin;
    else rv = D;
  }
  return rv > D ? D : rv;
}

/** R_liq(D, C) with the dMin rule (spec §4.3). */
export function rLiq(D, C, B, dMin) { return repayQuantities(D, C > 0 ? D / C : Infinity, B, dMin); }
/** R_cure = max(0, D − M·C) (LiquidationEngine.sol:1623). */
export function rCure(D, C, M) { return Math.max(0, D - M * C); }
/** Keeper ramp min((L − ref)/L, cap), 0 at or below ref (LiquidationEngine.sol:1821-1830). */
export function rampRate(L, ref, cap) {
  if (!(L > ref)) return 0;
  if (!Number.isFinite(L)) return cap;
  return Math.min((L - ref) / L, cap);
}

/**
 * Step 9 fees (LiquidationEngine._step9_feeTransfer :1781-1955) for one collateral asset.
 * @param {number} repayTarget @param {number} C @param {number} L @param {number} ref @param {Cfg} cfg
 * @param {number} units @param {number} px
 */
export function computeFees(repayTarget, C, L, ref, cfg, units, px) {
  const base = Math.min(repayTarget, C);
  const rr = rampRate(L, ref, cfg.rampCap);
  let callerRate = rr;
  if (cfg.stipendUsd !== 0 && base !== 0) callerRate += cfg.stipendUsd / base;
  let protocolRate = cfg.liqFee;
  let capHit = false;
  if ((callerRate + protocolRate) * base > C && base > 0) {
    callerRate = Math.min(PARAMS.FEE_CAP_CALLER_RATE, C / base);
    protocolRate = 0;
    capHit = true;
  }
  const holdingUsd = units * px;
  let callerUsd = callerRate * base;
  let protoUsd = protocolRate * base;
  if (callerUsd >= holdingUsd) callerUsd = 0;
  if (protoUsd >= holdingUsd) protoUsd = 0;
  let totalUsd = callerUsd + protoUsd;
  if (totalUsd > holdingUsd) totalUsd = holdingUsd;
  let rampUsd;
  let stipUsd;
  if (callerUsd === 0) { rampUsd = 0; stipUsd = 0; }
  else if (!capHit) { rampUsd = rr * base; stipUsd = callerUsd - rampUsd; }
  else { stipUsd = Math.min(cfg.stipendUsd, callerUsd); rampUsd = callerUsd - stipUsd; }
  return { baseUsd: base, rampLtv: L, rampRef: ref, rampRate: rr, keeperRampUsd: rampUsd, stipendUsd: stipUsd,
    protocolUsd: protoUsd, feeCapHit: capHit, transmuterUsd: 0, totalUsd, units: px > 0 ? totalUsd / px : 0 };
}

/**
 * askSizing 'to_B' (owner direction 2026-10-05, OQ-18; not built): the Step 1.5 target T_B = max(0, D − B·C) at the
 * pre-recall state, pre-fee and with no dMin floor (engine.ts recallToBTarget, RECALL_TO_B_SIZING pre_fee_no_dmin).
 * @param {number} D @param {number} C @param {number} B
 */
export function recallToBTarget(D, C, B) { return Math.max(0, D - B * C); }

/**
 * askSizing 'to_cure' (spec §8.2 recall_to_cure; not built): E* with (D − E*)/(C − fee(E*)) = M on the recall-only lane,
 * fee(E) = (ramp at the pre-recall L from M + liqFee)·min(R_liq, E) + stipend; at least R_cure, at most D
 * (engine.ts recallToCureSize, RECALL_TO_CURE_SIZING cure_after_fees; same float order).
 * @param {number} D @param {number} C @param {number} M @param {number} B @param {Cfg} cfg
 */
export function recallToCureSize(D, C, M, B, cfg) {
  const L = C > 0 ? D / C : Infinity;
  const phi = rampRate(L, M, cfg.rampCap) + cfg.liqFee;
  const s = cfg.stipendUsd;
  const tgt = rLiq(D, C, B, effectiveDebtMinimum(cfg));
  let e = (D - M * C + M * s) / (1 - M * phi);
  if (e > tgt) e = D - M * C + M * (phi * tgt + s);
  return Math.min(D, Math.max(rCure(D, C, M), e));
}

// =====================================================================================================================
// Transmuter (transmuter.ts)
// =====================================================================================================================

/**
 * @param {'TM-unbound'|'TM-launch-1'|'TM-launch-10'|Object} spec @param {number} sigma
 */
function makeTransmuter(spec, sigma) {
  const usage = PARAMS.TM_USAGE_FEE_DEPLOY;
  if (spec === 'TM-unbound') {
    return { scenario: spec, usageFee: usage, lpDeposited: Infinity, lpSwappedIn: 0, cdtInventory: Infinity, seniorRefillEscrow: 0, recallFeesTaken: 0 };
  }
  if (spec === 'TM-launch-1' || spec === 'TM-launch-10') {
    if (!(sigma > 0)) throw new Error(`estimator: ${spec} needs P > 0`);
    const k = spec === 'TM-launch-1' ? 1 : 10;
    return { scenario: spec, usageFee: usage, lpDeposited: k * sigma, lpSwappedIn: 0, cdtInventory: k * sigma, seniorRefillEscrow: 0, recallFeesTaken: 0 };
  }
  if (spec !== null && typeof spec === 'object') {
    const num = (v, d) => (v === undefined ? d : v);
    return { scenario: 'custom', usageFee: num(spec.usageFee, usage), lpDeposited: num(spec.lpDepositedUsd, Infinity),
      lpSwappedIn: num(spec.lpSwappedInUsd, 0), cdtInventory: num(spec.cdtInventoryUsd, Infinity),
      seniorRefillEscrow: num(spec.seniorRefillEscrowUsd, 0), recallFeesTaken: 0 };
  }
  throw new Error(`estimator: unknown transmuter ${String(spec)}`);
}

function tmUtilization(tm) {
  if (!(tm.lpDeposited > 0) || !Number.isFinite(tm.lpDeposited)) return 0;
  return Math.min(1, Math.max(0, tm.lpSwappedIn / tm.lpDeposited));
}
/** usage_fee + (MAX_USAGE_FEE − usage_fee)·u² (Transmuter.sol:2394-2405). */
function publicFeeRate(tm) {
  if (PARAMS.MAX_USAGE_FEE <= tm.usageFee) return tm.usageFee;
  const u = tmUtilization(tm);
  return tm.usageFee + (PARAMS.MAX_USAGE_FEE - tm.usageFee) * u * u;
}
function probeLpRoom(tm) {
  if (tm.lpDeposited === Infinity) return Infinity;
  return tm.lpDeposited > tm.lpSwappedIn ? tm.lpDeposited - tm.lpSwappedIn : 0;
}
function executionLpRoom(tm) {
  if (!(tm.lpDeposited > 0)) return Infinity;
  return probeLpRoom(tm);
}
function instantCdt(tm) { return Math.max(0, tm.cdtInventory - tm.seniorRefillEscrow); }
function applyTmDelta(tm, d) {
  tm.lpSwappedIn += d.lpSwappedIn;
  if (tm.cdtInventory !== Infinity) tm.cdtInventory += d.cdtInventory;
  tm.recallFeesTaken += d.recallFeesTaken;
}
function undoTmDelta(tm, d) {
  tm.lpSwappedIn -= d.lpSwappedIn;
  if (tm.cdtInventory !== Infinity) tm.cdtInventory -= d.cdtInventory;
  tm.recallFeesTaken -= d.recallFeesTaken;
}
const ZERO_DELTA = Object.freeze({ lpSwappedIn: 0, cdtInventory: 0, recallFeesTaken: 0 });

/** Convert gathered USDC for a recall (master: public fee + LP floor + inventory; carry: fee-free, inventory only). */
function convertForRecall(tm, leg, gathered) {
  if (!(gathered > 0)) return { ok: false, received: 0, fee: 0, failure: null, delta: ZERO_DELTA };
  if (leg === 'master') {
    const fee = gathered * publicFeeRate(tm);
    const effective = gathered - fee;
    if (effective > executionLpRoom(tm)) return { ok: false, received: 0, fee: 0, failure: 'ExceedsUsdcLpFloor', delta: ZERO_DELTA };
    const received = effective;
    if (instantCdt(tm) < received) return { ok: false, received: 0, fee: 0, failure: 'InsufficientPairedBalance', delta: ZERO_DELTA };
    const delta = { lpSwappedIn: effective, cdtInventory: -received, recallFeesTaken: fee };
    applyTmDelta(tm, delta);
    return { ok: true, received, fee, failure: null, delta };
  }
  const received = gathered;
  if (instantCdt(tm) < received) return { ok: false, received: 0, fee: 0, failure: 'InsufficientPairedBalance', delta: ZERO_DELTA };
  const delta = { lpSwappedIn: 0, cdtInventory: -received, recallFeesTaken: 0 };
  applyTmDelta(tm, delta);
  return { ok: true, received, fee: 0, failure: null, delta };
}

// =====================================================================================================================
// CuratorVault with one DeploymentVault queue entry (curatorVault.ts, baseline policy, one owner)
// =====================================================================================================================

const ZERO_PULL = Object.freeze({ delivered: 0, fromBuffer: 0, converted: 0, transmuterFee: 0, strandedCdt: 0, reverted: false });

/**
 * The recall venue: CuratorVault (USDC) → one DeploymentVault → the external venue (spec §4.2, §6.1).
 * `exec(block, cumulativeRequest, ctx)` and `probeFn(block, ctx)` are the venue's execution and probe views.
 */
class Vault {
  constructor(o) {
    this.id = o.id;
    this.returnLeg = o.returnLeg;
    this.transmuter = o.transmuter;
    this.exec = o.exec;
    this.probeFn = o.probeFn;
    this.state = {
      owners: new Map([[o.owner, { shares: o.principalUsd, principal: o.principalUsd }]]),
      totalSupply: o.principalUsd,
      cvIdle: o.cvUsdcIdle,
      cvCdtBuffer: o.cvCdtBuffer,
      entries: [{ id: o.entryId, kind: 'dv', usdcIdle: o.dvUsdcIdle, cdtBuffer: o.dvCdtBuffer, positionUsd: o.externalUsd,
        takenBlock: -1, takenInBlockUsd: 0, takenTotalUsd: 0, strandedTotalUsd: 0 }],
      strandedTotalUsd: 0, transmuterFeeTotalUsd: 0, deliveredTotalUsd: 0,
    };
    this.journal = [];
    this.lastProbe = null;
    this.lastPull = null;
  }

  snapshot(owner) {
    const s = this.state;
    const a = s.owners.get(owner);
    return { owner, acct: a ? { shares: a.shares, principal: a.principal } : null, totalSupply: s.totalSupply, cvIdle: s.cvIdle,
      cvCdtBuffer: s.cvCdtBuffer, entries: s.entries.map((e) => ({ ...e })), strandedTotalUsd: s.strandedTotalUsd,
      transmuterFeeTotalUsd: s.transmuterFeeTotalUsd, deliveredTotalUsd: s.deliveredTotalUsd };
  }

  restore(b) {
    const s = this.state;
    const a = s.owners.get(b.owner);
    if (a && b.acct) { a.shares = b.acct.shares; a.principal = b.acct.principal; }
    s.totalSupply = b.totalSupply;
    s.cvIdle = b.cvIdle;
    s.cvCdtBuffer = b.cvCdtBuffer;
    s.entries = b.entries.map((e) => ({ ...e }));
    s.strandedTotalUsd = b.strandedTotalUsd;
    s.transmuterFeeTotalUsd = b.transmuterFeeTotalUsd;
    s.deliveredTotalUsd = b.deliveredTotalUsd;
  }

  totalAssets() {
    const s = this.state;
    let sum = s.cvIdle + s.cvCdtBuffer;
    for (const e of s.entries) sum += e.usdcIdle + e.cdtBuffer + e.positionUsd;
    return sum;
  }

  claimOf(owner) {
    const a = this.state.owners.get(owner);
    if (!a) return 0;
    const sup = this.state.totalSupply;
    return sup > 0 ? (a.shares * this.totalAssets()) / sup : 0;
  }

  ctxOf(e, block) {
    return { entryId: e.id, takenInBlockUsd: e.takenBlock === block ? e.takenInBlockUsd : 0, takenTotalUsd: e.takenTotalUsd, positionUsd: e.positionUsd };
  }

  execVenueLiquid(e, block) {
    if (!(e.positionUsd > 0)) return 0;
    const ctx = this.ctxOf(e, block);
    const cum = this.exec(block, ctx.takenInBlockUsd + e.positionUsd, ctx);
    return clamp(cum - ctx.takenInBlockUsd, 0, e.positionUsd);
  }

  probeVenueLiquid(e, block) {
    if (this.probeFn === null) return this.execVenueLiquid(e, block);
    const ctx = this.ctxOf(e, block);
    return clamp(this.probeFn(block, ctx) - ctx.takenInBlockUsd, 0, e.positionUsd);
  }

  /** DV.maxWithdraw = min(claim, idle + CDT buffer + venueLiquidSafe) (DeploymentVaultBase.sol:452-457). */
  maxWithdraw(e, block) {
    const venueLiquid = this.probeVenueLiquid(e, block);
    if (e.kind === 'direct') return Math.min(e.positionUsd, venueLiquid);
    const claim = e.usdcIdle + e.cdtBuffer + e.positionUsd;
    const liquid = e.usdcIdle + e.cdtBuffer + venueLiquid;
    return Math.min(claim, liquid);
  }

  /** retrievableCdt(owner) (CuratorVault.sol:1398-1404 → _liquidCdtBounded :1525-1556; carry :1642-1650). */
  probe(block, owner) {
    const s = this.state;
    const acct = s.owners.get(owner);
    const principal = acct ? acct.principal : 0;
    this.lastProbe = null;
    if (!(principal > 0)) return 0;
    let depositLiquid = s.cvIdle;
    const parts = [];
    for (const e of s.entries) {
      const mw = this.maxWithdraw(e, block);
      parts.push({ id: e.id, maxWithdraw: mw, usdcIdle: e.usdcIdle, cdtBuffer: e.cdtBuffer, venueLiquidProbe: this.probeVenueLiquid(e, block),
        venueLiquidExec: this.execVenueLiquid(e, block) });
      depositLiquid += mw;
    }
    const tm = this.transmuter;
    const room = probeLpRoom(tm);
    const haircut = PARAMS.PROBE_HAIRCUT;
    const convertible = Math.min(depositLiquid, room);
    const net = Math.min(convertible * (1 - haircut), instantCdt(tm));
    let liquid = s.cvCdtBuffer + net;
    // carry deducts the vault's fee liabilities here (carry CuratorVault.sol:1642-1650); a synthetic rule vault owes none
    // (curatorVault.ts SYNTHETIC_CARRY_FEE_LIABILITIES_USD = 0), so the deduction is 0.
    if (this.returnLeg === 'carry') liquid = Math.max(0, liquid - 0);
    const out = Math.min(principal, liquid);
    this.lastProbe = { principal, cvIdle: s.cvIdle, cvCdtBuffer: s.cvCdtBuffer, depositLiquid, room, haircut, net, liquid, value: out, entries: parts };
    return out;
  }

  /** repayUserDebt(owner, ask) (CuratorVault.sol:1568-1700). */
  pull(block, owner, ask) {
    const before = this.snapshot(owner);
    const tmBefore = tmCounters(this.transmuter);
    const s = this.state;
    const acct = s.owners.get(owner);
    const detail = { ask, claimUsd: 0, target: 0, fromBuffer: 0, gathered: 0, cvIdleUsed: 0, dvIdleUsed: 0, venueRequested: 0,
      venuePaid: 0, venueOverAskReverted: false, stranded: 0, converted: 0, fee: 0, delivered: 0, conversionFailure: null };
    this.lastPull = detail;
    if (!acct || !(ask > 0)) return { ...ZERO_PULL };
    const taPre = this.totalAssets();
    const supply = s.totalSupply;
    const sharesBefore = acct.shares;
    const claim = supply > 0 ? (sharesBefore * taPre) / supply : 0;
    const target = Math.min(ask, claim);
    detail.claimUsd = claim;
    detail.target = target;
    if (!(target > 0) || !(taPre > 0)) return { ...ZERO_PULL };
    const fromBuffer = Math.min(target, s.cvCdtBuffer);
    detail.fromBuffer = fromBuffer;
    let valueSpent = fromBuffer;
    const stillNeeded = subUnitZero(target - fromBuffer);
    let cdtFromConversion = 0;
    let fee = 0;
    let converted = 0;
    let stranded = 0;
    let tmDelta = null;
    if (stillNeeded > 0) {
      const cvIdle0 = s.cvIdle;
      if (s.cvIdle < stillNeeded) stranded = this.drainQueue(block, stillNeeded - s.cvIdle, detail);
      detail.cvIdleUsed = Math.min(stillNeeded, cvIdle0);
      const gathered = subUnitZero(Math.min(stillNeeded, s.cvIdle));
      detail.gathered = gathered;
      if (gathered > 0) {
        const res = convertForRecall(this.transmuter, this.returnLeg, gathered);
        if (res.ok) {
          s.cvIdle -= gathered;
          cdtFromConversion = res.received;
          valueSpent += gathered;
          fee = res.fee;
          converted = gathered;
          tmDelta = res.delta;
        } else if (this.returnLeg === 'master') {
          detail.conversionFailure = res.failure;
        } else {
          this.restore(before);
          detail.conversionFailure = res.failure;
          return { ...ZERO_PULL, reverted: true };
        }
      }
    }
    detail.stranded = stranded;
    detail.converted = converted;
    detail.fee = fee;
    const sent = fromBuffer + cdtFromConversion;
    detail.delivered = sent;
    if (!(sent > 0)) {
      this.journal.push({ before, tmDelta, tmBefore, tmAfter: tmDelta ? tmCounters(this.transmuter) : null });
      s.strandedTotalUsd += stranded;
      return { ...ZERO_PULL, strandedCdt: stranded };
    }
    s.cvCdtBuffer -= fromBuffer;
    let burn = taPre > 0 ? (valueSpent * supply) / taPre : sharesBefore;
    if (burn > sharesBefore) burn = sharesBefore;
    const principalBefore = acct.principal;
    if (burn >= sharesBefore) acct.principal = 0;
    else acct.principal = Math.max(0, principalBefore - (principalBefore * burn) / sharesBefore);
    acct.shares = sharesBefore - burn;
    s.totalSupply = supply - burn;
    s.strandedTotalUsd += stranded;
    s.transmuterFeeTotalUsd += fee;
    s.deliveredTotalUsd += sent;
    this.journal.push({ before, tmDelta, tmBefore, tmAfter: tmDelta ? tmCounters(this.transmuter) : null });
    return { delivered: sent, fromBuffer, converted, transmuterFee: fee, strandedCdt: stranded, reverted: false };
  }

  rollback() {
    const tm = this.transmuter;
    for (let i = this.journal.length - 1; i >= 0; i--) {
      const j = this.journal[i];
      this.restore(j.before);
      if (j.tmDelta === null) continue;
      const now = tmCounters(tm);
      if (j.tmAfter !== null && now.lpSwappedIn === j.tmAfter.lpSwappedIn && now.cdtInventory === j.tmAfter.cdtInventory
        && now.recallFeesTaken === j.tmAfter.recallFeesTaken) {
        tm.lpSwappedIn = j.tmBefore.lpSwappedIn;
        tm.cdtInventory = j.tmBefore.cdtInventory;
        tm.recallFeesTaken = j.tmBefore.recallFeesTaken;
      } else {
        undoTmDelta(tm, j.tmDelta);
      }
    }
    this.journal = [];
  }

  commit() { this.journal = []; }

  /** _drainQueueInto(need): DV pays idle, then its venue, then its CDT buffer (stranded, B7) (DeploymentVaultBase._payout :729-756). */
  drainQueue(block, need, detail) {
    const s = this.state;
    let stranded = 0;
    for (const e of s.entries) {
      if (!(need > 0)) break;
      const maxW = this.maxWithdraw(e, block);
      const amt = subUnitZero(Math.min(need, maxW));
      if (!(amt > 0)) continue;
      let usdc = 0;
      let rem = amt;
      if (e.kind === 'dv') {
        const fromIdle = Math.min(rem, e.usdcIdle);
        e.usdcIdle -= fromIdle;
        usdc += fromIdle;
        rem -= fromIdle;
        detail.dvIdleUsed += fromIdle;
      }
      rem = subUnitZero(rem);
      if (rem > 0) {
        const got = this.externalPay(e, block, rem, detail);
        usdc += got;
        rem = subUnitZero(rem - got);
      }
      if (rem > 0 && e.kind === 'dv') {
        const s7 = Math.min(rem, e.cdtBuffer);
        e.cdtBuffer -= s7;
        e.strandedTotalUsd += s7;
        stranded += s7;
      }
      s.cvIdle += usdc;
      need = usdc >= need ? 0 : subUnitZero(need - usdc);
    }
    return stranded;
  }

  /** The DV's _venueWithdraw: capped at its own venue view (the probe), then all-or-nothing (DeploymentVaultAaveV3.sol:43-50). */
  externalPay(e, block, rem, detail) {
    if (!(e.positionUsd > 0) || !(rem > 0)) return 0;
    const req = subUnitZero(Math.min(rem, e.positionUsd, this.probeVenueLiquid(e, block)));
    if (!(req > 0)) return 0;
    detail.venueRequested += req;
    const ctx = this.ctxOf(e, block);
    const cum = this.exec(block, ctx.takenInBlockUsd + req, ctx);
    let got = subUnitZero(clamp(cum - ctx.takenInBlockUsd, 0, req));
    if (got < req * (1 - 1e-12)) { if (got < req) detail.venueOverAskReverted = true; got = 0; }
    if (got > 0) {
      e.positionUsd -= got;
      if (e.takenBlock !== block) { e.takenBlock = block; e.takenInBlockUsd = 0; }
      e.takenInBlockUsd += got;
      e.takenTotalUsd += got;
      detail.venuePaid += got;
    }
    return got;
  }
}

function tmCounters(tm) { return { lpSwappedIn: tm.lpSwappedIn, cdtInventory: tm.cdtInventory, recallFeesTaken: tm.recallFeesTaken }; }

// =====================================================================================================================
// One keeper call (engine.ts liquidateCall: policies baseline, recall_to_B and recall_to_cure = askSizing)
// =====================================================================================================================

function emptyOutcome(state, tick, cfg, dry, reason, C, D) {
  const B = cfg.M - cfg.gap;
  return {
    kind: 'noop', lane: null, reverted: false, revertReason: null, noopReason: reason, dryRun: dry,
    block: tick.block, ts: tick.ts, collateralUsdPre: C, debtPre: D, ltvPre: C > 0 ? D / C : (D > 0 ? Infinity : 0),
    M: cfg.M, B, T: immediateThreshold(cfg), rCure: rCure(D, C, cfg.M), rLiq: C > 0 ? rLiq(D, C, B, effectiveDebtMinimum(cfg)) : 0,
    recallTarget: 0, recallPulled: 0, E: 0, rolledBack: 0, venues: [], ltvPostRecall: C > 0 ? D / C : 0, cureMargin: 0,
    repayTarget: null, X: 0, Xconsistent: 0, sale: null, fees: null, liqDiscountUsd: 0, badDebtUsd: 0, landingLtv: null,
    monotone: { checked: false, passed: true, pre: C > 0 ? D / C : 0, post: null }, banned: false,
    conversionRevertBan: false, strandedCdt: 0, transmuterFee: 0,
    timer: { before: state.timerStartTs, after: state.timerStartTs, amnesty: false, armed: false, cleared: false },
    collateralUnitsAfter: state.collateralUnits, debtAfter: state.debtUsd,
  };
}

/**
 * One permissionless `Cdp.liquidate` call. Mutates `state` and commits the venue only when the call succeeds and is not
 * a dry run; a reverting call rolls back every pull, ban and pointer removal.
 */
function liquidateCall(state, tick, cfg, venues, saleModel, opts) {
  const dry = opts !== undefined && opts.dryRun === true;
  const px = tick.collateralPx;
  const units0 = state.collateralUnits;
  const D = state.debtUsd;
  const C = units0 * (px > 0 ? px : 0);

  // ---- Cdp gate (Cdp.sol:2256-2352) ----
  if (state.closed) return emptyOutcome(state, tick, cfg, dry, 'closed', C, D);
  if (tick.unpriceable === true || !(px > 0) || !Number.isFinite(px)) return emptyOutcome(state, tick, cfg, dry, 'unpriceable', C, D);
  if (!(D > 0)) return emptyOutcome(state, tick, cfg, dry, 'zero_debt', C, D);
  const L = C > 0 ? D / C : Infinity;
  const insolvent = C === 0 ? D > 0 : L > cfg.M;
  if (!insolvent) return emptyOutcome(state, tick, cfg, dry, 'not_liquidatable', C, D);

  const out = emptyOutcome(state, tick, cfg, dry, 'not_liquidatable', C, D);
  out.kind = 'noop';
  out.noopReason = null;
  const M = cfg.M;
  const B = M - cfg.gap;
  const dMin = effectiveDebtMinimum(cfg);
  const instant = isInstantMode(cfg);
  const T = immediateThreshold(cfg);
  out.rLiq = rLiq(D, C, B, dMin);

  // ---- Step 1.5: venue recall (LiquidationEngine._step1_5_venueRecall :1364-1520) ----
  // full_debt (master today): p.repayTarget = td, the whole debt (:1314-1320). to_B (owner direction 2026-10-05, OQ-18;
  // not built): D − B·C at this pre-recall state. to_cure (spec §8.2; not built): land at M after the cure lane's fees.
  let recallTarget = D;
  if (cfg.askSizing === 'to_cure') recallTarget = recallToCureSize(D, C, M, B, cfg);
  else if (cfg.askSizing === 'to_B') recallTarget = recallToBTarget(D, C, B);
  out.recallTarget = recallTarget;
  const localBans = new Map();
  const pointer = [...state.deployedTo];
  const touched = [];
  let totalRepaid = 0;
  let strandedCommitted = 0;
  let tmFee = 0;
  let anyBan = false;
  let convBan = false;
  const ban = (id, rec, why) => {
    const until = tick.ts + cfg.banS;
    localBans.set(id, until);
    rec.ban = why;
    rec.bannedUntil = until;
    anyBan = true;
    const i = pointer.indexOf(id);
    if (i >= 0) {
      const last = pointer.length - 1;
      if (i !== last) pointer[i] = pointer[last];
      pointer.pop();
      rec.pointerRemoved = true;
    }
  };
  if (recallTarget > 0 && totalRepaid < recallTarget) {
    for (const id of [...state.deployedTo]) {
      const rec = { venueId: id, skip: null, probe: null, probeDetail: null, ask: 0, pull: null, pullDetail: null, applied: 0, ban: null,
        bannedUntil: null, pointerRemoved: false };
      out.venues.push(rec);
      const bannedUntil = localBans.get(id) ?? state.bans.get(id) ?? 0;
      if (bannedUntil > tick.ts) { rec.skip = 'banned'; continue; }
      const venue = venues.get(id);
      if (!venue) throw new Error(`estimator: no venue ${id}`);
      const retrievable = venue.probe(tick.block, state.owner);
      rec.probe = retrievable;
      rec.probeDetail = venue.lastProbe;
      if (retrievable === null) { ban(id, rec, 'view_revert'); continue; }
      if (!(retrievable > 0)) { rec.skip = 'zero_retrievable'; continue; }
      const outstanding = recallTarget - totalRepaid;
      const send = Math.min(retrievable, outstanding);
      if (!(send > 0)) { rec.skip = 'target_covered'; break; }
      rec.ask = send;
      const pull = venue.pull(tick.block, state.owner, send);
      touched.push(venue);
      rec.pull = pull;
      rec.pullDetail = venue.lastPull ? { ...venue.lastPull } : null;
      if (pull.reverted) { ban(id, rec, 'call_revert'); convBan = true; continue; }
      strandedCommitted += pull.strandedCdt;
      tmFee += pull.transmuterFee;
      const delta = pull.delivered;
      if (!(delta >= PARAMS.USDC_UNIT_USD)) { ban(id, rec, 'zero_delta'); continue; }
      const applied = Math.min(delta, outstanding);
      rec.applied = applied;
      totalRepaid += applied;
      if (totalRepaid >= recallTarget) break;
    }
  }

  const E = totalRepaid;
  const Dpost = D - E;
  const Lp = C > 0 ? Dpost / C : Infinity;
  out.recallPulled = E;
  out.ltvPostRecall = Lp;
  out.cureMargin = E - out.rCure;

  // ---- Step 2: thresholds and timer (:1536-1763) ----
  const above = Lp > T;
  let hasTimer = state.timerStartTs !== null;
  let amnesty = false;
  if (hasTimer && tick.ts >= state.timerStartTs + 2 * cfg.delayS) { hasTimer = false; amnesty = true; }
  const tStart = hasTimer ? state.timerStartTs : null;
  const expired = hasTimer && tick.ts >= tStart + cfg.delayS;
  const active = hasTimer && tick.ts < tStart + cfg.delayS;
  out.timer.amnesty = amnesty;

  const finish = (commit) => {
    if (!commit || dry) { for (let i = touched.length - 1; i >= 0; i--) touched[i].rollback(); }
    else { for (const v of touched) v.commit(); }
    if (commit) {
      out.E = E;
      out.rolledBack = 0;
      out.banned = anyBan;
      out.conversionRevertBan = convBan;
      out.strandedCdt = strandedCommitted;
      out.transmuterFee = tmFee;
      if (out.fees) out.fees.transmuterUsd = tmFee;
    } else {
      out.E = 0;
      out.rolledBack = E;
      out.banned = false;
      out.conversionRevertBan = false;
      out.strandedCdt = 0;
      out.transmuterFee = 0;
      out.collateralUnitsAfter = state.collateralUnits;
      out.debtAfter = state.debtUsd;
      out.timer.after = state.timerStartTs;
      out.timer.armed = false;
      out.timer.cleared = false;
      out.landingLtv = null;
    }
    if (commit && !dry) {
      for (const [k, v] of localBans) state.bans.set(k, v);
      state.deployedTo = pointer;
      state.collateralUnits = out.collateralUnitsAfter;
      state.debtUsd = out.debtAfter;
      state.timerStartTs = out.timer.after;
      if (out.kind === 'full_close') state.closed = true;
    }
    return out;
  };
  const timerAfterClear = () => { out.timer.after = null; out.timer.cleared = state.timerStartTs !== null; };

  // [STEP 2.5] recall-only cure lane (:1603-1657).
  if (E > 0 && Dpost <= M * C * (1 + LTV_REL_EPS)) {
    timerAfterClear();
    out.lane = 'recall_only';
    const tgt = repayQuantities(D, L, B, dMin);
    const base = (tgt !== 0 && tgt < E) ? tgt : E;
    const fees = computeFees(base, C, L, M, cfg, units0, px);
    out.fees = fees;
    const unitsAfter = Math.max(0, units0 - fees.units);
    return settle(out, px, C, D, Dpost, unitsAfter, 'cure', finish);
  }

  // [STEP 4] TimerActive (:1690): a mid-window call that does not cure and leaves L′ ≤ T reverts; its recall rolls back.
  if (active && !above && !expired) {
    out.lane = 'TimerActive';
    out.kind = 'timer_active';
    out.reverted = true;
    out.revertReason = 'TimerActive';
    return finish(false);
  }

  // [STEP 5] classify (:1692-1703).
  let lane;
  if (above && hasTimer) lane = 'BrokeWindow';
  else if (above) lane = 'Immediate';
  else if (expired) lane = 'DelayExpired';
  else lane = 'TimerStarted';
  out.lane = lane;

  if (lane === 'TimerStarted') {
    if (instant) throw new Error('estimator: instant-mode TimerStarted reached (model invariant broken)');
    out.kind = 'arm';
    out.timer.after = tick.ts;
    out.timer.armed = true;
    out.timer.cleared = false;
    out.collateralUnitsAfter = units0;
    out.debtAfter = Dpost;
    out.landingLtv = C > 0 ? Dpost / C : null;
    return finish(true);
  }

  // Sale lanes: Immediate / BrokeWindow / DelayExpired (:1724-1761).
  timerAfterClear();
  const tgt = repayQuantities(D, Lp, B, dMin);
  const target = tgt > 0 ? tgt : D;
  out.repayTarget = target;
  out.X = Math.max(0, target - E);
  out.Xconsistent = rLiq(Dpost, C, B, dMin);
  const ref = instant ? M : T;
  const fees = computeFees(target, C, Lp, ref, cfg, units0, px);
  out.fees = fees;
  let units = Math.max(0, units0 - fees.units);
  let realized = 0;
  const remaining = target - E;
  if (remaining > 0 && units > 0) {
    const unitsToSell = Math.min(remaining / px, units);
    const mktPx = tick.marketPx ?? px;
    const soldMarketUsd = unitsToSell * mktPx;
    const discount = saleModel.discount(tick.block, soldMarketUsd);
    if (discount === null) {
      out.kind = 'sale_revert';
      out.reverted = true;
      out.revertReason = 'SellWallReverted';
      return finish(false);
    }
    if (!(discount >= 0 && discount < 1)) throw new Error(`estimator: sale discount ${discount} outside [0, 1)`);
    const proceeds = soldMarketUsd * (1 - discount);
    realized = Math.min(proceeds, remaining);
    const soldOracleUsd = unitsToSell * px;
    out.sale = { unitsSold: unitsToSell, soldOracleUsd, soldMarketUsd, discount, proceedsUsd: proceeds, realizedUsd: realized,
      discountCostUsd: soldMarketUsd * discount, oracleGapUsd: soldOracleUsd - soldMarketUsd };
    out.liqDiscountUsd = soldOracleUsd - realized;
    units -= unitsToSell;
  }
  return settle(out, px, C, D, Dpost - realized, units, 'sell', finish);
}

/** Cdp STEP 4.5 full close (Cdp.sol:2428-2436) else the monotone check (Cdp.sol:2494-2499). */
function settle(out, px, Cpre, Dpre, debtAfter, unitsAfter, kind, finish) {
  const cvPost = unitsAfter * px;
  if (cvPost <= PARAMS.RESIDUAL_DUST_USD) {
    out.kind = 'full_close';
    out.badDebtUsd = Math.max(0, debtAfter);
    out.collateralUnitsAfter = 0;
    out.debtAfter = 0;
    out.landingLtv = null;
    out.monotone = { checked: false, passed: true, pre: Dpre / Cpre, post: null };
    return finish(true);
  }
  const post = debtAfter / cvPost;
  const raises = debtAfter * Cpre > Dpre * cvPost * (1 + LTV_REL_EPS);
  out.monotone = { checked: true, passed: !raises, pre: Dpre / Cpre, post };
  if (raises) {
    out.kind = 'raised_ltv_revert';
    out.reverted = true;
    out.revertReason = 'LiquidationRaisedLtv';
    return finish(false);
  }
  out.kind = kind;
  out.collateralUnitsAfter = unitsAfter;
  out.debtAfter = Math.max(0, debtAfter);
  out.landingLtv = post;
  return finish(true);
}

// =====================================================================================================================
// Keeper schedule (episode.ts, one position)
// =====================================================================================================================

function newEpisode(index, ts) {
  return { index, tBreachTs: ts, tArmTs: null, tSaleTs: null, tEndTs: null, outcome: 'open', nCalls: 0, nCommitted: 0,
    recalledUsd: 0, rolledBackUsd: 0, midWindowCalls: 0, exposedUsd: 0, exposedConsistentUsd: 0, rCureUsd: null, rLiqUsd: null,
    cureMarginUsd: null, landingLtv: null, keeperRampUsd: 0, stipendUsd: 0, protocolFeeUsd: 0, transmuterFeeUsd: 0,
    cdtStrandedUsd: 0, liqDiscountUsd: 0, badDebtUsd: 0 };
}
function commits(o) { return !o.reverted && (o.kind === 'cure' || o.kind === 'sell' || o.kind === 'full_close' || o.kind === 'arm'); }
function paidInWindow(o) { return !o.reverted && (o.kind === 'cure' || o.kind === 'sell' || o.kind === 'full_close'); }

function startCursor(pos, venueIds) {
  return {
    pos,
    state: { owner: pos.owner, collateralUnits: pos.collateralUnits, debtUsd: pos.debtUsd, deployedTo: [...venueIds], timerStartTs: null,
      bans: new Map(), closed: false },
    breachTs: null, firstSent: false, aboveT: false, expirySentFor: null, pokeTimer: null, pokeDone: 0, current: null,
    episodes: [], calls: [], raisedLtvs: [], unpriceable: 0, convBan: false, banned: false,
  };
}

function stepCursor(cur, tick, cfg, venues, sale) {
  const st = cur.state;
  if (st.closed || !(st.debtUsd > 0)) { resetBreach(cur); return; }
  const px = tick.collateralPx;
  if (tick.unpriceable === true || !(px > 0) || !Number.isFinite(px)) { cur.unpriceable++; return; }
  const C = st.collateralUnits * px;
  const L = C > 0 ? st.debtUsd / C : Infinity;
  const T = immediateThreshold(cfg);
  const pokeDue = takePoke(cur, tick.ts, cfg.delayS);
  if (!(L > cfg.M)) {
    cur.aboveT = false;
    if (cur.breachTs !== null && !cur.firstSent && tick.ts < cur.breachTs + cfg.kFirstS) return;
    resetBreach(cur);
    return;
  }
  if (cur.breachTs === null) { cur.breachTs = tick.ts; cur.firstSent = false; }
  if (cur.current === null) cur.current = newEpisode(cur.episodes.length, cur.breachTs);
  const crossedT = L > T && !cur.aboveT;
  cur.aboveT = L > T;
  const W = cfg.delayS;
  const timer = st.timerStartTs;
  const live = timer !== null && tick.ts < timer + 2 * W;
  const sim = () => liquidateCall(st, tick, cfg, venues, sale, { dryRun: true });
  let reason = null;
  if (!live) {
    if (!cur.firstSent) {
      if (tick.ts >= cur.breachTs + cfg.kFirstS) reason = 'first';
    } else if (commits(sim())) {
      reason = 'retry';
    }
  } else if (tick.ts < timer + W) {
    const o = sim();
    if (paidInWindow(o)) reason = o.kind === 'cure' ? 'cure' : 'break';
    else if (o.lane === 'TimerActive' && o.recallPulled > 0 && (pokeDue || L > T)) reason = pokeDue ? 'poke' : 'mid_window_above_T';
    else if (crossedT) reason = 'break_attempt';
  } else if (tick.ts >= timer + W + cfg.kExpS) {
    if (cur.expirySentFor !== timer) reason = 'expiry';
    else if (commits(sim())) reason = 'retry';
  } else {
    const o = sim();
    if (paidInWindow(o) && o.lane !== 'DelayExpired') reason = o.kind === 'cure' ? 'cure' : 'break';
  }
  if (reason === null) return;
  if (reason === 'first') cur.firstSent = true;
  if (reason === 'expiry') cur.expirySentFor = timer;
  const midWindow = reason === 'poke' || reason === 'mid_window_above_T';
  const sender = midWindow ? 'borrower_or_bot' : 'keeper';
  const out = liquidateCall(st, tick, cfg, venues, sale);
  record(cur, tick, reason, sender, out);
}

function takePoke(cur, ts, W) {
  const timer = cur.state.timerStartTs;
  if (timer === null || !(ts > timer) || !(ts < timer + W)) return false;
  if (cur.pokeTimer !== timer) { cur.pokeTimer = timer; cur.pokeDone = 0; }
  const n = Math.floor((ts - timer) / PARAMS.K_POKE_S);
  if (n < 1 || !(n * PARAMS.K_POKE_S < W) || n <= cur.pokeDone) return false;
  cur.pokeDone = n;
  return true;
}

function resetBreach(cur) {
  cur.breachTs = null;
  cur.firstSent = false;
  cur.aboveT = false;
  if (cur.current !== null && cur.current.nCalls === 0) cur.current = null;
}

function record(cur, tick, reason, sender, out) {
  const ep = cur.current;
  cur.calls.push({ episode: ep.index, reason, sender, outcome: out });
  if (ep.nCalls === 0) { ep.rCureUsd = out.rCure; ep.rLiqUsd = out.rLiq; }
  ep.nCalls++;
  if (reason === 'poke' || reason === 'mid_window_above_T') ep.midWindowCalls++;
  ep.cureMarginUsd = out.cureMargin;
  if (out.rolledBack > ep.rolledBackUsd) ep.rolledBackUsd = out.rolledBack;
  if (out.kind === 'raised_ltv_revert') cur.raisedLtvs.push(out.ltvPre);
  if (out.reverted) return;
  ep.nCommitted++;
  ep.recalledUsd += out.E;
  ep.transmuterFeeUsd += out.transmuterFee;
  ep.cdtStrandedUsd += out.strandedCdt;
  if (out.banned) cur.banned = true;
  if (out.conversionRevertBan) cur.convBan = true;
  if (out.fees) {
    ep.keeperRampUsd += out.fees.keeperRampUsd;
    ep.stipendUsd += out.fees.stipendUsd;
    ep.protocolFeeUsd += out.fees.protocolUsd;
  }
  ep.liqDiscountUsd += out.liqDiscountUsd;
  ep.badDebtUsd += out.badDebtUsd;
  if (out.kind === 'arm' && ep.tArmTs === null) ep.tArmTs = tick.ts;
  if (out.kind === 'sell' || out.kind === 'full_close') {
    ep.exposedUsd += out.X;
    ep.exposedConsistentUsd += out.Xconsistent;
    if (ep.tSaleTs === null) ep.tSaleTs = tick.ts;
    closeEpisode(cur, tick, out.kind === 'sell' ? 'sale' : 'full_close', out.landingLtv);
  } else if (out.kind === 'cure') {
    closeEpisode(cur, tick, 'cure', out.landingLtv);
  }
}

function closeEpisode(cur, tick, outcome, landing) {
  const ep = cur.current;
  ep.outcome = outcome;
  ep.tEndTs = tick.ts;
  ep.landingLtv = landing;
  cur.episodes.push(ep);
  cur.current = null;
  cur.breachTs = null;
  cur.firstSent = false;
  cur.aboveT = false;
}

/** The spec §7.1 `replays` outcome columns (episode.ts finishCursor). */
function finishCursor(cur) {
  if (cur.current !== null && cur.current.nCalls > 0) cur.episodes.push(cur.current);
  cur.current = null;
  const eps = cur.episodes;
  const first = eps.length > 0 ? eps[0] : null;
  const sum = (f) => eps.reduce((a, e) => a + f(e), 0);
  const nCalls = sum((e) => e.nCalls);
  const E = sum((e) => e.recalledUsd);
  const X = sum((e) => e.exposedUsd);
  const allCured = eps.length > 0 && eps.every((e) => e.outcome === 'cure');
  let rc = null;
  if (nCalls > 0) rc = allCured ? 1 : (E + X > 0 ? E / (E + X) : null);
  return {
    t_breach_ts: first ? first.tBreachTs : null,
    t_arm_ts: first ? first.tArmTs : null,
    t_sale_ts: first ? first.tSaleTs : null,
    breach_to_sale_s: first && first.tSaleTs !== null ? first.tSaleTs - first.tBreachTs : null,
    n_calls: nCalls,
    cured: nCalls > 0 ? allCured : null,
    cure_margin_usd: first ? first.cureMarginUsd : null,
    r_cure_usd: first ? first.rCureUsd : null,
    r_liq_usd: first ? first.rLiqUsd : null,
    recalled_usd: E,
    recall_rolled_back_usd: sum((e) => e.rolledBackUsd),
    raised_ltv_revert: cur.raisedLtvs.length > 0,
    conversion_revert_ban: cur.convBan,
    landing_ltv: first ? first.landingLtv : null,
    exposed_usd: X,
    exposed_consistent_usd: sum((e) => e.exposedConsistentUsd),
    rc,
    keeper_fee_usd: sum((e) => e.keeperRampUsd),
    stipend_usd: sum((e) => e.stipendUsd),
    protocol_fee_usd: sum((e) => e.protocolFeeUsd),
    transmuter_fee_usd: sum((e) => e.transmuterFeeUsd),
    cdt_stranded_usd: sum((e) => e.cdtStrandedUsd),
    liq_discount_usd: sum((e) => e.liqDiscountUsd),
    bad_debt_usd: sum((e) => e.badDebtUsd),
    venue_banned: cur.banned,
  };
}

// =====================================================================================================================
// Incumbents (morphoBlue.ts morphoRuleLiquidator; aaveV3.ts aaveRuleLiquidator)
// =====================================================================================================================

/** LIF = min(1.15, 1/(1 − 0.3·(1 − LLTV))) (morpho-blue Morpho.sol:365-369). */
export function morphoLif(lltv) {
  return Math.min(INCUMBENT_PARAMS.MORPHO_MAX_LIF, 1 / (1 - INCUMBENT_PARAMS.MORPHO_LIQUIDATION_CURSOR * (1 - lltv)));
}

/** growthFactor 'morpho_taylor' / 'aave_compounded' (venues/math.ts): 1 + x + x²/2 + x³/6, x = apr·dt/yr. */
function growthTaylor(apr, dtS) {
  const x = (apr * dtS) / INCUMBENT_PARAMS.SECONDS_PER_YEAR;
  return 1 + x + (x * x) / 2 + (x * x * x) / 6;
}

function rateAtSteps(steps, ts) {
  let best = null;
  for (const s of steps) if (s.ts <= ts && (best === null || s.ts >= best.ts)) best = s;
  return best === null ? null : best.apr;
}

function accrue(debt, fromTs, toTs, steps) {
  if (steps === null || debt <= 0 || toTs <= fromTs) return debt;
  const apr = rateAtSteps(steps, fromTs);
  if (apr === null) throw new Error(`estimator accrual: no borrow-rate step at or before ${fromTs}`);
  return debt * growthTaylor(apr, toTs - fromTs);
}

function sumEvents(events) {
  const t = { repaidUsd: 0, seizedUnits: 0, seizedValueOracleUsd: 0, seizedValueMarketUsd: 0, bonusCostOracleUsd: 0, protocolFeeUsd: 0,
    badDebtUsd: 0, borrowerLossOracleUsd: 0, borrowerLossMarketUsd: 0 };
  for (const e of events) {
    t.repaidUsd += e.repaidUsd;
    t.seizedUnits += e.seizedUnits;
    t.seizedValueOracleUsd += e.seizedValueOracleUsd;
    t.bonusCostOracleUsd += e.bonusCostOracleUsd;
    t.protocolFeeUsd += e.protocolFeeUsd;
    t.badDebtUsd += e.badDebtUsd;
    t.borrowerLossOracleUsd += e.borrowerLossOracleUsd;
    t.seizedValueMarketUsd = t.seizedValueMarketUsd === null || e.seizedValueMarketUsd === null ? null : t.seizedValueMarketUsd + e.seizedValueMarketUsd;
    t.borrowerLossMarketUsd = t.borrowerLossMarketUsd === null || e.borrowerLossMarketUsd === null ? null : t.borrowerLossMarketUsd + e.borrowerLossMarketUsd;
  }
  return t;
}

function morphoLiquidateUsd(col, debt, px, lltv, repayUsd) {
  const lif = morphoLif(lltv);
  const want = Math.min(repayUsd, debt);
  const seizeWanted = (want * lif) / px;
  if (seizeWanted < col) return { repaidUsd: want, seizedUnits: seizeWanted, badDebtUsd: 0, collateralAfter: col - seizeWanted, debtAfter: debt - want };
  const repaid = (col * px) / lif;
  const badDebt = Math.max(0, debt - repaid);
  return { repaidUsd: repaid, seizedUnits: col, badDebtUsd: badDebt, collateralAfter: 0, debtAfter: 0 };
}

/**
 * Morpho Blue rule liquidator (spec §8.2): close the whole position at the first tick with HF = C·LLTV/D < 1 (or repay
 * `fraction` of the debt per tick), priced at the tick's oracle.
 */
export function morphoRule(ticks, start, cfg) {
  const lif = morphoLif(cfg.lltv);
  let col = start.collateralUnits;
  let debt = start.debtUsd;
  let interest = 0;
  let lastTs = null;
  const events = [];
  for (const t of ticks) {
    if (lastTs !== null) {
      const d2 = accrue(debt, lastTs, t.ts, cfg.accrualSteps);
      interest += d2 - debt;
      debt = d2;
    }
    lastTs = t.ts;
    if (debt <= 0 || col <= 0) continue;
    const hf = debt <= 0 ? Infinity : (col * t.collateralPx * cfg.lltv) / debt;
    if (!(hf < 1)) continue;
    const repayUsd = cfg.fraction === null ? Infinity : cfg.fraction * debt;
    const r = morphoLiquidateUsd(col, debt, t.collateralPx, cfg.lltv, repayUsd);
    const seizedValueOracleUsd = r.seizedUnits * t.collateralPx;
    const seizedValueMarketUsd = t.marketPx === null ? null : r.seizedUnits * t.marketPx;
    events.push({ block: t.block, ts: t.ts, oraclePx: t.collateralPx, marketPx: t.marketPx, hfBefore: hf, repaidUsd: r.repaidUsd,
      seizedUnits: r.seizedUnits, seizedValueOracleUsd, seizedValueMarketUsd, bonusCostOracleUsd: seizedValueOracleUsd - r.repaidUsd,
      protocolFeeUsd: 0, badDebtUsd: r.badDebtUsd, borrowerLossOracleUsd: seizedValueOracleUsd - r.repaidUsd - r.badDebtUsd,
      borrowerLossMarketUsd: seizedValueMarketUsd === null ? null : seizedValueMarketUsd - r.repaidUsd - r.badDebtUsd });
    col = r.collateralAfter;
    debt = r.debtAfter;
  }
  return { lif, events, totals: sumEvents(events), firstLiquidation: events.length ? { block: events[0].block, ts: events[0].ts } : null,
    end: { collateralUnits: col, debtUsd: debt }, interestUsd: interest };
}

/** Aave `executeLiquidationCall` (LiquidationLogic.sol:166-460) for one collateral and one $1 debt reserve. */
function aaveCall(col, debt, colPx, a, debtToCover) {
  const P = INCUMBENT_PARAMS;
  const totalDebtUsd = debt;
  const hf = debt === 0 ? Infinity : (col * colPx * a.lt) / debt;
  if (!(hf < 1)) return { ok: false, reason: 'HealthFactorNotBelowThreshold' };
  if (col <= 0) return { ok: false, reason: 'CollateralCannotBeLiquidated' };
  if (debt <= 0) return { ok: false, reason: 'SpecifiedCurrencyNotBorrowedByUser' };
  const totalCollateralUsd = col * colPx;
  const reserveDebtUsd = debt;
  const reserveCollateralUsd = col * colPx;
  let maxLiquidatable = debt;
  let closeFactorApplied = 1;
  if (reserveCollateralUsd >= P.AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD && reserveDebtUsd >= P.AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD
    && hf > P.AAVE_CLOSE_FACTOR_HF_THRESHOLD) {
    const capUsd = totalDebtUsd * P.AAVE_DEFAULT_CLOSE_FACTOR;
    closeFactorApplied = P.AAVE_DEFAULT_CLOSE_FACTOR;
    if (reserveDebtUsd > capUsd) maxLiquidatable = capUsd / 1;
  }
  let actualDebt = Math.min(debtToCover, maxLiquidatable);
  const bonus = a.bonus;
  const base = (1 * actualDebt) / colPx;
  const maxCollateral = base * bonus;
  let collateralAmount;
  if (maxCollateral > col) {
    collateralAmount = col;
    actualDebt = (colPx * collateralAmount) / 1 / bonus;
  } else {
    collateralAmount = maxCollateral;
  }
  let protocolFee = 0;
  if (a.protocolFee !== 0) {
    const bonusCollateral = collateralAmount - collateralAmount / bonus;
    protocolFee = bonusCollateral * a.protocolFee;
  }
  const toLiquidator = collateralAmount - protocolFee;
  const consumed = toLiquidator + protocolFee;
  if (actualDebt < debt && consumed < col) {
    const debtLeftUsd = (debt - actualDebt) * 1;
    const colLeftUsd = (col - consumed) * colPx;
    if (!(debtLeftUsd >= P.AAVE_MIN_LEFTOVER_BASE_USD && colLeftUsd >= P.AAVE_MIN_LEFTOVER_BASE_USD)) return { ok: false, reason: 'MustNotLeaveDust' };
  }
  const hasNoCollateralLeft = consumed * colPx >= totalCollateralUsd * (1 - P.AAVE_FLOAT_REL_TOL);
  const colAfter = Math.max(0, col - consumed);
  let debtAfter = Math.max(0, debt - actualDebt);
  let deficitUsd = 0;
  if (hasNoCollateralLeft) { deficitUsd += debtAfter * 1; debtAfter = 0; }
  return { ok: true, hf, closeFactorApplied, actualDebtToLiquidate: actualDebt, collateralToLiquidator: toLiquidator, protocolFeeUnits: protocolFee,
    hasNoCollateralLeft, deficitUsd, colAfter, debtAfter };
}

function aaveMaxNonRevertingCover(col, debt, colPx, a) {
  const full = aaveCall(col, debt, colPx, a, Infinity);
  if (full.ok) return full.actualDebtToLiquidate;
  if (full.reason !== 'MustNotLeaveDust') return null;
  const byCollateral = (col * colPx - INCUMBENT_PARAMS.AAVE_MIN_LEFTOVER_BASE_USD) / a.bonus / 1;
  const byDebt = debt - INCUMBENT_PARAMS.AAVE_MIN_LEFTOVER_BASE_USD / 1;
  const cover = Math.min(byCollateral, byDebt);
  if (!(cover > 0)) return null;
  const r = aaveCall(col, debt, colPx, a, cover * (1 - INCUMBENT_PARAMS.AAVE_FLOAT_REL_TOL));
  return r.ok ? r.actualDebtToLiquidate : null;
}

/**
 * Aave rule liquidator (spec §8.2): at each tick with HF = C·LT/D < 1, up to `maxCallsPerTick` calls, each covering the
 * largest amount under the close factor that passes the dust rule.
 */
export function aaveRule(ticks, start, a) {
  let col = start.collateralUnits;
  let debt = start.debtUsd;
  let interest = 0;
  let lastTs = null;
  const events = [];
  for (const t of ticks) {
    if (lastTs !== null) {
      const d2 = accrue(debt, lastTs, t.ts, a.accrualSteps);
      interest += d2 - debt;
      debt = d2;
    }
    lastTs = t.ts;
    for (let k = 0; k < a.maxCallsPerTick; k++) {
      if (debt <= 0 || col <= 0) break;
      const hf = (col * t.collateralPx * a.lt) / debt;
      if (!(hf < 1)) break;
      const cover = aaveMaxNonRevertingCover(col, debt, t.collateralPx, a);
      if (cover === null) break;
      const r = aaveCall(col, debt, t.collateralPx, a, cover);
      if (!r.ok) break;
      const seizedUnits = r.collateralToLiquidator + r.protocolFeeUnits;
      const seizedValueOracleUsd = seizedUnits * t.collateralPx;
      const seizedValueMarketUsd = t.marketPx === null ? null : seizedUnits * t.marketPx;
      events.push({ block: t.block, ts: t.ts, oraclePx: t.collateralPx, marketPx: t.marketPx, hfBefore: hf, repaidUsd: r.actualDebtToLiquidate,
        seizedUnits, seizedValueOracleUsd, seizedValueMarketUsd, bonusCostOracleUsd: seizedValueOracleUsd - r.actualDebtToLiquidate,
        protocolFeeUsd: r.protocolFeeUnits * t.collateralPx, badDebtUsd: r.deficitUsd, closeFactorApplied: r.closeFactorApplied,
        borrowerLossOracleUsd: seizedValueOracleUsd - r.actualDebtToLiquidate - r.deficitUsd,
        borrowerLossMarketUsd: seizedValueMarketUsd === null ? null : seizedValueMarketUsd - r.actualDebtToLiquidate - r.deficitUsd });
      col = r.colAfter;
      debt = r.debtAfter;
    }
  }
  return { bonus: a.bonus, events, totals: sumEvents(events), firstLiquidation: events.length ? { block: events[0].block, ts: events[0].ts } : null,
    end: { collateralUnits: col, debtUsd: debt }, interestUsd: interest };
}

// =====================================================================================================================
// Input resolution
// =====================================================================================================================

/**
 * @typedef {Object} PathPoint
 * @property {number} t           seconds from the scenario start
 * @property {number} pxRatio     Membrane oracle price / the start price (C is the collateral value at pxRatio = 1)
 * @property {number} [mktRatio]  market price / oracle price at this point (the sell wall sells at the market), default 1
 */
/**
 * @typedef {Object} EstimateInput
 * @property {number} collateralUsd                C, collateral value at the start price
 * @property {number} [debtUsd]                    D (give D or ltv)
 * @property {number} [ltv]                        L0 = D/C
 * @property {'no_delay'|'delayed_w04'|'delayed_w95'|'delayed_optin_instant'} [windowClass]
 * @property {number} [M]                          the liquidation line (default: the class's headline point)
 * @property {number} [deployedUsd]                P, the owner's principal in the CuratorVault (default D)
 * @property {'master'|'carry'} [returnLeg]
 * @property {'full_debt'|'to_B'|'to_cure'} [askSizing]  the Step 1.5 recall ask (ASK_SIZING; default full_debt = master today)
 * @property {{usdcIdleUsd?:number, cdtBufferUsd?:number}} [dv]  the DeploymentVault's buffer shares (USD)
 * @property {number} [cvUsdcIdleUsd]              the CuratorVault's own idle USDC
 * @property {Object} [venue]                      {liquidUsd} | {atBreachUsd, atExpiryUsd} | {series:[{t,usd}]}; shareOfVenue; probeExcessUsd (number or [{t,usd}])
 * @property {'TM-unbound'|'TM-launch-1'|'TM-launch-10'|Object} [transmuter]
 * @property {Object} price                        {dropPct, atS} | {path: PathPoint[]}; incumbentPath: [{t, pxRatio}]
 * @property {Object} [sale]                       {discountPct} | {curve:[{usd, discountPct}]}; refuseWindows: [{fromS, toS}]
 * @property {{kFirstS?:number, kExpS?:number}} [keeper]
 * @property {Object} [params]                     overrides: liqFee, stipendUsd | basefeeGwei, liqDebtMinimum, rampCap, gap, w, delayS, chunkGasMult
 * @property {{tickS?:number, horizonS?:number, anchorTs?:number}} [clock]
 * @property {Object} [incumbent]                  {morpho: {lltv, fraction} | false, aave: {lt, bonus, protocolFee, maxCallsPerTick} | false, borrowAprPct: number | [{t, aprPct}]}
 */

/** Hard cap on the tick count of one run (a browser must not hang). */
export const MAX_TICKS = 400_000;

/**
 * Validate and sort a step series. `positive`: the value must be > 0 and finite (a price ratio: a zero or negative
 * oracle price is unpriceable for Membrane but a liquidation for the incumbents, so it is refused at the input);
 * otherwise ≥ 0 (and finite unless the key is `usd`, where Infinity means unlimited).
 */
function sortedPoints(pts, key, where, positive = false) {
  if (!Array.isArray(pts) || pts.length === 0) throw new Error(`estimator: ${where} must be a non-empty array`);
  const out = pts.map((p) => {
    if (p === null || typeof p !== 'object') throw new Error(`estimator: ${where} points must be objects`);
    const t = Number(p.t);
    const v = Number(p[key]);
    if (!Number.isFinite(t)) throw new Error(`estimator: ${where} point with bad t ${p.t}`);
    if (positive ? !(v > 0 && Number.isFinite(v)) : (!(v >= 0) || !(v < Infinity || key === 'usd'))) {
      throw new Error(`estimator: ${where} point at t=${t} has bad ${key} ${p[key]}${positive ? ' (must be > 0 and finite)' : ''}`);
    }
    return { t, v, raw: p };
  });
  out.sort((a, b) => a.t - b.t);
  return out;
}

/**
 * Resolve an input: apply every default, check ranges, build the tick clock and the venue / sale functions.
 * @param {EstimateInput} input
 */
export function resolveInput(input) {
  if (input === null || typeof input !== 'object') throw new Error('estimator: input must be an object');
  const used = [];
  const def = (key) => { used.push({ key, value: DEFAULTS[key].value, source: DEFAULTS[key].source }); return DEFAULTS[key].value; };
  const C = Number(input.collateralUsd);
  if (!(C > 0) || !Number.isFinite(C)) throw new Error('estimator: collateralUsd must be > 0');
  let D;
  if (input.debtUsd !== undefined) D = Number(input.debtUsd);
  else if (input.ltv !== undefined) D = Number(input.ltv) * C;
  else throw new Error('estimator: give debtUsd or ltv');
  if (!(D > 0) || !Number.isFinite(D)) throw new Error('estimator: debt must be > 0');
  const windowClass = input.windowClass ?? def('windowClass');
  const cls = WINDOW_CLASSES[windowClass];
  if (!cls) throw new Error(`estimator: unknown windowClass ${windowClass}`);
  let M = input.M;
  if (M === undefined) { M = cls.defaultM; used.push({ key: 'M', value: M, source: cls.source }); }
  const returnLeg = input.returnLeg ?? def('returnLeg');
  const askSizing = input.askSizing ?? def('askSizing');
  if (!Object.prototype.hasOwnProperty.call(ASK_SIZING, askSizing)) throw new Error(`estimator: askSizing must be full_debt | to_B | to_cure, got ${askSizing}`);
  let P = input.deployedUsd;
  if (P === undefined) { def('deployedUsd'); P = D; }
  P = Number(P);
  if (!(P >= 0) || !Number.isFinite(P)) throw new Error('estimator: deployedUsd must be finite and >= 0');
  const dvIn = input.dv ?? {};
  if (input.dv === undefined) def('dv');
  const dvBuf = P * (PARAMS.DV_BUFFER_BPS / 10_000);
  const dvUsdcIdle = Number(dvIn.usdcIdleUsd ?? dvBuf * (1 - PARAMS.DV_BUFFER_CDT_SHARE));
  const dvCdtBuffer = Number(dvIn.cdtBufferUsd ?? dvBuf * PARAMS.DV_BUFFER_CDT_SHARE);
  let cvUsdcIdle = input.cvUsdcIdleUsd;
  if (cvUsdcIdle === undefined) cvUsdcIdle = def('cvUsdcIdleUsd');
  cvUsdcIdle = Number(cvUsdcIdle);
  if (!(dvUsdcIdle >= 0) || !(dvCdtBuffer >= 0) || !(cvUsdcIdle >= 0) || !Number.isFinite(dvUsdcIdle + dvCdtBuffer + cvUsdcIdle)) {
    throw new Error('estimator: buffers must be finite and >= 0');
  }
  const externalUsd = P - cvUsdcIdle - dvUsdcIdle - dvCdtBuffer;
  if (externalUsd < -1e-9 * Math.max(1, P)) throw new Error(`estimator: CuratorVault idle + DV idle + DV CDT buffer (${cvUsdcIdle + dvUsdcIdle + dvCdtBuffer}) exceed P (${P})`);

  // ---- params ----
  const pin = input.params ?? {};
  let stipendUsd = pin.stipendUsd;
  if (stipendUsd === undefined && pin.basefeeGwei !== undefined) stipendUsd = (PARAMS.STIPEND_REF_USD * Number(pin.basefeeGwei)) / PARAMS.STIPEND_REF_BASEFEE_GWEI;
  const keeper = input.keeper ?? {};
  let kFirstS = keeper.kFirstS;
  if (kFirstS === undefined) kFirstS = def('kFirstS');
  let kExpS = keeper.kExpS;
  if (kExpS === undefined) kExpS = def('kExpS');
  /** @type {Cfg} */
  const cfg = {
    windowClass, M: Number(M), gap: Number(pin.gap ?? PARAMS.BORROW_LTV_GAP), w: Number(pin.w ?? cls.w),
    delayS: Number(pin.delayS ?? PARAMS.LIQUIDATION_DELAY_S), liqFee: Number(pin.liqFee ?? PARAMS.LIQ_FEE_DEPLOY),
    rampCap: Number(pin.rampCap ?? PARAMS.FEE_RAMP_CAP), stipendUsd: Number(stipendUsd ?? PARAMS.STIPEND_REF_USD),
    liqDebtMinimum: Number(pin.liqDebtMinimum ?? PARAMS.LIQ_DEBT_MINIMUM_DEPLOY), chunkGasMult: Number(pin.chunkGasMult ?? PARAMS.CHUNK_GAS_MULT),
    returnLeg, kFirstS: Number(kFirstS), kExpS: Number(kExpS), banS: PARAMS.BAN_S_MASTER, askSizing,
  };
  validateCfg(cfg);

  // ---- price path ----
  const price = input.price;
  if (!price || typeof price !== 'object') throw new Error('estimator: price is required ({dropPct, atS} or {path})');
  let path;
  if (Array.isArray(price.path)) {
    if (price.path.some((p) => p === null || typeof p !== 'object')) throw new Error('estimator: price.path points must be objects');
    path = sortedPoints(price.path.map((p) => ({ t: p.t, pxRatio: p.pxRatio ?? p.px, mktRatio: p.mktRatio ?? 1 })), 'pxRatio', 'price.path', true);
  } else if (price.dropPct !== undefined) {
    const d = Number(price.dropPct);
    if (!(d >= 0 && d < 100)) throw new Error('estimator: price.dropPct must be in [0, 100)');
    const atS = Number(price.atS ?? 0);
    // A drop before t = 0 would sit under the fixed start point {t: 0, pxRatio: 1} and vanish: refuse it.
    if (!(atS >= 0) || !Number.isFinite(atS)) throw new Error('estimator: price.atS must be finite and >= 0 (the path starts at pxRatio 1 at t = 0)');
    path = sortedPoints([{ t: 0, pxRatio: 1, mktRatio: 1 }, { t: atS, pxRatio: 1 - d / 100, mktRatio: 1 }], 'pxRatio', 'price', true);
  } else {
    throw new Error('estimator: price needs dropPct or path');
  }
  for (const p of path) {
    const mk = Number(p.raw.mktRatio ?? 1);
    if (!(mk > 0) || !Number.isFinite(mk)) throw new Error(`estimator: price.path point at t=${p.t} has bad mktRatio ${p.raw.mktRatio} (must be > 0 and finite)`);
  }
  const pxPts = path.map((p) => ({ t: p.t, v: p.v }));
  const mktPts = path.map((p) => ({ t: p.t, v: Number(p.raw.mktRatio ?? 1) }));
  const pxAt = (t) => stepAt(pxPts, t, pxPts[0].v);
  const mktAt = (t) => stepAt(mktPts, t, mktPts[0].v);
  let incPxAt = pxAt;
  let incumbentPathGiven = false;
  if (Array.isArray(price.incumbentPath)) {
    if (price.incumbentPath.some((p) => p === null || typeof p !== 'object')) throw new Error('estimator: price.incumbentPath points must be objects');
    const ip = sortedPoints(price.incumbentPath.map((p) => ({ t: p.t, pxRatio: p.pxRatio ?? p.px })), 'pxRatio', 'price.incumbentPath', true).map((p) => ({ t: p.t, v: p.v }));
    incPxAt = (t) => stepAt(ip, t, ip[0].v);
    incumbentPathGiven = true;
  }

  // ---- clock ----
  const clock = input.clock ?? {};
  let tickS = clock.tickS;
  if (tickS === undefined) tickS = def('tickS');
  tickS = Number(tickS);
  if (!(tickS >= 0)) throw new Error('estimator: clock.tickS must be >= 0 (0 = the path points only)');
  const lastT = Math.max(0, pxPts[pxPts.length - 1].t);
  const horizonS = clock.horizonS !== undefined ? Number(clock.horizonS)
    : (tickS > 0 ? lastT + cfg.kFirstS + 2 * cfg.delayS + cfg.kExpS + 2 * tickS : lastT);
  if (!(horizonS >= 0)) throw new Error('estimator: clock.horizonS must be >= 0');
  if (tickS > 0 && horizonS / tickS > MAX_TICKS) throw new Error(`estimator: ${Math.ceil(horizonS / tickS)} ticks exceed MAX_TICKS ${MAX_TICKS}; raise clock.tickS or lower clock.horizonS`);
  const times = new Set([0]);
  if (tickS > 0) for (let k = 1; k * tickS <= horizonS; k++) times.add(k * tickS);
  for (const p of pxPts) if (p.t >= 0 && p.t <= horizonS) times.add(p.t);
  const ts = [...times].sort((a, b) => a - b);
  const ticks = ts.map((t, i) => { const px = pxAt(t); return { block: i, ts: t, collateralPx: px, marketPx: px * mktAt(t), unpriceable: false }; });
  const incumbentTicks = ts.map((t, i) => { const px = incPxAt(t); return { block: i, ts: t, collateralPx: px, marketPx: incumbentPathGiven ? null : px * mktAt(t) }; });

  // ---- breach times on the price path alone (debt flat, units = C at pxRatio 1; exact until the first call) ----
  // tBreach: the first tick with L > M. breachSpans: each breach before the first keeper call and how it ended (the
  // keeper cursor's rule, episode.ts: a tick at or after t_breach + k_first with L ≤ M clears the breach, a recovered
  // wick; one with L > M gets the first call; no such tick before the clock ends leaves it uncalled).
  const breachSpans = breachWalk(ticks, D, C, cfg.M, cfg.kFirstS);
  const tBreach = breachSpans.length > 0 ? breachSpans[0].tBreach : null;
  const callSpan = breachSpans.find((s) => s.kind === 'call') ?? null;
  const tEpisodeBreach = callSpan ? callSpan.tBreach : null;

  // ---- venue ----
  const vIn = input.venue;
  let venueMode;
  let lambdaAt;
  let venueDesc;
  if (vIn === undefined || vIn === null) {
    def('venue');
    venueMode = 'unlimited';
    lambdaAt = () => Infinity;
    venueDesc = 'unlimited (no venue input)';
  } else if (Array.isArray(vIn.series)) {
    const sp = sortedPoints(vIn.series, 'usd', 'venue.series').map((p) => ({ t: p.t, v: p.v }));
    venueMode = 'series';
    lambdaAt = (t) => stepAt(sp, t, sp[0].v);
    venueDesc = `a step series of ${sp.length} points`;
  } else if (vIn.atBreachUsd !== undefined || vIn.atExpiryUsd !== undefined) {
    const a = Number(vIn.atBreachUsd ?? Infinity);
    const b = Number(vIn.atExpiryUsd ?? a);
    if (!(a >= 0) || !(b >= 0)) throw new Error('estimator: venue liquidity must be >= 0');
    // The switch is keyed to the first episode's breach (the breach the first keeper call meets), not to an earlier
    // recovered wick: atExpiry applies from that t_breach + k_first + W.
    const switchT = tEpisodeBreach === null ? Infinity : tEpisodeBreach + cfg.kFirstS + cfg.delayS;
    venueMode = 'two_point';
    lambdaAt = (t) => (t < switchT ? a : b);
    venueDesc = `${fmtUsd(a)} until the first episode's t_breach + k_first + W (t = ${switchT === Infinity ? 'never' : switchT} s), then ${fmtUsd(b)}`;
  } else {
    const l = vIn.liquidUsd === undefined ? Infinity : Number(vIn.liquidUsd);
    if (!(l >= 0)) throw new Error('estimator: venue.liquidUsd must be >= 0');
    if (vIn.liquidUsd === undefined) def('venue');
    venueMode = 'constant';
    lambdaAt = () => l;
    venueDesc = `constant ${fmtUsd(l)}`;
  }
  let share = vIn && vIn.shareOfVenue !== undefined ? Number(vIn.shareOfVenue) : def('shareOfVenue');
  if (!(share > 0 && share <= 1)) throw new Error('estimator: venue.shareOfVenue must be in (0, 1]');
  let excessAt;
  const ex = vIn ? vIn.probeExcessUsd : undefined;
  if (ex === undefined) { def('probeExcessUsd'); excessAt = () => 0; }
  else if (Array.isArray(ex)) { const ep = sortedPoints(ex, 'usd', 'venue.probeExcessUsd').map((p) => ({ t: p.t, v: p.v })); excessAt = (t) => stepAt(ep, t, ep[0].v); }
  else { const e = Number(ex); if (!(e >= 0)) throw new Error('estimator: venue.probeExcessUsd must be >= 0'); excessAt = () => e; }
  const tsOf = (block) => ticks[block].ts;
  /** Membrane's share of the venue at t: share × Λ(t). */
  const memLambda = (t) => share * lambdaAt(t);

  // ---- transmuter ----
  let tmSpec = input.transmuter;
  if (tmSpec === undefined) tmSpec = def('transmuter');

  // ---- sale ----
  const sIn = input.sale ?? {};
  let discountAt;
  let saleDesc;
  if (Array.isArray(sIn.curve)) {
    const cv = sIn.curve.map((p) => ({ usd: Number(p.usd), d: Number(p.discountPct) / 100 })).sort((a, b) => a.usd - b.usd);
    for (const p of cv) if (!(p.usd >= 0) || !(p.d >= 0 && p.d < 1)) throw new Error('estimator: sale.curve needs usd >= 0 and discountPct in [0, 100)');
    discountAt = (usd) => {
      if (usd <= cv[0].usd) return cv[0].d;
      for (let i = 1; i < cv.length; i++) {
        if (usd <= cv[i].usd) {
          const a = cv[i - 1];
          const b = cv[i];
          return a.d + ((b.d - a.d) * (usd - a.usd)) / (b.usd - a.usd);
        }
      }
      return cv[cv.length - 1].d;
    };
    saleDesc = `a size curve of ${cv.length} points (${cv.map((p) => `${fmtUsd(p.usd)}: ${fmtPct(p.d)}`).join(', ')})`;
  } else {
    let pct = sIn.discountPct;
    if (pct === undefined) pct = def('saleDiscountPct');
    const d = Number(pct) / 100;
    if (!(d >= 0 && d < 1)) throw new Error('estimator: sale.discountPct must be in [0, 100)');
    discountAt = () => d;
    saleDesc = `constant ${fmtPct(d)}`;
  }
  const refuse = Array.isArray(sIn.refuseWindows) ? sIn.refuseWindows.map((w) => ({ from: Number(w && w.fromS), to: Number(w && w.toS) })) : [];
  for (const w of refuse) if (!Number.isFinite(w.from) || !(w.to > w.from)) throw new Error('estimator: sale.refuseWindows need a finite fromS and toS > fromS');
  const saleDiscount = (t, usd) => {
    for (const w of refuse) if (t >= w.from && t < w.to) return null;
    return discountAt(usd);
  };

  // ---- incumbent ----
  const iIn = input.incumbent ?? {};
  let morpho = null;
  if (iIn.morpho !== false) {
    const m = iIn.morpho ?? {};
    let lltv = m.lltv;
    if (lltv === undefined) lltv = def('morphoLltv');
    morpho = { lltv: Number(lltv), fraction: m.fraction === undefined || m.fraction === null ? null : Number(m.fraction) };
    if (!(morpho.lltv > 0 && morpho.lltv < 1)) throw new Error('estimator: incumbent.morpho.lltv must be in (0, 1)');
    // morphoBlue.ts morphoRuleLiquidator refuses a fraction outside (0, 1] (src/incumbents/morphoBlue.ts:254).
    if (morpho.fraction !== null && !(morpho.fraction > 0 && morpho.fraction <= 1)) throw new Error('estimator: incumbent.morpho.fraction must be in (0, 1] (or null for a full close)');
  }
  let aave = null;
  if (iIn.aave !== false) {
    const a = iIn.aave ?? {};
    aave = {
      lt: Number(a.lt ?? def('aaveLt')), bonus: Number(a.bonus ?? def('aaveBonus')), protocolFee: Number(a.protocolFee ?? def('aaveProtocolFee')),
      maxCallsPerTick: Number(a.maxCallsPerTick ?? def('aaveCallsPerTick')),
    };
    if (!(aave.lt > 0 && aave.lt < 1) || !(aave.bonus >= 1) || !(aave.protocolFee >= 0 && aave.protocolFee <= 1)
      || !(Number.isInteger(aave.maxCallsPerTick) && aave.maxCallsPerTick >= 1)) throw new Error('estimator: bad incumbent.aave parameters');
  }
  let accrualSteps = null;
  let aprDesc;
  if (Array.isArray(iIn.borrowAprPct)) {
    if (iIn.borrowAprPct.length === 0) throw new Error('estimator: incumbent.borrowAprPct as a series must be a non-empty array of {t, aprPct}');
    const st = iIn.borrowAprPct.map((p) => ({ ts: Number(p && p.t), apr: Number(p && p.aprPct) / 100 })).sort((a, b) => a.ts - b.ts);
    for (const s of st) if (!Number.isFinite(s.ts) || !(s.apr >= 0) || !Number.isFinite(s.apr)) throw new Error('estimator: incumbent.borrowAprPct points need a finite t and a finite aprPct >= 0');
    if (st[0].ts > 0) st.unshift({ ts: 0, apr: st[0].apr });
    accrualSteps = st;
    aprDesc = `a step series of ${st.length} points`;
  } else {
    let apr = iIn.borrowAprPct;
    if (apr === undefined) apr = def('borrowAprPct');
    apr = Number(apr);
    if (!(apr >= 0) || !Number.isFinite(apr)) throw new Error('estimator: incumbent.borrowAprPct must be finite and >= 0');
    accrualSteps = apr > 0 ? [{ ts: 0, apr: apr / 100 }] : null;
    aprDesc = apr > 0 ? `constant ${apr}%/yr` : 'none';
  }
  if (morpho) morpho.accrualSteps = accrualSteps;
  if (aave) aave.accrualSteps = accrualSteps;

  return {
    input, defaultsUsed: used, C, D, L0: D / C, P, windowClass, cls, cfg, returnLeg, askSizing,
    B: cfg.M - cfg.gap, T: immediateThreshold(cfg), dMin: effectiveDebtMinimum(cfg), instant: isInstantMode(cfg),
    dv: { cvUsdcIdle, dvUsdcIdle, dvCdtBuffer, externalUsd: Math.max(0, externalUsd) },
    venue: { mode: venueMode, desc: venueDesc, share, lambdaAt, memLambda, excessAt },
    tmSpec, sale: { desc: saleDesc, saleDiscount, discountAt, refuse }, ticks, incumbentTicks, incumbentPathGiven, tsOf, tickS, horizonS, tBreach,
    tEpisodeBreach, breachSpans,
    // A loop, not Math.min(...array): spreading 100k+ ticks as arguments overflows the call stack (MAX_TICKS is 400k).
    pxAt, minPx: minOf(ticks, (t) => t.collateralPx), anchorTs: clock.anchorTs === undefined ? null : Number(clock.anchorTs),
    incumbent: { morpho, aave, aprDesc },
  };
}

// =====================================================================================================================
// The Membrane run
// =====================================================================================================================

/** Venue execution view for the resolved input: min(cumulative request, max(0, share·Λ(t) − Membrane's takes in earlier blocks)). */
function makeVenueFns(r) {
  const exec = (block, cum, ctx) => {
    const lam = r.venue.memLambda(r.tsOf(block));
    const prior = ctx.takenTotalUsd - ctx.takenInBlockUsd;
    const avail = Math.max(0, lam - prior);
    return Math.min(cum, avail);
  };
  const probeFn = (block, ctx) => exec(block, ctx.takenInBlockUsd + ctx.positionUsd, ctx) + r.venue.excessAt(r.tsOf(block));
  return { exec, probeFn };
}

export const VAULT_ID = 'cv';
export const DV_ID = 'dv';
export const OWNER = 'position';

function runMembrane(r) {
  const venues = new Map();
  let vault = null;
  if (r.P > 0) {
    const { exec, probeFn } = makeVenueFns(r);
    vault = new Vault({ id: VAULT_ID, returnLeg: r.returnLeg, transmuter: makeTransmuter(r.tmSpec, r.P), owner: OWNER, principalUsd: r.P,
      cvUsdcIdle: r.dv.cvUsdcIdle, cvCdtBuffer: 0, entryId: DV_ID, dvUsdcIdle: r.dv.dvUsdcIdle, dvCdtBuffer: r.dv.dvCdtBuffer,
      externalUsd: r.dv.externalUsd, exec, probeFn });
    venues.set(VAULT_ID, vault);
  }
  const sale = { discount: (block, usd) => r.sale.saleDiscount(r.tsOf(block), usd) };
  const cur = startCursor({ owner: OWNER, collateralUnits: r.C, debtUsd: r.D, deployedUsd: r.P }, vault ? [VAULT_ID] : []);
  for (const tick of r.ticks) stepCursor(cur, tick, r.cfg, venues, sale);
  const replay = finishCursor(cur);
  const last = r.ticks[r.ticks.length - 1];
  const st = cur.state;
  return {
    replay, episodes: cur.episodes, calls: cur.calls, raisedLtvRevertLtvs: cur.raisedLtvs,
    finalState: { collateralUnits: st.collateralUnits, debtUsd: st.debtUsd, closed: st.closed, timerStartTs: st.timerStartTs, deployedTo: [...st.deployedTo],
      collateralUsd: st.collateralUnits * last.collateralPx, ltv: st.collateralUnits * last.collateralPx > 0 ? st.debtUsd / (st.collateralUnits * last.collateralPx) : null,
      claimUsd: vault ? vault.claimOf(OWNER) : 0, atTs: last.ts },
    transmuter: vault ? { ...vault.transmuter } : null,
  };
}

function runIncumbents(r) {
  const start = { collateralUnits: r.C, debtUsd: r.D };
  return {
    morpho: r.incumbent.morpho ? morphoRule(r.incumbentTicks, start, r.incumbent.morpho) : null,
    aave: r.incumbent.aave ? aaveRule(r.incumbentTicks, start, r.incumbent.aave) : null,
  };
}

function summarize(r, run) {
  const rp = run.replay;
  const eps = run.episodes;
  let outcome;
  const fl = run.finalState.ltv;
  if (rp.n_calls === 0) outcome = r.tBreach === null ? 'no_breach' : 'no_call';
  else if (eps.some((e) => e.outcome === 'full_close')) outcome = 'full_close';
  else if (eps.some((e) => e.outcome === 'sale')) outcome = 'sold';
  else if (eps.length > 0 && eps.every((e) => e.outcome === 'cure')) outcome = 'cured';
  else if (rp.raised_ltv_revert) outcome = fl !== null && fl <= r.cfg.M ? 'locked_recovered' : 'locked';
  else if (run.finalState.timerStartTs !== null) outcome = 'armed_open';
  else outcome = 'open';
  const fromCollateral = rp.keeper_fee_usd + rp.stipend_usd + rp.protocol_fee_usd;
  return {
    // breachT: the first episode's breach (the replay's t_breach_ts; null when no call is sent). firstBreachT: the first
    // tick on the path with L > M, which is earlier when a recovered wick (or an uncalled breach) comes first.
    outcome, askSizing: r.askSizing, breachT: rp.t_breach_ts, firstBreachT: r.tBreach, armT: rp.t_arm_ts, saleT: rp.t_sale_ts, breachToSaleS: rp.breach_to_sale_s, nCalls: rp.n_calls,
    nEpisodes: eps.length, recalledUsd: rp.recalled_usd, rolledBackUsd: rp.recall_rolled_back_usd, cured: rp.cured,
    exposedUsd: rp.exposed_usd, exposedConsistentUsd: rp.exposed_consistent_usd, rc: rp.rc,
    fees: { keeperRampUsd: rp.keeper_fee_usd, stipendUsd: rp.stipend_usd, protocolUsd: rp.protocol_fee_usd, transmuterUsd: rp.transmuter_fee_usd,
      fromCollateralUsd: fromCollateral, totalUsd: fromCollateral + rp.transmuter_fee_usd },
    saleDiscountCostUsd: rp.liq_discount_usd, landingLtv: rp.landing_ltv, monotoneLock: rp.raised_ltv_revert,
    badDebtUsd: rp.bad_debt_usd, cdtStrandedUsd: rp.cdt_stranded_usd, venueBanned: rp.venue_banned,
    borrowerCostUsd: fromCollateral + rp.transmuter_fee_usd + rp.liq_discount_usd,
    final: run.finalState,
  };
}

function compactCall(c, r) {
  const o = c.outcome;
  const v = o.venues[0] ?? null;
  const pd = v && v.pullDetail ? v.pullDetail : null;
  return {
    t: o.ts, reason: c.reason, sender: c.sender, kind: o.kind, lane: o.lane, reverted: o.reverted, revertReason: o.revertReason,
    collateralUsd: o.collateralUsdPre, debtUsd: o.debtPre, ltv: o.ltvPre, rCureUsd: o.rCure, rLiqUsd: o.rLiq,
    recallTargetUsd: o.recallTarget, probeUsd: v ? v.probe : null, askUsd: v ? v.ask : 0, recallPulledUsd: o.recallPulled, committedRecallUsd: o.E, rolledBackUsd: o.rolledBack,
    ltvPostRecall: o.ltvPostRecall, cureMarginUsd: o.cureMargin,
    vault: pd ? { fromCvCdtBuffer: pd.fromBuffer, cvIdleUsed: pd.cvIdleUsed, dvIdleUsed: pd.dvIdleUsed, venueRequested: pd.venueRequested, venuePaid: pd.venuePaid,
      venueOverAskReverted: pd.venueOverAskReverted, strandedDvCdt: pd.stranded, converted: pd.converted, transmuterFee: pd.fee, delivered: pd.delivered,
      conversionFailure: pd.conversionFailure } : null,
    probe: v && v.probeDetail ? v.probeDetail : null,
    venueLiquidUsd: r.venue.memLambda(o.ts), probeExcessUsd: r.venue.excessAt(o.ts),
    repayTargetUsd: o.repayTarget, X: o.X, Xconsistent: o.Xconsistent,
    sale: o.sale, fees: o.fees ? { baseUsd: o.fees.baseUsd, rampLtv: o.fees.rampLtv, rampRef: o.fees.rampRef, rampRate: o.fees.rampRate,
      keeperRampUsd: o.fees.keeperRampUsd, stipendUsd: o.fees.stipendUsd, protocolUsd: o.fees.protocolUsd, feeCapHit: o.fees.feeCapHit,
      transmuterUsd: o.fees.transmuterUsd, fromCollateralUsd: o.fees.totalUsd } : null,
    liqDiscountUsd: o.liqDiscountUsd, badDebtUsd: o.badDebtUsd, landingLtv: o.landingLtv, monotone: o.monotone,
    timer: o.timer, banned: o.banned, collateralUsdAfter: o.collateralUnitsAfter * r.pxAt(o.ts),
    debtUsdAfter: o.debtAfter,
  };
}

/**
 * Run the engine and the incumbents with no explanation layer. `estimate` builds on it; the cross-check test calls it.
 * @param {EstimateInput} input
 */
export function simulate(input) {
  const r = resolveInput(input);
  const run = runMembrane(r);
  const inc = runIncumbents(r);
  return { resolved: r, run, incumbent: inc };
}

// =====================================================================================================================
// Explanations: `why` steps and conclusions (claim / how / evidence / refute / scope)
// =====================================================================================================================

/** @param {number|null} t @param {number|null} anchorTs */
export function fmtT(t, anchorTs = null) {
  if (t === null || t === undefined) return 'n/a';
  const sgn = t < 0 ? '−' : '';
  const a = Math.abs(t);
  const h = Math.floor(a / 3600);
  const m = Math.floor((a % 3600) / 60);
  const s = Math.round(a % 60);
  const pad = (x) => String(x).padStart(2, '0');
  const rel = h > 0 ? `${sgn}${h}h${pad(m)}m${pad(s)}s` : m > 0 ? `${sgn}${m}m${pad(s)}s` : `${sgn}${s}s`;
  if (anchorTs === null || anchorTs === undefined) return `t = ${rel}`;
  return `t = ${rel} (${new Date((anchorTs + t) * 1000).toISOString().replace('.000Z', 'Z')})`;
}

/** The code base; when the ask is not master's, the ask this run models instead, labelled not built (spec §14). */
function legText(r) {
  const base = r.returnLeg === 'carry' ? CODE_BASE.carry : CODE_BASE.master;
  if (r.askSizing === 'to_B') return `${base}, with the Step 1.5 recall ask sized down to B (D − B·C): the owner's direction of 2026-10-05 (OQ-18), not built`;
  if (r.askSizing === 'to_cure') return `${base}, with the Step 1.5 recall ask sized to the cure (recall_to_cure, spec §8.2): a counterfactual lower bound, not built`;
  return base;
}

/** Short name of the ask (ASK_SIZING). */
function askName(s) { return s === 'to_B' ? 'to-B ask' : s === 'to_cure' ? 'to-cure ask' : 'full-debt ask'; }

/** The status clause of a sized ask (spec §14: never today's behaviour). */
function askStatus(s) {
  return s === 'to_B' ? 'this ask is the owner\'s direction of 2026-10-05 (OQ-18), not built'
    : s === 'to_cure' ? 'this ask is the spec §8.2 counterfactual lower bound (recall_to_cure), not built' : 'this ask is master 32056e97 today';
}

/** Master's Step 1.5 rule, for the text of a run that models another ask. */
const MASTER_ASK_TEXT = 'Master 32056e97 asks every venue for min(retrievable, D − repaid): Step 1.5 runs with the repay target set to the whole debt (LiquidationEngine.sol:1314-1320, :1451-1454), and Step 2 narrows the target to "L down to B" only after the recall (:1748-1761, :2700-2737).';

/** What the engine asked at one call and why it is that amount (ASK_SIZING). */
function askClause(c, r) {
  if (r.askSizing === 'full_debt') return 'up to the whole debt';
  const tgt = c.recallTargetUsd;
  const whole = !(tgt < c.debtUsd);
  const what = r.askSizing === 'to_B'
    ? `the to-B ask: target D − B·C = ${fmtUsd(c.debtUsd)} − ${fmtLtv(r.B)} × ${fmtUsd(c.collateralUsd)} = ${fmtUsd(tgt)}, the debt a recall must repay to bring L down to B with C unchanged`
    : `the to-cure ask: target ${fmtUsd(tgt)} = R_cure ${fmtUsd(c.rCureUsd)} + ${fmtUsd(tgt - c.rCureUsd)} for the cure lane's fees, sized so a full delivery lands the position at M after them`;
  const capped = c.probeUsd !== null && c.probeUsd !== undefined && c.askUsd < tgt * (1 - 1e-12);
  return what + (whole ? ' (here the whole debt)' : `, not the whole debt ${fmtUsd(c.debtUsd)}`) +
    (capped ? `; the probe ${fmtUsd(c.probeUsd)} is below the target, so the ask is the probe, the ask the full-debt rule would send from this state` : '');
}

function feeRateOf(c) {
  const v = c.vault;
  if (!v || !(v.converted > 0)) return null;
  return v.transmuterFee / v.converted;
}

function lineText(r) {
  const cls = r.windowClass === 'no_delay' ? 'no-delay class' : r.windowClass === 'delayed_optin_instant' ? 'delayed class in opt-in instant mode'
    : `delayed class (w = ${r.cfg.w}, T = M·(1 + w) = ${fmtLtv(r.T)}, an 8 h timer of ${r.cfg.delayS} s)`;
  return `M = ${fmtLtv(r.cfg.M)}, ${cls}, B = M − ${r.cfg.gap} = ${fmtLtv(r.B)}`;
}

function scopeText(r, extra) {
  const parts = [
    `Code base: ${legText(r)}`,
    r.P > 0
      ? `one position; the CuratorVault holds only this position's principal ${fmtUsd(r.P)} (no other depositor, lender or breached position draws on it)` +
        (r.venue.share < 1 ? `, and other withdrawers take ${fmtPct(1 - r.venue.share, 0)} of the venue's liquidity in each block before this call` : '')
      : 'one position with no recall venue (P = 0: the liquidation path alone)',
    'debt is flat inside the event (the engine accrues no interest)',
    `the sell wall clears at ${r.sale.desc} below the market price (a model, not an order book; LiqQueue bids are 0 before launch, spec §3.5)`,
    ...(r.P > 0 ? [`the venue liquidity is ${r.venue.desc}`] : []),
    'the event is a scenario, not a probability',
  ];
  // spec §14 (§3.1, B12): the autonomous class inside its onboarding window
  if (r.windowClass === 'delayed_w95') parts.push('delayed_w95 is an autonomous listing; inside its 90-day onboarding window (M ≤ 0.40) owner Ruling E (DFK-14) removes the delay (not built), so the 8 h timer here is today\'s code, not a promised window, and while w = 0.95 the keeper gets only the stipend below T on master (B12)');
  if (extra) parts.push(extra);
  return parts.join('; ') + '.';
}

function probeText(c) {
  const p = c.probe;
  if (!p) return c.probeUsd === null ? 'the probe reverted' : `the probe read ${fmtUsd(c.probeUsd)}`;
  const e = p.entries[0];
  const venue = e ? `${fmtUsd(e.venueLiquidProbe)} venue view` : '';
  const g = e ? `${fmtUsd(e.usdcIdle)} DV idle USDC + ${fmtUsd(e.cdtBuffer)} DV CDT buffer + ${venue}` : fmtUsd(p.depositLiquid);
  const cv = p.cvIdle > 0 ? ` + ${fmtUsd(p.cvIdle)} CuratorVault idle` : '';
  return `the probe (retrievableCdt) read ${fmtUsd(p.value)} = min(principal ${fmtUsd(p.principal)}, ${fmtUsd(p.cvCdtBuffer)} vault CDT buffer + 0.95 × (${g}${cv}))`;
}

function vaultFlowText(c, r) {
  const v = c.vault;
  if (!v) return c.probeUsd === 0 ? 'the probe read $0, so the engine skipped the vault (0 retrievable: no ask, no ban; LiquidationEngine.sol:1445-1448)' : 'no venue was asked';
  const bits = [];
  if (v.fromCvCdtBuffer > 0) bits.push(`${fmtUsd(v.fromCvCdtBuffer)} from the vault's CDT buffer`);
  if (v.cvIdleUsed > 0) bits.push(`${fmtUsd(v.cvIdleUsed)} vault idle USDC`);
  bits.push(`${fmtUsd(v.dvIdleUsed)} DV idle USDC`);
  bits.push(`${fmtUsd(v.venuePaid)} from the external venue` + (v.venueOverAskReverted ? ` (the DV asked the venue for ${fmtUsd(v.venueRequested)}, more than it could pay, so the all-or-nothing withdraw paid $0: B1)` : ''));
  let s = `the vault gathered ${bits.join(', ')}`;
  if (v.strandedDvCdt > 0) s += `; the DV paid ${fmtUsd(v.strandedDvCdt)} of the ask from its CDT buffer, which the USDC vault does not credit (stranded, B7)`;
  if (v.converted > 0) {
    s += r.returnLeg === 'master'
      ? `; the Transmuter converted ${fmtUsd(v.converted)} at a ${fmtPct(feeRateOf(c))} fee (${fmtUsd(v.transmuterFee)}), so E = ${fmtUsd(c.committedRecallUsd || c.recallPulledUsd)}`
      : `; the carry return leg converted ${fmtUsd(v.converted)} fee-free, so E = ${fmtUsd(c.committedRecallUsd || c.recallPulledUsd)}`;
  }
  if (v.conversionFailure) s += `; the conversion failed (${v.conversionFailure})`;
  return s;
}

function feeText(f) {
  if (!f) return 'no fee';
  return `keeper ramp ${fmtUsd(f.keeperRampUsd)} (${fmtPct(f.rampRate)} of the ${fmtUsd(f.baseUsd)} fee base, ramp measured from ${fmtLtv(f.rampRef)}) + stipend ${fmtUsd(f.stipendUsd)} + protocol ${fmtUsd(f.protocolUsd)} = ${fmtUsd(f.fromCollateralUsd)} from collateral` + (f.feeCapHit ? ' (the fee cap fired)' : '');
}

function describeCall(c, r) {
  const T = fmtT(c.t, r.anchorTs);
  const who = c.sender === 'keeper' ? `keeper call (${c.reason})` : `mid-window call (${c.reason}; sent by the borrower or a bot, since no keeper is paid for it)`;
  const head = `${T}: ${who} at L = ${fmtLtv(c.ltv)} (C ${fmtUsd(c.collateralUsd)}, D ${fmtUsd(c.debtUsd)}, R_cure ${fmtUsd(c.rCureUsd)}).`;
  let recall;
  if (c.askUsd > 0) recall = ` Recall: ${probeText(c)}; the engine asked ${fmtUsd(c.askUsd)} (${askClause(c, r)}); ${vaultFlowText(c, r)}. L′ = ${fmtLtv(c.ltvPostRecall)}.`;
  else if (c.probeUsd !== null && c.probeUsd !== undefined) recall = ` Recall: ${probeText(c)}; ${vaultFlowText(c, r)}. L′ = L.`;
  else recall = ' No recall venue (P = 0).';
  let tail = '';
  switch (c.kind) {
    case 'cure': tail = ` L′ ≤ M: the recall-only lane cures; nothing is sold; ${feeText(c.fees)}; landing LTV ${fmtLtv(c.landingLtv)}.`; break;
    case 'arm': tail = ` L′ ≤ T = ${fmtLtv(r.T)} and no cure: the call arms the timer (nothing sold, no fee); the recall ${fmtUsd(c.committedRecallUsd)} commits.`; break;
    case 'timer_active': tail = ` No cure and L′ ≤ T inside the window: the call reverts TimerActive and its recall ${fmtUsd(c.rolledBackUsd)} rolls back (LiquidationEngine.sol:1690; Cdp.sol:2370).`; break;
    case 'sell': tail = ` L′ > M (${c.lane}): sale target ${fmtUsd(c.repayTargetUsd)}, X = ${fmtUsd(c.X)} sold (consistent form ${fmtUsd(c.Xconsistent)}) at ${fmtPct(c.sale ? c.sale.discount : 0)} below market (cost ${fmtUsd(c.liqDiscountUsd)}); ${feeText(c.fees)}; landing LTV ${fmtLtv(c.landingLtv)}.`; break;
    case 'full_close': tail = ` The call sells all the collateral (sale target ${fmtUsd(c.repayTargetUsd)}); ${feeText(c.fees)}; bad debt ${fmtUsd(c.badDebtUsd)}.`; break;
    case 'raised_ltv_revert': tail = ` The ${c.lane === 'recall_only' ? 'cure' : 'sale'} would raise D/C from ${fmtLtv(c.monotone.pre)} to ${fmtLtv(c.monotone.post)}: the call reverts LiquidationRaisedLtv (Cdp.sol:2494-2499)${c.rolledBackUsd > 0 ? ` and its recall ${fmtUsd(c.rolledBackUsd)} rolls back` : ''}.`; break;
    case 'sale_revert': tail = ' The sell wall refused the swap (no try/catch, Cdp.sol:5321): the call reverts and its recall rolls back.'; break;
    default: tail = ` Outcome: ${c.kind}.`;
  }
  return head + recall + tail;
}

function summaryOf(r, run) { return summarize(r, run); }

/** Run the same input with changes; return the summary (no explanations). */
function counterfactual(input, change) {
  const inp = { ...input, ...change(input) };
  const r = resolveInput(inp);
  const run = runMembrane(r);
  return { summary: summaryOf(r, run), calls: run.calls.map((c) => compactCall(c, r)) };
}

/**
 * Re-run one sent call as a dry run from the state it met, with the vault replaced by a venue that delivers a fixed
 * amount (0: no recall) and, optionally, a sell wall that never refuses. Nothing is committed. Used to state what a
 * shortfall would have done (sell, lock, refusal, arm) from a run instead of from an assumption.
 * @param {ReturnType<typeof resolveInput>} r @param {Object} c a compact call @param {number} deliverUsd
 * @param {{noRefusal?: boolean}} [opts]
 */
function rerunCall(r, c, deliverUsd, opts = {}) {
  const tick = r.ticks.find((t) => t.ts === c.t);
  if (!tick) return null;
  const fixed = {
    lastProbe: null, lastPull: null,
    probe() { return deliverUsd; },
    pull(_block, _owner, send) { return { delivered: Math.min(send, deliverUsd), strandedCdt: 0, transmuterFee: 0, reverted: false }; },
    commit() {}, rollback() {},
  };
  const state = { owner: OWNER, collateralUnits: c.collateralUsd / tick.collateralPx, debtUsd: c.debtUsd, deployedTo: deliverUsd > 0 ? [VAULT_ID] : [],
    timerStartTs: c.timer ? c.timer.before : null, bans: new Map(), closed: false };
  const sale = { discount: opts.noRefusal ? (_block, usd) => r.sale.discountAt(usd) : (block, usd) => r.sale.saleDiscount(r.tsOf(block), usd) };
  return liquidateCall(state, tick, r.cfg, new Map(deliverUsd > 0 ? [[VAULT_ID, fixed]] : []), sale, { dryRun: true });
}

/** One plain clause for what a (re-run) call outcome does. */
function altText(o) {
  if (!o) return 'could not be re-run (the call tick is not on the clock)';
  switch (o.kind) {
    case 'cure': return `still cures (landing LTV ${fmtLtv(o.landingLtv)})`;
    case 'sell': return `sells X = ${fmtUsd(o.X)} (${o.lane}; fees ${fmtUsd(o.fees ? o.fees.totalUsd : 0)} from collateral, landing LTV ${fmtLtv(o.landingLtv)})`;
    case 'full_close': return `closes the position in full (X = ${fmtUsd(o.X)}, bad debt ${fmtUsd(o.badDebtUsd)})`;
    case 'raised_ltv_revert': return `reverts LiquidationRaisedLtv (D/C ${fmtLtv(o.monotone.pre)} → ${fmtLtv(o.monotone.post)}): the position locks and nothing is sold`;
    case 'sale_revert': return 'reverts: the sell wall refuses the swap (Cdp.sol:5321)';
    case 'arm': return 'arms the timer (nothing sold)';
    case 'timer_active': return 'reverts TimerActive (nothing sold)';
    default: return `ends as ${o.kind}`;
  }
}

/** An LTV printed with enough decimals to differ from `ref` when it does (0.9600157 against 0.96, not 0.9600). */
function fmtLtvVs(x, ref) {
  if (x === null || x === undefined || !Number.isFinite(x) || x === ref) return fmtLtv(x);
  for (let dp = 4; dp <= 12; dp++) if (x.toFixed(dp) !== ref.toFixed(dp)) return x.toFixed(dp);
  return x.toFixed(12);
}

/** The class name a reader can check against WINDOW_CLASSES. */
function classText(r) {
  return r.windowClass === 'no_delay' ? 'the no-delay class' : r.windowClass === 'delayed_optin_instant' ? 'the delayed class in opt-in instant mode'
    : `the delayed class (w = ${r.cfg.w})`;
}

/**
 * The lowest incumbent HF over the path with the debt accrued at incumbent.borrowAprPct (the rule liquidators' own
 * accrual), and the oracle ratio that would make HF < 1 at the start and at the horizon.
 */
function incumbentHf(r, threshold, steps) {
  let debt = r.D;
  let last = null;
  let min = Infinity;
  let at = null;
  let debtAt = r.D;
  for (const t of r.incumbentTicks) {
    if (last !== null) debt = accrue(debt, last, t.ts, steps);
    last = t.ts;
    const hf = (r.C * t.collateralPx * threshold) / debt;
    if (hf < min) { min = hf; at = t.ts; debtAt = debt; }
  }
  return { hf: min, ts: at, debtAtMin: debtAt, endDebt: debt, pxStart: r.D / (r.C * threshold), pxEnd: debt / (r.C * threshold) };
}

/** The highest sale discount at which this selling call still passes the monotone check (sale size fixed). */
function maxDiscountPassing(c, r) {
  if (!c.sale || !c.fees) return null;
  const px = r.pxAt(c.t);
  const units0 = c.collateralUsd / px;
  const unitsAfterFees = Math.max(0, units0 - c.fees.fromCollateralUsd / px);
  const cvPost = (unitsAfterFees - c.sale.unitsSold) * px;
  const dpost = c.debtUsd - c.recallPulledUsd;
  const realizedMin = dpost - (c.debtUsd * cvPost) / c.collateralUsd;
  if (!(c.sale.soldMarketUsd > 0)) return null;
  const d = 1 - realizedMin / c.sale.soldMarketUsd;
  return d >= 0 && d < 1 ? d : null;
}

function cOut(id, claim, how, evidence, refute, scope) { return { id, claim, how, evidence, refute, scope }; }

function buildConclusions(r, run, sum, calls, inc, cf) {
  const out = [];
  const M = r.cfg.M;
  const pxBreach = r.D / (M * r.C);
  const minPx = r.minPx;
  const maxL = r.D / (r.C * minPx);
  const scope = scopeText(r);

  // ---- start state ----
  if (r.L0 > r.B) {
    out.push(cOut('start_above_B',
      r.L0 > M ? `The position starts above its liquidation line: L0 = ${fmtLtv(r.L0)} > M = ${fmtLtv(M)}, so the first tick is a breach.`
        : `The position starts between B and M (L0 = ${fmtLtvVs(r.L0, M)}, B = ${fmtLtv(r.B)}, M = ${fmtLtv(M)}); master lets a borrower hold it, because B is not a borrow limit.`,
      `B = M − ${r.cfg.gap} is the restore target of a partial sale (BORROW_LTV_GAP, Constants.sol:39). It is not a borrow limit on master: increaseDebt and withdraw check D/C ≤ M (Cdp.sol:2008,1852; OQ-16), so a borrower can sit anywhere up to M and is liquidated on the first tick above it.`,
      `Input: C ${fmtUsd(r.C)}, D ${fmtUsd(r.D)}.`,
      'If Cdp.increaseDebt or Cdp.withdraw on master 32056e97 checked D/C ≤ B (they check D/C ≤ M at Cdp.sol:2008 and :1852), a borrower could not reach this start by borrowing or withdrawing (the borrow_limit_at_B counterfactual of spec §8.2 is that change; it is not built).',
      scope));
  }

  // ---- breach ----
  if (r.tBreach === null) {
    out.push(cOut('no_breach',
      `The position does not breach M = ${fmtLtv(M)} on this path, so no keeper call is made and nothing is recalled or sold.`,
      `A liquidation call passes the Cdp gate only while raw D/C > M at the Membrane oracle (CdpInternal.sol:323-330; Cdp.sol:2256-2352). Debt stays ${fmtUsd(r.D)}, so L rises only when the price falls: L(t) = D / (C × pxRatio(t)).`,
      `The lowest oracle ratio on the path is ${minPx.toFixed(6)}, so the highest LTV is ${fmtLtv(maxL)} ≤ M. The breach price is pxRatio* = D / (M × C) = ${pxBreach.toFixed(6)} (a ${fmtPct(1 - pxBreach)} fall from the start).`,
      `A path point below pxRatio ${pxBreach.toFixed(6)}, or interest that raises D above M × C × ${minPx.toFixed(6)} = ${fmtUsd(M * r.C * minPx)}, breaches.`,
      scope));
  } else {
    // Each breach before the first call, and how it ended (resolveInput breachWalk: the keeper cursor rule).
    const firstCall = calls[0] ?? null;
    const spans = r.breachSpans;
    const wicks = spans.filter((s) => s.kind === 'wick');
    const callSpan = spans.find((s) => s.kind === 'call') ?? null;
    const endSpan = spans.find((s) => s.kind === 'clock_end') ?? null;
    const kF = r.cfg.kFirstS;
    const lastT = r.ticks[r.ticks.length - 1].ts;
    const wickText = (w) => `the breach at ${fmtT(w.tBreach, r.anchorTs)} (L ${fmtLtv(w.ltvAtBreach)}) cleared at ${fmtT(w.tEnd, r.anchorTs)}, the first tick at or after t_breach + k_first, where L = ${fmtLtv(w.ltvAtEnd)} ≤ M`;
    const how = `L(t) = D / (C × pxRatio(t)) with D flat at ${fmtUsd(r.D)}. A breach starts at the first tick with L > M (spec §4.1). The keeper sends the first call at the first tick at or after t_breach + k_first (k_first = ${kF} s) if L > M still holds there; if L ≤ M at that tick the breach clears with no call (a recovered wick), and the next tick with L > M starts a new breach (spec §4.1; episode.ts KEEPER_RULES). A breach with no tick at or after t_breach + k_first before the clock ends gets no call: the clock ended, not the price.`;
    let claim;
    let evidence;
    let refute;
    if (firstCall && callSpan) {
      claim = `The position breaches M = ${fmtLtv(M)} at ${fmtT(callSpan.tBreach, r.anchorTs)}, and the first keeper call is at ${fmtT(firstCall.t, r.anchorTs)} (L = ${fmtLtvVs(firstCall.ltv, M)} > M).` +
        (wicks.length > 0 ? ` An earlier breach at ${fmtT(wicks[0].tBreach, r.anchorTs)} recovered before a keeper call (${wicks.length} recovered wick${wicks.length === 1 ? '' : 's'} before the first episode).` : '');
      evidence = `pxRatio at the episode breach ${r.pxAt(callSpan.tBreach).toFixed(6)} < the breach price ${pxBreach.toFixed(6)}; L = ${fmtLtvVs(callSpan.ltvAtBreach, M)}; calls[0] at ${fmtT(firstCall.t, r.anchorTs)}: L = ${fmtLtvVs(firstCall.ltv, M)}.` +
        (wicks.length > 0 ? ` Earlier: ${wicks.slice(0, 3).map(wickText).join('; ')}${wicks.length > 3 ? `; and ${wicks.length - 3} more` : ''}.` : '');
      refute = `If the oracle stayed at or above pxRatio ${pxBreach.toFixed(6)} at ${fmtT(callSpan.tBreach, r.anchorTs)}, there is no breach there; if L were ≤ M at ${fmtT(firstCall.t, r.anchorTs)}, that breach would clear with no call.`;
    } else if (wicks.length > 0) {
      const w = wicks[0];
      claim = `The position breaches M = ${fmtLtv(M)} at ${fmtT(w.tBreach, r.anchorTs)}, but the price recovers before a keeper call: at ${fmtT(w.tEnd, r.anchorTs)}, the first tick at or after t_breach + k_first, L = ${fmtLtv(w.ltvAtEnd)} ≤ M (a recovered wick), so no call is sent and nothing is recalled or sold.` +
        (wicks.length > 1 ? ` ${wicks.length} breaches recover this way.` : '') +
        (endSpan ? ` A later breach at ${fmtT(endSpan.tBreach, r.anchorTs)} gets no call because the clock ends first (the last tick is ${fmtT(lastT, r.anchorTs)}, before ${fmtT(endSpan.tBreach + kF, r.anchorTs)}).` : '');
      evidence = `${wicks.slice(0, 3).map(wickText).join('; ')}${wicks.length > 3 ? `; and ${wicks.length - 3} more` : ''}.`;
      refute = `If L at ${fmtT(w.tEnd, r.anchorTs)} were above M (an oracle ratio below ${pxBreach.toFixed(6)} there), the keeper would call at that tick.` +
        (endSpan ? ` A tick at or after ${fmtT(endSpan.tBreach + kF, r.anchorTs)} (clock.tickS > 0 or a longer clock.horizonS) with L > M would get a call.` : '');
    } else {
      const s = endSpan;
      claim = `The position breaches M = ${fmtLtv(M)} at ${fmtT(s.tBreach, r.anchorTs)}, but the run has no tick at or after t_breach + k_first = ${fmtT(s.tBreach + kF, r.anchorTs)} (the last tick is ${fmtT(lastT, r.anchorTs)}), so no keeper call is evaluated: the clock ends, not the price. L is still ${fmtLtv(s.ltvAtEnd)} > M at the last tick.`;
      evidence = `Clock: tickS ${r.tickS}${r.tickS === 0 ? ' (the path points only)' : ''}, horizon ${r.horizonS} s, ${r.ticks.length} ticks; pxRatio at the breach ${r.pxAt(s.tBreach).toFixed(6)} < the breach price ${pxBreach.toFixed(6)}.`;
      refute = `Re-run with clock.tickS > 0 or clock.horizonS ≥ ${s.tBreach + kF}: a tick at ${fmtT(s.tBreach + kF, r.anchorTs)} with L > M gets the first call. If L ≤ M there, the breach was a recovered wick instead.`;
    }
    out.push(cOut('breach', claim, how, evidence, refute, scope));
  }

  // ---- first episode ----
  const ep0 = run.episodes[0] ?? null;
  if (ep0) {
    const epCalls = calls.filter((c) => c.episode === 0);
    const last = epCalls[epCalls.length - 1];
    const firstC = epCalls[0];
    const armC = epCalls.find((c) => c.kind === 'arm') ?? null;
    const mid = epCalls.filter((c) => c.sender === 'borrower_or_bot');
    const locks = epCalls.filter((c) => c.kind === 'raised_ltv_revert');
    const midText = mid.length > 0
      ? ` ${mid.length} mid-window call(s) reverted TimerActive; the largest recall they rolled back is ${fmtUsd(ep0.rolledBackUsd)}. On today's code a mid-window partial recall is rolled back; a committed partial recall is an owner-proposed change that is not built (OQ-2).`
      : '';
    if (ep0.outcome === 'cure') {
      const c = last;
      const need = c.rCureUsd;
      const f = feeRateOf(c);
      const zv = cf.zeroVenue ? cf.zeroVenue.summary : null;
      const idle = c.vault ? c.vault.dvIdleUsed : 0;
      const usdcNeed = r.returnLeg === 'master' && f !== null ? need / (1 - f) : need;
      const feeC = c.fees ? c.fees.fromCollateralUsd : 0;
      const landsAbove = c.landingLtv !== null && c.landingLtv > M;
      const nextEp = run.episodes[1] ?? null;
      const nextText = nextEp
        ? `it re-breaches at ${fmtT(nextEp.tBreachTs, r.anchorTs)}, and that episode ends as ${nextEp.outcome === 'sale' ? `a sale of X = ${fmtUsd(nextEp.exposedUsd)}` : nextEp.outcome === 'full_close' ? `a full close (X = ${fmtUsd(nextEp.exposedUsd)}, bad debt ${fmtUsd(nextEp.badDebtUsd)})` : nextEp.outcome === 'cure' ? `another cure (E ${fmtUsd(nextEp.recalledUsd)})` : `${nextEp.outcome} at the horizon`} with fees ${fmtUsd(nextEp.keeperRampUsd + nextEp.stipendUsd + nextEp.protocolFeeUsd)} from collateral`
        : 'it stays above M with no further call before the horizon';
      // What a shortfall does: re-run this same call with the vault delivering just under R_cure, and $0.
      const shortE = need > 1 ? need - 1 : need / 2;
      const shortRun = rerunCall(r, c, shortE);
      const zeroRun = rerunCall(r, c, 0);
      const band = lockBandLtv(r.instant ? M : r.T, r.cfg.liqFee, r.cfg.rampCap);
      const ask = r.askSizing;
      // Under a sized ask (to_B, to_cure): the vault was asked for the whole target, or the probe capped the ask.
      const askedTarget = c.askUsd >= c.recallTargetUsd * (1 - 1e-12);
      // ... and whether the vault DELIVERED the ask: E = ask less the Transmuter fee on the converted USDC, unless the DV paid part
      // of it from its CDT buffer (stranded, B7) or its venue withdraw over-asked and paid $0 (B1). Then the shortfall, not the
      // fees, leaves L′ above the target's landing.
      const tmFeeC = c.vault ? c.vault.transmuterFee : 0;
      const shortUsd = c.vault ? c.askUsd - c.committedRecallUsd - tmFeeC : 0;
      const shortDelivered = ask !== 'full_debt' && askedTarget && c.vault !== null && shortUsd > Math.max(0.005, 1e-9 * c.askUsd) &&
        (c.vault.strandedDvCdt > 0 || c.vault.venueOverAskReverted);
      // The full-debt ask lands above B only when the vault fell short of it the same way (landingLabel's "above B" case):
      // then the position is lower than L0 but neither de-levered to near 0 nor restored to B.
      const shortFull = ask === 'full_debt' && c.vault !== null && c.landingLtv !== null && c.landingLtv > r.B * (1 + 1e-12) &&
        shortUsd > Math.max(0.005, 1e-9 * c.askUsd) && (c.vault.strandedDvCdt > 0 || c.vault.venueOverAskReverted);
      const shortCause = !c.vault ? '' : [
        c.vault.strandedDvCdt > 0 ? `the DeploymentVault paid ${fmtUsd(c.vault.strandedDvCdt)} of it from its CDT buffer, which the USDC vault does not credit (stranded, B7)` : '',
        c.vault.venueOverAskReverted ? `the DeploymentVault asked the external venue for ${fmtUsd(c.vault.venueRequested)}, more than it could pay, so the all-or-nothing withdraw paid $0 (B1)` : '',
      ].filter(Boolean).join('; and ');
      // the full-debt ask on the same input (counterfactuals.fullDebtAsk): its first landing, the comparison the text makes
      const fdLand = cf.fullDebtAsk ? cf.fullDebtAsk.summary.landingLtv : null;
      const fdText = fdLand === null || fdLand === undefined ? ''
        : ` Master's full-debt ask on the same input lands at ${fmtLtvVs(fdLand, c.landingLtv)} (counterfactuals.fullDebtAsk)` +
          (c.landingLtv !== null && Math.abs(fdLand - c.landingLtv) < 1e-6 ? ', the same landing: here the ask size does not change where the position lands.' : '.');
      const shortText = shortDelivered
        ? `the vault delivered E = ${fmtUsd(c.committedRecallUsd)} of the ${fmtUsd(c.askUsd)} ${askName(ask)}${tmFeeC > 0 ? ` (${fmtUsd(tmFeeC)} of the gap is the Transmuter fee)` : ''}, because ${shortCause}; that ${fmtUsd(shortUsd)} shortfall, not the fees, leaves L′ = ${fmtLtv(c.ltvPostRecall)} above ${ask === 'to_B' ? `B = ${fmtLtv(r.B)}` : 'the to-cure target'}`
        : '';
      const shortFullText = shortFull
        ? `the vault delivered E = ${fmtUsd(c.committedRecallUsd)} of the ${fmtUsd(c.askUsd)} full-debt ask${tmFeeC > 0 ? ` (${fmtUsd(tmFeeC)} of the gap is the Transmuter fee)` : ''}, because ${shortCause}`
        : '';
      const landingText = ask === 'full_debt'
        ? (shortFull
          ? `, and it left the position at LTV ${fmtLtvVs(c.landingLtv, r.B)} (from ${fmtLtv(c.ltv)} at the call; L0 ${fmtLtv(r.L0)}), above B = ${fmtLtv(r.B)}: ${shortFullText}.`
          : c.landingLtv < r.L0 ? `, and it de-levered the position to LTV ${fmtLtvVs(c.landingLtv, r.L0)} (from L0 ${fmtLtv(r.L0)}).` : `, and it left the position at LTV ${fmtLtvVs(c.landingLtv, r.L0)}, above its start L0 ${fmtLtv(r.L0)}: the vault could deliver only ${fmtUsd(c.committedRecallUsd)}.`)
        : !askedTarget
          ? `, and it left the position at LTV ${fmtLtvVs(c.landingLtv, M)}: the probe capped the ${askName(ask)} at ${fmtUsd(c.askUsd)} of its ${fmtUsd(c.recallTargetUsd)} target.`
          : shortDelivered
            ? `, and it left the position at LTV ${fmtLtvVs(c.landingLtv, ask === 'to_B' ? r.B : M)}: ${shortText}.${fdText}`
            : ask === 'to_B'
              ? `, and it brought the position to LTV ${fmtLtvVs(c.landingLtv, r.B)}, B = ${fmtLtv(r.B)} plus the fees: the to-B ask (the owner's direction of 2026-10-05, OQ-18; not built) stops at D − B·C = ${fmtUsd(c.recallTargetUsd)}, not at the whole debt ${fmtUsd(c.debtUsd)}.${fdText}`
              : `, and it left the position at LTV ${fmtLtvVs(c.landingLtv, M)} against M = ${fmtLtv(M)}: the to-cure ask (a counterfactual, not built) is the least recall that lands at M after the cure's fees, ${fmtUsd(c.recallTargetUsd)} of the ${fmtUsd(c.debtUsd)} debt.`;
      const step1 = ask === 'full_debt'
        ? `1) Step 1.5 asks the CuratorVault for up to the whole debt, not for R_cure: ask = min(probe, D) (LiquidationEngine.sol:1314-1320, :1451-1454); here ${probeText(c)} (CuratorVault.sol:1398-1404, :1525-1556; a DV's maxWithdraw counts its CDT buffer, DeploymentVaultBase.sol:452-457), so the ask was ${fmtUsd(c.askUsd)}.`
        : `1) Step 1.5 asks the CuratorVault for min(probe, target) (LiquidationEngine.sol:1451-1454) with ${askClause(c, r)}; master's target is the whole debt (:1314-1320), and ${askStatus(ask)}; here ${probeText(c)} (CuratorVault.sol:1398-1404, :1525-1556; a DV's maxWithdraw counts its CDT buffer, DeploymentVaultBase.sol:452-457), so the ask was ${fmtUsd(c.askUsd)}.`;
      const step5sized = ask === 'to_B'
        ? (shortDelivered
          ? `5) The to-B ask stops at D − B·C = ${fmtUsd(c.recallTargetUsd)}, but ${shortText}; the cure's fees then leave collateral and the position lands at ${fmtLtvVs(c.landingLtv, r.B)}.${fdText} Master's full-debt ask would have asked for up to ${fmtUsd(c.debtUsd)} from this state.`
          : `5) The to-B ask stops at D − B·C, so the recall alone puts L′ at ${fmtLtvVs(c.ltvPostRecall, r.B)}` +
            (!askedTarget ? ` (the probe capped the ask below the target)` : c.ltvPostRecall > r.B * (1 + 1e-12) && tmFeeC > 0 ? ` (above B = ${fmtLtv(r.B)} by the ${fmtUsd(tmFeeC)} Transmuter fee: the vault converts USDC at a fee and the ask is pre-fee, OQ-18 (a) open)` : ` (B = ${fmtLtv(r.B)})`) +
            `; the cure's fees then leave collateral and the position lands at ${fmtLtvVs(c.landingLtv, r.B)} = B·C/(C − fees) when the ask is delivered: about B on a large position, above M once the fees exceed C(M − B)/M.${fdText} Master's full-debt ask would have asked for up to ${fmtUsd(c.debtUsd)} from this state.`)
        : `5) The to-cure ask stops at the least recall that lands at M after the cure's fees (sized in CDT before the Transmuter fee): L′ = ${fmtLtvVs(c.ltvPostRecall, M)}` + (shortDelivered ? `, because ${shortText}` : '') +
          `, and after the fees the position lands at ${fmtLtvVs(c.landingLtv, M)} against M = ${fmtLtv(M)}${c.landingLtv !== null && c.landingLtv >= M * 0.99 ? (1 - c.landingLtv / M < 5e-6 ? ', so any further price fall breaches again' : `, so a price fall of more than ${fmtPct(1 - c.landingLtv / M, 3)} breaches again`) : ''}. Master's full-debt ask would have asked for up to ${fmtUsd(c.debtUsd)} from this state.`;
      out.push(cOut('cure',
        landsAbove
          ? `The recall-only lane committed at ${fmtT(c.t, r.anchorTs)}: the vault delivered E = ${fmtUsd(c.committedRecallUsd)}, at least the cure need R_cure = ${fmtUsd(need)}, so this call sold $0 (X = $0 at this call). But its ${fmtUsd(feeC)} of keeper and protocol fees left the collateral, and the landing LTV ${fmtLtvVs(c.landingLtv, M)} is above M = ${fmtLtv(M)}: ${nextText}.`
          : `Recall cured the position at ${fmtT(c.t, r.anchorTs)}: the vault delivered E = ${fmtUsd(c.committedRecallUsd)}, at least the cure need R_cure = ${fmtUsd(need)}, so Membrane sold $0 of collateral (X = $0). The cure still paid ${fmtUsd(feeC)} of keeper and protocol fees from collateral` +
            (c.vault && c.vault.transmuterFee > 0 ? ` and ${fmtUsd(c.vault.transmuterFee)} of Transmuter fee` : '') + landingText,
        [
          step1,
          `2) repayUserDebt fills the ask from the vault's CDT buffer, then its idle USDC, then the DV (idle first, then the venue, then the DV's CDT buffer) (CuratorVault.sol:1568-1700; DeploymentVaultBase._payout :729-756): ${vaultFlowText(c, r)}.`,
          `3) L′ = (D − E)/C = ${fmtLtv(c.ltvPostRecall)} ≤ M = ${fmtLtv(M)}, so the recall-only lane commits the recall, clears any timer and seizes nothing else (LiquidationEngine.sol:1603-1657).`,
          `4) The lane still pays the keeper and the protocol from collateral on the fee base min(R_liq at the pre-recall LTV, E) (LiquidationEngine.sol:1645-1656; ramp :1821-1835, measured from M): ${feeText(c.fees)}.`,
          landsAbove
            ? `5) The lane's test is D − E ≤ M·C before fees (LiquidationEngine.sol:1603); the fees then leave collateral, so the landing LTV (D − E)/(C − fees) = ${fmtLtvVs(c.landingLtv, M)} is above M because the cure margin E − R_cure = ${fmtUsd(c.cureMarginUsd)} is below M × fees = ${fmtUsd(M * feeC)}.`
            : ask !== 'full_debt'
              ? step5sized
              : shortFull
                ? `5) Recall asks for up to the whole debt, but ${shortFullText}; the cure's fees then leave collateral and the position lands at ${fmtLtvVs(c.landingLtv, r.B)}, above B = ${fmtLtv(r.B)}: below the calling LTV ${fmtLtv(c.ltv)}, but neither de-levered to near 0 (what a delivered full-debt ask does) nor restored to B.`
              : c.landingLtv < r.L0
                ? `5) Recall pulls up to the whole debt, so a cured position is de-levered, not restored: landing LTV ${fmtLtvVs(c.landingLtv, r.L0)} against L0 ${fmtLtv(r.L0)}.`
                : `5) Recall asked for up to the whole debt but the vault delivered only ${fmtUsd(c.committedRecallUsd)}, so the position lands at ${fmtLtvVs(c.landingLtv, M)}, ${fmtPct(1 - c.landingLtv / M)} of price below a new breach of M.`,
        ].join(' '),
        `calls[${calls.indexOf(c)}]: C ${fmtUsd(c.collateralUsd)}, D ${fmtUsd(c.debtUsd)}, L ${fmtLtv(c.ltv)}, R_cure ${fmtUsd(need)}, ${ask !== 'full_debt' ? `${askName(ask)} target ${fmtUsd(c.recallTargetUsd)}, ` : ''}probe ${fmtUsd(c.probeUsd)}, ask ${fmtUsd(c.askUsd)}, E ${fmtUsd(c.committedRecallUsd)}, cure margin ${fmtUsd(c.cureMarginUsd)}, fees from collateral ${fmtUsd(feeC)}, landing LTV ${fmtLtvVs(c.landingLtv, M)}; venue liquidity for Membrane at the call ${fmtUsd(c.venueLiquidUsd)}.` + midText,
        `If the vault had delivered less than ${fmtUsd(need)} at this call, it would not cure` + (r.returnLeg === 'master' && f !== null ? ` (on master: less than ${fmtUsd(usdcNeed)} of USDC gathered before the ${fmtPct(f)} Transmuter fee)` : '') +
          `. Re-running this call from the same state (a dry run) with the vault delivering ${fmtUsd(shortE)}, just under R_cure, it ${altText(shortRun)}; delivering $0, it ${altText(zeroRun)}` +
          (zeroRun && zeroRun.kind === 'raised_ltv_revert' ? ` (L ${fmtLtv(c.ltv)} is above the lock band ${fmtLtv(band)}, where with E = 0 the fees per repaid dollar exceed 1/L − 1)` : '') +
          `. If either re-run cured, this claim is refuted. The DV paid its idle USDC first: ${fmtUsd(idle)} here, ` +
          (!(usdcNeed > 0) ? `against a cure need of ${fmtUsd(usdcNeed)}` : idle >= usdcNeed ? `${(idle / usdcNeed).toFixed(1)}× the USDC the cure needed` : `short of the ${fmtUsd(usdcNeed)} the cure needed`) +
          (zv ? `. Counterfactual run with the external venue at $0 (same buffers, same path): ${zv.outcome === 'cured'
            ? `it still cures (E ${fmtUsd(zv.recalledUsd)}, landing LTV ${fmtLtv(zv.landingLtv)}), so the cure does not need the external venue; the venue decides only how far the recall de-levers the position and how large the fees are`
            : `${zv.outcome}: X = ${fmtUsd(zv.exposedUsd)} sold, fees ${fmtUsd(zv.fees.fromCollateralUsd)}, so the cure needed the external venue`}.` : '.'),
        scope));
    } else if (ep0.outcome === 'sale' || ep0.outcome === 'full_close') {
      const c = epCalls.find((k) => k.kind === 'sell' || k.kind === 'full_close');
      const dStar = maxDiscountPassing(c, r);
      const prior = epCalls.slice(0, epCalls.indexOf(c));
      const priorText = prior.length > 0
        ? `; ${prior.length === 1 ? 'the earlier call' : `the ${prior.length} earlier calls`} (${prior.map((k) => `${fmtT(k.t, r.anchorTs)} ${k.kind}${k.revertReason ? ` ${k.revertReason}` : ''}`).join(', ')}) did not sell`
        : '';
      const via = r.instant ? `in ${classText(r)}, which sells in the call that finds no cure: here ${c.reason === 'first' ? 'the first call' : `a ${c.reason} call`}${priorText}`
        : c.lane === 'Immediate' ? `because L′ > T = ${fmtLtv(r.T)}, so the delayed class sells at once (Immediate)`
          : c.lane === 'DelayExpired' ? `at the expiry call; the first call armed the timer at ${fmtT(armC ? armC.t : null, r.anchorTs)}`
            : c.lane === 'BrokeWindow' ? `because L′ broke above T = ${fmtLtv(r.T)} inside the window armed at ${fmtT(armC ? armC.t : null, r.anchorTs)}` : c.lane;
      const lockText = locks.length > 0 ? ` Before this sale, ${locks.length} call(s) reverted LiquidationRaisedLtv (the monotone check, Cdp.sol:2494-2499).` : '';
      out.push(cOut(ep0.outcome === 'sale' ? 'sale' : 'full_close',
        (ep0.outcome === 'sale'
          ? `Recall did not reach the cure need, so Membrane sold collateral at ${fmtT(c.t, r.anchorTs)} (${via}): X = ${fmtUsd(c.X)} of debt repaid by selling collateral (consistent form ${fmtUsd(c.Xconsistent)}), with recall E = ${fmtUsd(c.committedRecallUsd)}, fees ${fmtUsd(c.fees ? c.fees.fromCollateralUsd : 0)} from collateral and a sale discount cost of ${fmtUsd(c.liqDiscountUsd)}.`
          : `Membrane sold all the collateral at ${fmtT(c.t, r.anchorTs)} (a full close; ${via}): X = ${fmtUsd(c.X)}, recall E = ${fmtUsd(c.committedRecallUsd)}, fees ${fmtUsd(c.fees ? c.fees.fromCollateralUsd : 0)}, bad debt ${fmtUsd(c.badDebtUsd)}.`),
        [
          `1) ${c.probeUsd !== null && c.probeUsd !== undefined
            ? (r.askSizing === 'full_debt'
              ? `Recall asked for up to the whole debt (LiquidationEngine.sol:1314-1320); ${probeText(c)}; ${vaultFlowText(c, r)}.`
              : `Recall asked for min(probe, target) with ${askClause(c, r)}; master's target is the whole debt (LiquidationEngine.sol:1314-1320), and ${askStatus(r.askSizing)}; ${probeText(c)}; ${vaultFlowText(c, r)}.`)
            : 'No recall venue (P = 0): E = 0.'}`,
          `2) L′ = (D − E)/C = ${fmtLtv(c.ltvPostRecall)} > M = ${fmtLtv(M)}: E < R_cure = ${fmtUsd(c.rCureUsd)}, so there is no cure lane (LiquidationEngine.sol:1603-1657). ${r.instant ? `In instant mode (${classText(r)}) a call that finds no cure sells at once; this sale is ${c.reason === 'first' ? 'the first call' : `a ${c.reason} call at ${fmtT(c.t, r.anchorTs)}${priorText}`}.` : c.lane === 'Immediate' ? `L′ > T = ${fmtLtv(r.T)}, so the delayed class sells at once (Immediate, :1692-1703).` : c.lane === 'DelayExpired' ? `The timer expired (t ≥ t_arm + W = ${fmtT((armC ? armC.t : 0) + r.cfg.delayS, r.anchorTs)}) and the expiry call sells (DelayExpired, :1590-1596).` : `L′ rose above T = ${fmtLtv(r.T)} inside the window: the call breaks the window and sells (BrokeWindow).`}`,
          ep0.outcome === 'sale'
            ? `3) The sale target keeps the pre-recall debt in the code form: target = D·(L′ − B)/(L′·(1 − B)) = ${fmtUsd(c.repayTargetUsd)} with B = ${fmtLtv(r.B)} (LiquidationEngine.sol:1758-1761, :2663-2737; then the ${fmtUsd(r.dMin)} minimum), and X = target − E (spec §4.3). B is the sale's restore target, not a borrow limit on master (OQ-16).`
            : `3) At L′ ≥ 1 (or when fees and the sale exhaust the collateral) the target is the whole debt (LiquidationEngine.sol:2673-2690); fees leave first (:1922-1928); the sale takes what is left (:2275); collateral at or below $1 closes the position and the residual debt is bad debt (Cdp.sol:2428-2436).`,
          `4) Fees on min(target, C): ${feeText(c.fees)} (LiquidationEngine.sol:1781-1955; ramp measured from ${r.instant ? 'M in instant mode' : 'T in delayed mode, so 0 after expiry inside the band'}).`,
          c.kind === 'full_close'
            ? `5) The sell wall sold at ${fmtPct(c.sale ? c.sale.discount : 0)} below the market price (spec §3.5); the collateral left after the call is at or below $1, so the position closes and the call skips the monotone check (Cdp.sol:2428-2436); the debt the sale did not repay, ${fmtUsd(c.badDebtUsd)}, is bad debt.`
            : `5) The sell wall sold at ${fmtPct(c.sale ? c.sale.discount : 0)} below the market price (spec §3.5); post-call D/C ${fmtLtv(c.monotone.post)} ≤ pre-call ${fmtLtv(c.monotone.pre)}, so the monotone check passes (Cdp.sol:2474-2500).`,
        ].join(' '),
        `calls[${calls.indexOf(c)}]: C ${fmtUsd(c.collateralUsd)}, D ${fmtUsd(c.debtUsd)}, L ${fmtLtv(c.ltv)}, R_cure ${fmtUsd(c.rCureUsd)}, E ${fmtUsd(c.committedRecallUsd)}, L′ ${fmtLtv(c.ltvPostRecall)}, target ${fmtUsd(c.repayTargetUsd)}, X ${fmtUsd(c.X)}, landing LTV ${fmtLtv(c.landingLtv)}; venue liquidity for Membrane at the call ${fmtUsd(c.venueLiquidUsd)}.` + midText + lockText,
        `If E had reached R_cure = ${fmtUsd(c.rCureUsd)} at this call (${fmtUsd(Math.max(0, c.rCureUsd - c.recallPulledUsd))} more recall), it would cure and sell $0: X is a step function of E (spec §4.3).` +
          (dStar !== null ? ` If the sale discount were above ${fmtPct(dStar)} (the same sale size), post-call D/C would exceed pre-call D/C and the call would revert LiquidationRaisedLtv.` : '') +
          (cf.noRecall && r.P > 0 ? ` Counterfactual with no recall (P = 0): ${cf.noRecall.summary.outcome}, X = ${fmtUsd(cf.noRecall.summary.exposedUsd)}.` : ''),
        scope));
    } else {
      // open at the horizon: locked, armed, or refused
      const fsx = run.finalState;
      const recoveredAtEnd = fsx.ltv !== null && fsx.ltv <= M;
      /** The first tick after `fromT` where the final state's L ≤ M (nothing commits after the last call here). */
      const recoveryT = (fromT) => {
        if (!(fsx.collateralUnits > 0)) return null;
        for (const tk of r.ticks) if (tk.ts > fromT && fsx.debtUsd / (fsx.collateralUnits * tk.collateralPx) <= M) return tk.ts;
        return null;
      };
      const endText = (fromT) => {
        if (!recoveredAtEnd) return `the position is still above M at the horizon ${fmtT(r.horizonS, r.anchorTs)} (L ${fmtLtvVs(fsx.ltv, M)} > M ${fmtLtv(M)}, debt ${fmtUsd(fsx.debtUsd)})`;
        const tr = recoveryT(fromT);
        return `the position stayed liquidatable until the price recovered to L ≤ M at ${fmtT(tr, r.anchorTs)}, and it ends at L ${fmtLtv(fsx.ltv)} ≤ M (debt ${fmtUsd(fsx.debtUsd)})`;
      };
      const retryText = 'The keeper sends a retry only when a dry run of the call would commit (episode.ts KEEPER_RULES), so while every simulated call would revert the same way, no further call is sent.';
      const cureLocks = locks.filter((k) => k.lane === 'recall_only');
      const saleLocks = locks.filter((k) => k.lane !== 'recall_only');
      if (locks.length > 0 && saleLocks.length === 0) {
        // A recall-only cure that the monotone check reverted: its fee from collateral exceeds E/L.
        const c = cureLocks[0];
        const f = c.fees;
        const F = f ? f.fromCollateralUsd : 0;
        const eOverL = c.recallPulledUsd / c.ltv;
        // Under a sized ask the whole ask can be small in dollars: the to-B ask is pre-fee with no dMin floor (OQ-18 (a), (b)).
        const fdl = cf.fullDebtAsk ? cf.fullDebtAsk.summary : null;
        const sizedHow = r.askSizing === 'to_B'
          ? ` Under the to-B ask (the owner's direction of 2026-10-05, OQ-18; not built) the whole ask is D − B·C = ${fmtUsd(c.recallTargetUsd)} here; it adds no fee and has no dMin floor (OQ-18 (a), (b) open: a labelled modelling choice, not a ruling), so on a position this small the flat stipend alone can exceed E/L; master's full-debt ask asks for up to ${fmtUsd(c.debtUsd)} from the same state.`
          : r.askSizing === 'to_cure'
            ? ` Under the to-cure ask (spec §8.2, not built) the whole ask is ${fmtUsd(c.recallTargetUsd)}, sized to land at M after these same fees.`
            : '';
        out.push(cOut('monotone_lock',
          `The recall-only cure at ${fmtT(c.t, r.anchorTs)} reverted LiquidationRaisedLtv (${cureLocks.length} call(s)): the vault delivered E = ${fmtUsd(c.recallPulledUsd)} ≥ R_cure = ${fmtUsd(c.rCureUsd)}, but the cure's fee from collateral, ${fmtUsd(F)}, exceeds E/L = ${fmtUsd(eOverL)}, so D/C would rise; the recall rolled back, Membrane sold nothing (X = $0, fees $0), and ${endText(locks[locks.length - 1].t)}.`,
          `The cure lane commits the recall and takes its fee F = stipend + (ramp + liqFee) × base from collateral (LiquidationEngine.sol:1603-1657, :1645-1656). The monotone check (Cdp.sol:2474-2500) reverts when (D − E)/(C − F) > D/C, which holds exactly when F > E·C/D = E/L. The stipend is a flat ${fmtUsd(r.cfg.stipendUsd)} per call (LiquidationEngine.sol:447-448), so a cure whose E is close to R_cure and below about stipend × L reverts.${sizedHow} ${retryText}`,
          `calls[${calls.indexOf(c)}] at ${fmtT(c.t, r.anchorTs)}: lane recall_only, L ${fmtLtv(c.ltv)}, E ${fmtUsd(c.recallPulledUsd)}, R_cure ${fmtUsd(c.rCureUsd)}${r.askSizing !== 'full_debt' ? `, ${askName(r.askSizing)} target ${fmtUsd(c.recallTargetUsd)}` : ''}; F = ${feeText(f)}; E/L = ${fmtUsd(eOverL)}; D/C would go from ${fmtLtvVs(c.monotone.pre, c.monotone.post)} to ${fmtLtvVs(c.monotone.post, c.monotone.pre)}.`,
          `If F ≤ E/L at this call (for example with params.stipendUsd 0), the cure commits. ${cf.feeFree ? `Negative control: the same run with liqFee, stipend and keeper ramp set to 0 ends ${cf.feeFree.summary.outcome} (E ${fmtUsd(cf.feeFree.summary.recalledUsd)}, X ${fmtUsd(cf.feeFree.summary.exposedUsd)}); if it still locked, this conclusion would be refuted.` : ''}` +
            (fdl ? ` The same run with the full-debt ask (master 32056e97 today) ends ${fdl.outcome}: E ${fmtUsd(fdl.recalledUsd)}, X ${fmtUsd(fdl.exposedUsd)}, fees ${fmtUsd(fdl.fees.fromCollateralUsd)} from collateral.` : ''),
          scopeText(r, 'the monotone check exists on master only; the Carry branch has none (B18), and a carry line runs master\'s check')));
      } else if (locks.length > 0) {
        const c = saleLocks[0];
        const f = c.fees;
        const ff = cf.feeFree ? cf.feeFree.summary : null;
        const bound = c.X > 0 ? (1 + c.recallPulledUsd / c.X) / c.ltv - 1 : 1 / c.ltv - 1;
        const disc = c.sale ? c.sale.discount : 0;
        const stipShare = f && f.baseUsd > 0 ? f.stipendUsd / f.baseUsd : 0;
        const ref = r.instant ? M : r.T;
        const band = lockBandLtv(ref, r.cfg.liqFee, r.cfg.rampCap);
        const capFrom = r.cfg.rampCap < 1 ? ref / (1 - r.cfg.rampCap) : Infinity;
        const regime = band === 1 / (1 + r.cfg.liqFee) && band <= ref
          ? `1/(1 + liqFee), since the ramp is 0 at or below ref`
          : band === (1 + ref) / (2 + r.cfg.liqFee) ? '(1 + ref)/(2 + liqFee)'
            : `1/(1 + rampCap + liqFee), since the ramp is capped at ${fmtPct(r.cfg.rampCap, 0)} above L = ref/(1 − rampCap) = ${fmtLtv(capFrom)}`;
        out.push(cOut('monotone_lock',
          `Every sale attempt reverted LiquidationRaisedLtv (${saleLocks.length} call(s)${cureLocks.length ? `, and ${cureLocks.length} cure call(s)` : ''}), so Membrane sold nothing: X = $0, fees $0; ${endText(locks[locks.length - 1].t)}.`,
          `A call that raises D/C reverts and its recall rolls back with it (Cdp.sol:2474-2500, owner-ruled 2026-09-17). The sale takes fees and a discount from collateral for each dollar of debt it repays; that raises D/C when the haircut per repaid dollar exceeds (1 + E/X)/L − 1 (spec §3.2). The keeper ramp grows with L up to its cap (LiquidationEngine.sol:1821-1830, :440), so with E = 0 the ramp and liqFee alone reach the bound at L = ${fmtLtv(band)} (= ${regime}; ref = ${r.instant ? 'M' : 'T'} = ${fmtLtv(ref)}); the stipend and the sale discount lower that band further. Above it no partial sale commits until L ≥ 1, where the seize-all close skips the check (OQ-12). ${retryText}`,
          `calls[${calls.indexOf(c)}] at ${fmtT(c.t, r.anchorTs)}: L ${fmtLtv(c.ltv)}, E ${fmtUsd(c.recallPulledUsd)}, sale target ${fmtUsd(c.repayTargetUsd)}; haircut per repaid dollar = ramp ${fmtPct(f ? f.rampRate : 0)} + liqFee ${fmtPct(r.cfg.liqFee)} + stipend ${fmtPct(stipShare, 3)} + discount ${fmtPct(disc)} against a bound of ${fmtPct(bound)}; D/C would go from ${fmtLtv(c.monotone.pre)} to ${fmtLtv(c.monotone.post)}.`,
          `Negative control: the same run with liqFee, stipend and keeper ramp set to 0 ${ff ? (ff.monotoneLock && ff.exposedUsd === 0 ? 'still locks, so the fees are not what trips the check (this conclusion would be refuted)' : `sells X = ${fmtUsd(ff.exposedUsd)} (outcome ${ff.outcome}), so the fee legs are what trips the check`) : 'was not run'}. A price path that takes L to 1 or above inside the horizon lets the seize-all close sell.`,
          scopeText(r, 'the monotone check exists on master only; the Carry branch has none (B18), and a carry line runs master\'s check')));
      } else if (armC) {
        const fl = fsx.ltv;
        const recovered = recoveredAtEnd;
        out.push(cOut('armed_open',
          recovered
            ? `The first call armed the ${r.cfg.delayS / 3600} h timer at ${fmtT(armC.t, r.anchorTs)}, and the price recovered to L = ${fmtLtv(fl)} ≤ M before a sale, so nothing is sold (X = $0); the recall of ${fmtUsd(armC.committedRecallUsd)} at the arming call stays committed.`
            : `The first call armed the ${r.cfg.delayS / 3600} h timer at ${fmtT(armC.t, r.anchorTs)} and the episode is still open at the horizon ${fmtT(r.horizonS, r.anchorTs)}: nothing is sold yet (X = $0).`,
          `A delayed-class first call that does not cure and leaves L′ ≤ T arms the timer; its recall commits; nothing is seized (LiquidationEngine.sol:1111-1131, :1695-1723). Liquidation opens at t_arm + W (spec §3.2).` +
            (recovered ? ' A call needs L > M to pass the Cdp gate; at L ≤ M a call only clears the timer and pays no one (Cdp.sol:2330-2343), so no keeper sends one.' : '') + midText,
          `calls[${calls.indexOf(armC)}]: L ${fmtLtv(armC.ltv)}, E ${fmtUsd(armC.committedRecallUsd)}, L′ ${fmtLtv(armC.ltvPostRecall)} ≤ T ${fmtLtv(r.T)}.`,
          (() => {
            const tExp = armC.t + r.cfg.delayS + r.cfg.kExpS;
            const lExp = fsx.collateralUnits > 0 ? fsx.debtUsd / (fsx.collateralUnits * r.pxAt(tExp)) : null;
            const head = tExp <= r.horizonS && lExp !== null
              ? `If L had stayed above M at the expiry time ${fmtT(tExp, r.anchorTs)} (it was ${fmtLtv(lExp)}), the expiry call would sell there (DelayExpired).`
              : `The expiry time ${fmtT(tExp, r.anchorTs)} is past the horizon: a longer clock.horizonS shows the expiry call.`;
            return `${head} If the recall at the first call had reached R_cure = ${fmtUsd(armC.rCureUsd)}, it would cure at once and no timer is armed.`;
          })(),
          scope));
      } else {
        const refused = epCalls.filter((k) => k.kind === 'sale_revert');
        if (refused.length > 0) {
          // The sell wall refused every sale: name the mechanism and re-run the last refused call with the wall accepting.
          const c = refused[refused.length - 1];
          const alt = rerunCall(r, c, c.rolledBackUsd, { noRefusal: true });
          const wins = r.sale.refuse.map((w) => `[${fmtT(w.from, r.anchorTs)}, ${fmtT(w.to, r.anchorTs)})`).join(', ');
          out.push(cOut('open',
            `The sell wall refused every sale the keeper sent (${refused.length} call(s), ${fmtT(refused[0].t, r.anchorTs)} to ${fmtT(c.t, r.anchorTs)}), so Membrane sold nothing: X = $0, fees $0` + (r.P > 0 ? `, recall committed $0 (the last refused call rolled back ${fmtUsd(c.rolledBackUsd)})` : '') + `; ${endText(c.t)}.`,
            `A sale lane swaps the seized collateral on the sell wall (spec §3.5) with no try/catch (Cdp.sol:5321): a refused swap reverts the whole call, and its recall rolls back with it (LiquidationEngine.sol:1364-1520 runs inside the same call). ${retryText}`,
            `${refused.slice(0, 3).map((k) => `calls[${calls.indexOf(k)}] at ${fmtT(k.t, r.anchorTs)}: L ${fmtLtv(k.ltv)}, recall rolled back ${fmtUsd(k.rolledBackUsd)}, sale_revert`).join('; ')}${refused.length > 3 ? `; and ${refused.length - 3} more` : ''}. Refusal windows (sale.refuseWindows): ${wins || 'none'}.`,
            `Re-running the last refused call (${fmtT(c.t, r.anchorTs)}, same state, the same ${fmtUsd(c.rolledBackUsd)} recall) with the sell wall accepting the swap, it ${altText(alt)}. A tick outside the refusal windows with L > M gets the keeper's retry; if that retry also reverted, or if a call inside a window committed, this conclusion is refuted.`,
            scope));
        } else {
          out.push(cOut('open', `The episode is still open at the horizon (${calls.length} call(s); last outcome ${last ? last.kind : 'n/a'}): X = $0 sold in it, and ${endText(last ? last.t : 0)}.`,
            `No call in this episode cured, sold or armed: the last call ${last ? `ended ${last.kind}${last.revertReason ? ` (${last.revertReason})` : ''}` : 'was not sent'}. ${retryText}`,
            last ? describeCall(last, r) : 'no call',
            last ? `Re-running the last call with the same recall, it ${altText(rerunCall(r, last, last.rolledBackUsd || last.committedRecallUsd || 0, { noRefusal: true }))}; if a later tick inside the horizon had a committing call, this conclusion is refuted.` : 'A run with a call would refute it.',
            scope));
        }
      }
    }
    if (run.episodes.length > 1) {
      const rest = run.episodes.slice(1);
      const tally = {};
      for (const e of rest) tally[e.outcome] = (tally[e.outcome] ?? 0) + 1;
      const rs = (g) => rest.reduce((a, e) => a + g(e), 0);
      const restE = rs((e) => e.recalledUsd);
      const restX = rs((e) => e.exposedUsd);
      const restFees = rs((e) => e.keeperRampUsd + e.stipendUsd + e.protocolFeeUsd);
      const restTm = rs((e) => e.transmuterFeeUsd);
      const restBad = rs((e) => e.badDebtUsd);
      // A later episode left open by a monotone-check revert: the run ends locked although the first episode cured.
      const lastEp = rest[rest.length - 1];
      const lateLock = lastEp.outcome === 'open' ? calls.filter((k) => k.episode === lastEp.index && k.kind === 'raised_ltv_revert').pop() ?? null : null;
      const lockClaim = lateLock
        ? ` The last episode stays open: its call at ${fmtT(lateLock.t, r.anchorTs)} reverted LiquidationRaisedLtv, so the run ends ${sum.outcome === 'locked_recovered' ? 'locked until the price recovered' : 'locked'} with nothing more recalled or sold.`
        : '';
      const lockHow = lateLock
        ? ` A call that raises D/C reverts with its recall (Cdp.sol:2474-2500): on the ${lateLock.lane === 'recall_only' ? 'cure lane that happens when its fee from collateral exceeds E/L' : 'sale lane that happens when the haircut per repaid dollar exceeds the bound of spec §3.2'}, and the keeper sends no retry while a dry run would revert the same way (episode.ts KEEPER_RULES).`
        : '';
      const lockEv = lateLock
        ? ` The locking call: L ${fmtLtvVs(lateLock.ltv, M)}, lane ${lateLock.lane}, E ${fmtUsd(lateLock.recallPulledUsd)} (E/L ${fmtUsd(lateLock.recallPulledUsd / lateLock.ltv)}), fees ${fmtUsd(lateLock.fees ? lateLock.fees.fromCollateralUsd : 0)}, D/C ${fmtLtvVs(lateLock.monotone.pre, lateLock.monotone.post)} → ${fmtLtvVs(lateLock.monotone.post, lateLock.monotone.pre)}.`
        : '';
      out.push(cOut('later_episodes',
        `The position breached again after the first episode ended: ${rest.length} more episode(s) (${Object.entries(tally).map(([k, v]) => `${v} ${k}`).join(', ')}), which recalled E = ${fmtUsd(restE)}, sold X = ${fmtUsd(restX)} and paid ${fmtUsd(restFees)} of fees from collateral` + (restTm > 0 ? ` plus ${fmtUsd(restTm)} of Transmuter fee` : '') + (restBad > 0 ? `; bad debt ${fmtUsd(restBad)}` : '') + '.' + lockClaim,
        'After an episode ends, the fees have left the collateral and the vault has burned the owner\'s claim for the value it delivered (CuratorVault.repayUserDebt STEP 3, :1610-1687); if L > M again at a later tick, a new episode starts with the same rules (spec §4.1 "Repeat breaches"). A cure that delivers about R_cure can land above M once its fee leaves collateral (the cure test D − E ≤ M·C is before fees, LiquidationEngine.sol:1603), so the next tick re-breaches.' + lockHow,
        `episodes[1..]: ${rest.slice(0, 4).map((e) => `breach ${fmtT(e.tBreachTs, r.anchorTs)} → ${e.outcome} (E ${fmtUsd(e.recalledUsd)}, X ${fmtUsd(e.exposedUsd)}, fees ${fmtUsd(e.keeperRampUsd + e.stipendUsd + e.protocolFeeUsd)})`).join('; ')}${rest.length > 4 ? `; and ${rest.length - 4} more` : ''}. Totals over all episodes: E ${fmtUsd(sum.recalledUsd)}, X ${fmtUsd(sum.exposedUsd)}, fees ${fmtUsd(sum.fees.fromCollateralUsd)}.` + lockEv,
        `If the first episode's landing LTV (${fmtLtvVs(ep0.landingLtv, M)}) were at or below M and the price did not fall further, the run would show one episode.`,
        scope));
    }
  }

  // ---- the recall ask: a sized ask (to_B, to_cure) against master's full-debt ask, from the same first-call state ----
  if (r.askSizing !== 'full_debt' && sum.nCalls > 0 && r.P > 0) {
    const s = r.askSizing;
    const c = calls.find((k) => k.probeUsd !== null && k.probeUsd !== undefined) ?? calls[0];
    const fdRun = cf.fullDebtAsk ?? null;
    const fd = fdRun ? fdRun.summary : null;
    const f0 = fdRun ? fdRun.calls.find((k) => k.t === c.t && k.probeUsd !== null && k.probeUsd !== undefined) ?? null : null;
    const sameState = f0 !== null && f0.debtUsd === c.debtUsd && f0.collateralUsd === c.collateralUsd;
    const status = s === 'to_B' ? 'the owner\'s direction of 2026-10-05, OQ-18; not built' : 'the spec §8.2 counterfactual lower bound, recall_to_cure; not built';
    const line = (x) => `${x.outcome}: E ${fmtUsd(x.recalledUsd)}, X ${fmtUsd(x.exposedUsd)}, fees ${fmtUsd(x.fees.fromCollateralUsd)} from collateral and ${fmtUsd(x.fees.transmuterUsd)} of Transmuter fee, landing LTV ${fmtLtv(x.landingLtv)}, the owner's vault claim at the end ${fmtUsd(x.final.claimUsd)} of P ${fmtUsd(r.P)}`;
    const cE = c.committedRecallUsd || c.recallPulledUsd;
    const fE = f0 ? (f0.committedRecallUsd || f0.recallPulledUsd) : 0;
    // How the vault paid each ask from the same state: a larger ask can over-ask the venue (B1) or strand more DV CDT (B7).
    let vaultHow = '';
    if (sameState && f0.vault && c.vault) {
      if (f0.vault.venueOverAskReverted && !c.vault.venueOverAskReverted && c.vault.venuePaid > 0) {
        vaultHow = ` Here the full-debt ask over-asks the venue (B1): its DeploymentVault asked the venue for ${fmtUsd(f0.vault.venueRequested)}, above the ${fmtUsd(f0.venueLiquidUsd)} it could pay, so the all-or-nothing withdraw paid $0 (DeploymentVaultAaveV3.sol:43-56) and the DV paid ${fmtUsd(f0.vault.strandedDvCdt)} of the ask from its CDT buffer, which the USDC vault does not credit (B7). The ${askName(s)} needed only ${fmtUsd(c.vault.venueRequested)} from the venue, inside what it could pay, so the venue paid it` +
          (cE > fE ? `: E is larger under the smaller ask (${fmtUsd(cE)} against ${fmtUsd(fE)}).` : '.');
      } else if (f0.vault.strandedDvCdt > c.vault.strandedDvCdt) {
        vaultHow = ` The DV paid ${fmtUsd(f0.vault.strandedDvCdt)} of the full-debt ask from its CDT buffer, which the USDC vault does not credit (B7), against ${fmtUsd(c.vault.strandedDvCdt)} of the ${askName(s)}: the stranded amount grows with the ask.`;
      }
    }
    out.push(cOut('ask_sizing',
      `With the recall ask sized ${s === 'to_B' ? 'down to B' : 'to the cure'} (${status}), the call at ${fmtT(c.t, r.anchorTs)} asked the vault for ${fmtUsd(c.askUsd)}` +
        (sameState ? ` where master's full-debt ask, from the same state, asks for ${fmtUsd(f0.askUsd)}` : '') +
        `. This run ends ${line(sum)}` + (fd ? `; with the full-debt ask (master 32056e97 today) it ends ${line(fd)}.` : '.'),
      [
        `${MASTER_ASK_TEXT} This run replaces only that Step 1.5 target.`,
        s === 'to_B'
          ? 'The to-B target is D − B·C at the call\'s pre-recall state: a recall leaves C in place, so landing at B needs D − B·C = D(L − B)/L of debt repaid, while master\'s sale needs D(L − B)/(L(1 − B)) because it sells collateral as it repays (spec OQ-18; src/membrane/engine.ts recallToBTarget). It adds no fee and has no dMin floor: OQ-18 (a) and (b) are open, so this is a labelled modelling choice, not a ruling (master\'s sale target also ignores fees, LiquidationEngine.sol:2700-2702). The cure test reads L′ before the fees (:1623) and Step 9 then takes them from collateral (:1922-1931), so a delivered target lands at B·C/(C − fees): about B on a large position, but above M, still liquidatable at the same price, once the fees exceed C(M − B)/M (with the stipend alone, collateral below about M × stipend/(M − B)).'
          : 'The to-cure target is the least recall E* with (D − E*)/(C − fee(E*)) = M on the recall-only lane, fee(E) = (ramp at the pre-recall L, from M, + liqFee) × min(R_liq, E) + stipend, and E* ≥ R_cure = D − M·C (spec §8.2; src/membrane/engine.ts recallToCureSize, cure_after_fees).',
        'Everything after Step 1.5 is master\'s: when L′ ≤ M the recall-only lane cures on the fee base min(R_liq at the pre-recall L, E) (LiquidationEngine.sol:1603-1657, :1653-1654), so a smaller E pays a smaller keeper and protocol fee; a mid-window call that does not cure still reverts TimerActive (:1690); a delivery below R_cure is sold by master\'s rule on the post-recall state (:1748-1761). The vault converts only the USDC it gathers, so on master the Transmuter fee is f(u) × the converted USDC (CuratorVault.sol:1641), and the principal not asked for stays deployed.' + vaultHow,
      ].join(' '),
      `calls[${calls.indexOf(c)}] at ${fmtT(c.t, r.anchorTs)}: C ${fmtUsd(c.collateralUsd)}, D ${fmtUsd(c.debtUsd)}, L ${fmtLtv(c.ltv)}, B ${fmtLtv(r.B)}, R_cure ${fmtUsd(c.rCureUsd)}, ${askName(s)} target ${fmtUsd(c.recallTargetUsd)}, probe ${fmtUsd(c.probeUsd)}, ask ${fmtUsd(c.askUsd)}, E ${fmtUsd(cE)}, ${c.kind}${c.revertReason ? ` (${c.revertReason})` : ''}, fees ${fmtUsd(c.fees ? c.fees.fromCollateralUsd : 0)} from collateral, Transmuter fee ${fmtUsd(c.vault ? c.vault.transmuterFee : 0)}, landing LTV ${fmtLtv(c.landingLtv)}.` +
        (f0 ? ` counterfactuals.fullDebtAsk, the same call (${sameState ? 'same state' : 'state differs'}): ask ${fmtUsd(f0.askUsd)}, E ${fmtUsd(fE)}, ${f0.kind}${f0.revertReason ? ` (${f0.revertReason})` : ''}, fees ${fmtUsd(f0.fees ? f0.fees.fromCollateralUsd : 0)} from collateral, Transmuter fee ${fmtUsd(f0.vault ? f0.vault.transmuterFee : 0)}, landing LTV ${fmtLtv(f0.landingLtv)}.` : fdRun ? ' The full-debt run sends no call at this tick.' : ' The full-debt counterfactual was not run (options.counterfactuals false).'),
      `The port is refuted if a call under the ${askName(s)} asks more than min(probe, target) or a full-debt call asks other than min(probe, D) (test/estimator.engine.test.ts checks both against src/membrane/engine.ts on seeded cases). If master 32056e97 already sized its Step 1.5 ask this way, this run would be today's behaviour; it does not: LiquidationEngine.sol:1314-1320 sets the target to the whole debt.` +
        (s === 'to_B' ? ' A ruling on OQ-18 (a) (add the call\'s fees to the ask) or (b) (floor the ask at dMin) raises the ask and changes these numbers.' : ''),
      scopeText(r, s === 'to_B'
        ? 'the to-B ask is the owner\'s direction of 2026-10-05 (OQ-18), not built: never today\'s Membrane behaviour; it is pre-fee with no dMin floor because OQ-18 (a) and (b) are open; the principal left deployed earns nothing in this run (SALR, spec §4.5, is not computed here)'
        : 'the to-cure ask is a counterfactual lower bound (spec §8.2), not built; the principal left deployed earns nothing in this run (SALR, spec §4.5, is not computed here)')));
  }

  // ---- RC and what recall replaced ----
  if (sum.nCalls > 0 && r.P > 0) {
    const nr = cf.noRecall ? cf.noRecall.summary : null;
    const askHow = r.askSizing === 'to_B'
      ? 'This run asks only D − B·C (the to-B ask: the owner\'s direction of 2026-10-05, OQ-18; not built), so a delivered ask is (L − B)/(L − M) times the cure need at that call, not up to the whole debt as on master'
      : r.askSizing === 'to_cure'
        ? 'This run asks only the cure need plus what the cure lane\'s fees need (the to-cure ask, spec §8.2; not built), not up to the whole debt as on master'
        : 'The engine asks for up to the whole debt at the breach, so E can exceed the cure need many times over';
    out.push(cOut('recall_coverage',
      `Recall coverage RC = E/(E + X) = ${sum.rc === null ? 'n/a' : sum.rc.toFixed(4)}: recall wrote off ${fmtUsd(sum.recalledUsd)} of debt and sales repaid ${fmtUsd(sum.exposedUsd)} (exposed slice, code form); fees ${fmtUsd(sum.fees.fromCollateralUsd)} from collateral` + (sum.fees.transmuterUsd > 0 ? ` plus ${fmtUsd(sum.fees.transmuterUsd)} Transmuter fee` : '') + '.',
      `RC is the share of the liquidation repayment funded by recall over the run (spec §4.3); it is 1 when every episode cures, even though a cure still pays fees from collateral. ${askHow}; RC measures who repaid the debt, not what the borrower lost.`,
      `Over ${sum.nCalls} call(s): E ${fmtUsd(sum.recalledUsd)}, X ${fmtUsd(sum.exposedUsd)}, rolled back ${fmtUsd(sum.rolledBackUsd)}, stranded DV CDT ${fmtUsd(sum.cdtStrandedUsd)}.` +
        (nr ? ` The same run with no recall (P = 0): ${nr.outcome}, X = ${fmtUsd(nr.exposedUsd)}, fees ${fmtUsd(nr.fees.fromCollateralUsd)}, sale discount ${fmtUsd(nr.saleDiscountCostUsd)}, bad debt ${fmtUsd(nr.badDebtUsd)}.` : ''),
      nr ? `If recall did not displace a sale, the no-recall run would sell the same X; it sells ${fmtUsd(nr.exposedUsd)} against ${fmtUsd(sum.exposedUsd)} with recall.` : 'Re-run with deployedUsd: 0 and compare X.',
      scopeText(r, r.askSizing === 'full_debt'
        ? 'recall de-levers rather than restores: it pulls up to the whole debt, so the borrower\'s deployed principal leaves the venue and stops earning'
        : `the ${askName(r.askSizing)} pulls only its target, so the rest of the owner's principal stays deployed (vault claim at the end ${fmtUsd(sum.final.claimUsd)} of P ${fmtUsd(r.P)}); on master 32056e97 today recall pulls up to the whole debt and de-levers rather than restores`)));
  }

  // ---- return leg ----
  if (sum.nCalls > 0 && r.P > 0 && cf.otherLeg) {
    const o = cf.otherLeg.summary;
    const master = r.returnLeg === 'master' ? sum : o;
    const carry = r.returnLeg === 'master' ? o : sum;
    out.push(cOut('return_leg',
      `On this run the master return leg pays ${fmtUsd(master.fees.transmuterUsd)} of Transmuter fee on the recall conversion; the carry line pays ${fmtUsd(carry.fees.transmuterUsd)} there (outcomes: master ${master.outcome}, carry ${carry.outcome}).`,
      'master 32056e97 converts recalled USDC through the public transmute at usage_fee + (5% − usage_fee)·u², 1% at u = 0 (Transmuter.sol:2394-2405; CuratorVault.sol:1641). The carry line (master 32056e97 liquidation with the Carry 236cdf97 return leg; not one system on any branch yet) converts fee-free (carry Transmuter.sol:2286-2322). On both, the probe still haircuts 5% (B15), and each DV pays the public fee when it pre-converts half its buffer (rebalanceBuffer, DeploymentVaultBase.sol:711), a cost to the DV\'s depositors that this run does not charge. Neither code base has a DEX return leg (spec §3.3).',
      `master: E ${fmtUsd(master.recalledUsd)}, Transmuter fee ${fmtUsd(master.fees.transmuterUsd)}; carry: E ${fmtUsd(carry.recalledUsd)}, Transmuter fee ${fmtUsd(carry.fees.transmuterUsd)}.`,
      'A carry run with a Transmuter fee above $0 on the recall conversion would refute the carry side.',
      scope));
  }

  // ---- incumbents ----
  // Cost legs on one basis for every line: the cost paid out of collateral GROSS of bad debt (Membrane: fees + sale
  // discount; Morpho: incentive = seized − repaid; Aave: bonus = seized − repaid), with bad debt as its own leg. The
  // incumbent totals' borrowerLossOracleUsd (seized − repaid − bad debt) nets the bad debt out and is negative on an
  // underwater close, so it is never quoted as an incentive or a bonus.
  const incT = r.incumbentPathGiven ? 'the incumbent oracle path given in price.incumbentPath' : 'the same oracle path';
  const steps = r.incumbent.morpho ? r.incumbent.morpho.accrualSteps : r.incumbent.aave ? r.incumbent.aave.accrualSteps : null;
  const hfText = (h, name, thr) => {
    const interest = h.endDebt - r.D;
    return interest > 0
      ? `The lowest HF on the path, with the debt accrued at ${r.incumbent.aprDesc}, is ${h.hf.toFixed(4)} at ${fmtT(h.ts, r.anchorTs)} (debt ${fmtUsd(h.debtAtMin)} there; ${fmtUsd(r.D)} at the start plus ${fmtUsd(interest)} of interest by the horizon). HF = C × ${name} / D with ${name} ${thr}.`
      : `The lowest HF on the path is ${h.hf.toFixed(4)} at ${fmtT(h.ts, r.anchorTs)} (debt held at ${fmtUsd(r.D)}: no interest input). HF = C × ${name} / D with ${name} ${thr}.`;
  };
  const pxText = (h) => (h.endDebt - r.D > 0
    ? `An oracle ratio below ${h.pxStart.toFixed(6)} at the start (debt ${fmtUsd(r.D)}), or below ${h.pxEnd.toFixed(6)} by the horizon (debt with interest ${fmtUsd(h.endDebt)}), would make HF < 1.`
    : `An oracle ratio below ${h.pxStart.toFixed(6)} would make HF < 1.`);
  const lossLegs = (t) => `the ${t.badDebtUsd > 0 ? 'collateral ran out: the borrower loses all of it, and ' + fmtUsd(t.badDebtUsd) + ' of debt is left unpaid as bad debt' : 'position keeps the rest of its collateral; bad debt $0'}`;
  if (inc.morpho) {
    const m = inc.morpho;
    const lltv = r.incumbent.morpho.lltv;
    const scopeM = `A rule liquidator (spec §8.2): it takes every liquidatable tick at once (no gas, MEV or partial strategy), on ${incT}; debt accrues at ${r.incumbent.aprDesc}; the event is a scenario, not a probability.`;
    if (m.events.length === 0) {
      const hh = incumbentHf(r, lltv, steps);
      out.push(cOut('incumbent_morpho', `Morpho Blue at LLTV ${lltv} would not liquidate this position on this path.`,
        'Morpho liquidates when HF = C × LLTV / D < 1 (Morpho.sol:527-539).',
        hfText(hh, 'LLTV', lltv),
        pxText(hh), scopeM));
    } else {
      const e = m.events[0];
      const t = m.totals;
      const startNote = r.L0 >= lltv ? ` This position starts at or above the Morpho line (L0 ${fmtLtv(r.L0)} ≥ LLTV ${lltv}), so a Morpho borrower could not hold it: this compares the same LTV, not the same distance to each line (the dataset's same_buffer map, spec §11 step 3, compares the distance).` : '';
      out.push(cOut('incumbent_morpho',
        `Morpho Blue at LLTV ${lltv} would liquidate ${m.events.length === 1 && m.end.debtUsd === 0 ? 'the whole position' : `${m.events.length} time(s)`} from ${fmtT(e.ts, r.anchorTs)}: it repays ${fmtUsd(t.repaidUsd)} by seizing ${fmtUsd(t.seizedValueOracleUsd)} of collateral, so the liquidation incentive (seized − repaid, LIF ${m.lif.toFixed(6)}) costs the borrower ${fmtUsd(t.bonusCostOracleUsd)}; ${lossLegs(t)}.`,
        `HF = C × LLTV / D (Morpho.sol:527-539). The rule closes the whole position at the first tick with HF < 1 (${r.incumbent.morpho.fraction === null ? 'full close' : `repaying ${r.incumbent.morpho.fraction} of the debt per tick`}); the liquidator seizes repaid × LIF / price, LIF = min(1.15, 1/(0.3·LLTV + 0.7)) (Morpho.sol:365-369); if the collateral cannot cover that, it seizes all, repays seized × price / LIF, and the rest of the debt is bad debt (:390-403). So seized = repaid + incentive, and debt = repaid + bad debt.`,
        `First liquidation at ${fmtT(e.ts, r.anchorTs)}: HF ${e.hfBefore.toFixed(6)}, oracle ratio ${e.oraclePx.toFixed(6)}, repaid ${fmtUsd(e.repaidUsd)}, seized ${fmtUsd(e.seizedValueOracleUsd)}, incentive ${fmtUsd(e.bonusCostOracleUsd)}, bad debt ${fmtUsd(e.badDebtUsd)}.` + startNote,
        `If the oracle ratio stayed at or above ${(r.D / (r.C * lltv)).toFixed(6)} (HF ≥ 1 before interest), nothing is liquidated; if seized − repaid differed from ${fmtUsd(t.bonusCostOracleUsd)} (incumbent.morpho.totals), the incentive figure is wrong. Observed liquidators can act later or repay less than the rule (on EV-4 the observed logs repaid 99.2% of the rule amount on USDC, 50.7% on USDT; data/RESULTS.md).`,
        scopeM));
    }
  }
  if (inc.aave) {
    const a = inc.aave;
    const A = r.incumbent.aave;
    const scopeA = `A rule liquidator (spec §8.2): ${A.maxCallsPerTick} liquidation call(s) per tick while HF < 1, each the largest amount the close factor and the dust rule allow, on ${incT}; debt accrues at ${r.incumbent.aprDesc}; the event is a scenario, not a probability.`;
    if (a.events.length === 0) {
      const hh = incumbentHf(r, A.lt, steps);
      out.push(cOut('incumbent_aave', `Aave v3 at LT ${A.lt} would not liquidate this position on this path.`,
        'Aave liquidates when HF = C × LT / D < 1 (aave-v3-origin@8305565ae3 ValidationLogic.sol:32; GenericLogic.sol:135-164).',
        hfText(hh, 'LT', A.lt),
        pxText(hh), scopeA));
    } else {
      const e = a.events[0];
      const t = a.totals;
      const startNote = r.L0 >= A.lt ? ` This position starts at or above the Aave line (L0 ${fmtLtv(r.L0)} ≥ LT ${A.lt}), so an Aave borrower could not hold it: this compares the same LTV, not the same distance to each line.` : '';
      out.push(cOut('incumbent_aave',
        `Aave v3 at LT ${A.lt} (bonus ${A.bonus}) would liquidate ${a.events.length} time(s) from ${fmtT(e.ts, r.anchorTs)}: it repays ${fmtUsd(t.repaidUsd)} by seizing ${fmtUsd(t.seizedValueOracleUsd)} of collateral, so the bonus (seized − repaid) costs the borrower ${fmtUsd(t.bonusCostOracleUsd)}, of which ${fmtUsd(t.protocolFeeUsd)} goes to the Aave treasury; ${lossLegs(t)}; debt left ${fmtUsd(a.end.debtUsd)}.`,
        `HF = C × LT / D. A call may repay 50% of the debt while HF > 0.95 and both sides hold ≥ $2,000, else 100% (LiquidationLogic.sol:259-278); it seizes repaid × bonus / price (:583-625), and when that exceeds the collateral it seizes all and repays seized × price / bonus; it takes the protocol fee out of the bonus, and must leave ≥ $1,000 of debt and collateral or close fully (:303-325); debt left with no collateral is a deficit (bad debt). So seized = repaid + bonus, and debt = repaid + bad debt + debt left.`,
        `First call at ${fmtT(e.ts, r.anchorTs)}: HF ${e.hfBefore.toFixed(6)}, close factor ${e.closeFactorApplied}, repaid ${fmtUsd(e.repaidUsd)}, seized ${fmtUsd(e.seizedValueOracleUsd)}, bonus ${fmtUsd(e.bonusCostOracleUsd)}, bad debt ${fmtUsd(e.badDebtUsd)}.` + startNote,
        `If the oracle ratio stayed at or above ${(r.D / (r.C * A.lt)).toFixed(6)} (HF ≥ 1 before interest), nothing is liquidated; if seized − repaid differed from ${fmtUsd(t.bonusCostOracleUsd)} (incumbent.aave.totals), the bonus figure is wrong. More calls per tick (incumbent.aave.maxCallsPerTick) liquidate faster.`,
        scopeA));
    }
  }

  // ---- borrower cost side by side (one basis: cost paid out of collateral, gross of bad debt; bad debt its own leg) ----
  {
    const parts = [`Membrane (${legText(r)}): ${fmtUsd(sum.borrowerCostUsd)} = keeper ramp ${fmtUsd(sum.fees.keeperRampUsd)} + stipend ${fmtUsd(sum.fees.stipendUsd)} + protocol ${fmtUsd(sum.fees.protocolUsd)} + Transmuter ${fmtUsd(sum.fees.transmuterUsd)} + sale discount ${fmtUsd(sum.saleDiscountCostUsd)}; X = ${fmtUsd(sum.exposedUsd)} sold; bad debt ${fmtUsd(sum.badDebtUsd)}`];
    if (inc.morpho) parts.push(inc.morpho.events.length ? `Morpho: ${fmtUsd(inc.morpho.totals.bonusCostOracleUsd)} incentive (seized − repaid) on ${fmtUsd(inc.morpho.totals.repaidUsd)} repaid; bad debt ${fmtUsd(inc.morpho.totals.badDebtUsd)}` : 'Morpho: no liquidation, $0');
    if (inc.aave) parts.push(inc.aave.events.length ? `Aave: ${fmtUsd(inc.aave.totals.bonusCostOracleUsd)} bonus (seized − repaid) on ${fmtUsd(inc.aave.totals.repaidUsd)} repaid; bad debt ${fmtUsd(inc.aave.totals.badDebtUsd)}` : 'Aave: no liquidation, $0');
    const anyBad = sum.badDebtUsd > 0 || (inc.morpho && inc.morpho.totals.badDebtUsd > 0) || (inc.aave && inc.aave.totals.badDebtUsd > 0);
    out.push(cOut('borrower_cost',
      `Liquidation cost paid out of the borrower's collateral on this run, in dollars, with bad debt as its own leg on every line: ${parts.join('; ')}.`,
      'Every line is on one basis: the cost each liquidation takes out of collateral, gross of bad debt. Membrane charges the keeper ramp, the stipend and liqFee on each committing call from collateral (LiquidationEngine.sol:1781-1955), the Transmuter fee on the recall conversion on master (Transmuter.sol:2394-2405), and the sale discount on X. The incumbents charge their incentive on what they repay: seized − repaid (Morpho LIF, Aave bonus). Collateral sold to repay debt is not itself a loss: the debt falls by the same amount. Bad debt is debt the collateral did not cover; it is reported beside the cost, never netted out of it' +
        (anyBad ? ': when it is above $0 the borrower has lost all the collateral on that line, and the cost legs say only who received it (keeper, protocol and sell-wall discount on Membrane; the liquidator on Morpho and Aave).' : '.'),
      `membrane.summary.borrowerCostUsd (fees + sale discount), membrane.summary.badDebtUsd; incumbent.*.totals.bonusCostOracleUsd (seized − repaid at the oracle price) and incumbent.*.totals.badDebtUsd.` + (anyBad ? ' (incumbent.*.totals.borrowerLossOracleUsd = seized − repaid − bad debt nets the bad debt out; it is negative on an underwater close and is not an incentive.)' : ''),
      'A replay whose fees differ from these legs (for example a sale lane with no liqFee) would refute the Membrane side; an incumbent total whose seized − repaid differs from the incentive shown would refute that side. An observed incumbent liquidation can cost less than the rule (partial or late).',
      scopeText(r, 'interest, venue yield and the forgone carry after a recall unwinds P are not in these numbers (SALR, spec §4.5, is not computed here); covered debt on master accrues 0% (MR-CODE), which is not Membrane\'s borrow cost')));
  }
  return out;
}

/**
 * The why step for a sized ask (to_B, to_cure): what the engine asks, and why it is smaller than master's full-debt ask.
 * Null under full_debt (master today).
 */
function askWhyStep(r, calls) {
  if (r.askSizing === 'full_debt') return null;
  const c = calls.find((k) => k.recallTargetUsd > 0) ?? null;
  if (r.askSizing === 'to_B') {
    const at = c
      ? ` At the first call (${fmtT(c.t, r.anchorTs)}, L ${fmtLtv(c.ltv)}): D − B·C = ${fmtUsd(c.debtUsd)} − ${fmtLtv(r.B)} × ${fmtUsd(c.collateralUsd)} = ${fmtUsd(c.recallTargetUsd)}, against the whole debt ${fmtUsd(c.debtUsd)}; master's sale target from that state, R_liq, is ${fmtUsd(c.rLiqUsd)}.`
      : (r.P > 0 ? ' No call was sent, so nothing was asked.' : ' P = 0: there is no vault to ask.');
    return `Recall ask: askSizing 'to_B', the owner's direction of 2026-10-05 (OQ-18), not built. ${MASTER_ASK_TEXT} This run asks min(retrievable, (D − B·C) − repaid) at each call's pre-recall state, with B = ${fmtLtv(r.B)}. It is smaller because a recall leaves the collateral in place: landing at B needs only D − B·C = D·(L − B)/L of debt repaid, while a sale must repay D·(L − B)/(L·(1 − B)), 1/(1 − B) = ${(1 / (1 - r.B)).toFixed(1)}× as much, because it sells collateral as it repays; the whole debt is larger again by B·C.${at} The ask adds no fee and has no dMin floor (OQ-18 (a) and (b) are open: a labelled modelling choice, not a ruling), so the call's fees from collateral, and on master the Transmuter fee on the converted USDC, leave the position slightly above B. Everything after Step 1.5 is master's code.`;
  }
  const at = c
    ? ` At the first call (${fmtT(c.t, r.anchorTs)}, L ${fmtLtv(c.ltv)}): target ${fmtUsd(c.recallTargetUsd)} = R_cure ${fmtUsd(c.rCureUsd)} + ${fmtUsd(c.recallTargetUsd - c.rCureUsd)} for the fees, against the whole debt ${fmtUsd(c.debtUsd)}.`
    : (r.P > 0 ? ' No call was sent, so nothing was asked.' : ' P = 0: there is no vault to ask.');
  return `Recall ask: askSizing 'to_cure', the spec §8.2 counterfactual lower bound (recall_to_cure), not built. ${MASTER_ASK_TEXT} This run asks for the least recall E* that cures on the recall-only lane and lands the position at M after that lane's fees: (D − E*)/(C − fee(E*)) = M with fee(E) = (ramp at the pre-recall L, from M, + liqFee) × min(R_liq, E) + stipend, and E* ≥ R_cure = D − M·C. It is smaller because it pays only for the cure, not for de-levering: the rest of P stays deployed, and the position sits at M after the call.${at} ${r.returnLeg === 'master'
    ? 'On master the vault converts the USDC it gathers at the Transmuter fee while the target counts CDT, so a delivery that needs conversion falls short of the target by that fee and the position lands just above M after the cure\'s fees, where the next tick breaches again.'
    : 'On the carry line the conversion is fee-free, so a full delivery lands at M after the cure\'s fees.'} Everything after Step 1.5 is master's code.`;
}

function buildWhy(r, run, sum, calls, inc, cf = {}) {
  const steps = [];
  steps.push(`Start: C ${fmtUsd(r.C)}, D ${fmtUsd(r.D)}, L0 ${fmtLtv(r.L0)}. Membrane line on ${legText(r)}: ${lineText(r)}. Deployed P ${fmtUsd(r.P)} in a CuratorVault (idle ${fmtUsd(r.dv.cvUsdcIdle)}) → its DeploymentVault (idle USDC ${fmtUsd(r.dv.dvUsdcIdle)}, CDT buffer ${fmtUsd(r.dv.dvCdtBuffer)}) → the external venue (${fmtUsd(r.dv.externalUsd)} deposited; liquidity ${r.venue.desc}).`);
  const askStep = askWhyStep(r, calls);
  if (askStep) steps.push(askStep);
  if (r.tBreach === null) steps.push(`No breach: the lowest oracle ratio ${r.minPx.toFixed(6)} keeps L at or below M (breach ratio ${(r.D / (r.cfg.M * r.C)).toFixed(6)}).`);
  else {
    steps.push(`${fmtT(r.tBreach, r.anchorTs)}: the oracle ratio ${r.pxAt(r.tBreach).toFixed(6)} puts L at ${fmtLtv(r.D / (r.C * r.pxAt(r.tBreach)))} > M: breach.`);
    for (const sp of r.breachSpans.slice(0, 4)) {
      if (sp.kind === 'wick') steps.push(`${fmtT(sp.tEnd, r.anchorTs)}: L is back at ${fmtLtv(sp.ltvAtEnd)} ≤ M at the first tick at or after t_breach + k_first, so the breach from ${fmtT(sp.tBreach, r.anchorTs)} clears with no call (a recovered wick).`);
      else if (sp.kind === 'clock_end') steps.push(`The breach from ${fmtT(sp.tBreach, r.anchorTs)} has no tick at or after t_breach + k_first = ${fmtT(sp.tBreach + r.cfg.kFirstS, r.anchorTs)} before the clock ends (last tick ${fmtT(sp.tEnd, r.anchorTs)}, L ${fmtLtv(sp.ltvAtEnd)}): no call is evaluated.`);
      else if (sp.tBreach !== r.tBreach) steps.push(`${fmtT(sp.tBreach, r.anchorTs)}: L ${fmtLtv(sp.ltvAtBreach)} > M again: the breach of the first episode.`);
    }
  }
  const show = calls.length <= 12 ? calls.map((c, i) => [i, c]) : [...calls.slice(0, 6).map((c, i) => [i, c]), null, ...calls.slice(-4).map((c, i) => [calls.length - 4 + i, c])];
  for (const x of show) {
    if (x === null) {
      const mid = calls.slice(6, -4);
      const tally = {};
      for (const c of mid) tally[c.kind] = (tally[c.kind] ?? 0) + 1;
      steps.push(`… ${mid.length} more calls (${Object.entries(tally).map(([k, v]) => `${v} ${k}`).join(', ')}) …`);
    } else steps.push(describeCall(x[1], r));
  }
  const f = run.finalState;
  const claimText = !(r.P > 0) ? '' : Math.abs(r.P - f.claimUsd) <= 1e-9 * r.P ? `; the owner's vault claim is unchanged at ${fmtUsd(r.P)}` : `; the owner's vault claim fell from ${fmtUsd(r.P)} to ${fmtUsd(f.claimUsd)}: ${fmtUsd(sum.recalledUsd)} of debt written off + ${fmtUsd(sum.fees.transmuterUsd)} Transmuter fee + ${fmtUsd(sum.cdtStrandedUsd)} of DV CDT stranded (B7: a loss to the vault's depositors, here only the owner)`;
  steps.push(`End (${fmtT(f.atTs, r.anchorTs)}): collateral ${fmtUsd(f.collateralUsd)}, debt ${fmtUsd(f.debtUsd)}, LTV ${f.ltv === null ? 'n/a' : fmtLtv(f.ltv)}${f.closed ? ' (closed)' : ''}${claimText}. Totals: E ${fmtUsd(sum.recalledUsd)}, X ${fmtUsd(sum.exposedUsd)}, RC ${sum.rc === null ? 'n/a' : sum.rc.toFixed(4)}, fees from collateral ${fmtUsd(sum.fees.fromCollateralUsd)}, Transmuter fee ${fmtUsd(sum.fees.transmuterUsd)}, bad debt ${fmtUsd(sum.badDebtUsd)}.`);
  const fd = cf.fullDebtAsk ? cf.fullDebtAsk.summary : null;
  if (fd) {
    const pair = (a, b, fmt) => `${fmt(a)} → ${fmt(b)}`;
    const nm = askName(r.askSizing);
    steps.push(`Full-debt ask (the same run with askSizing 'full_debt', master 32056e97 today) → this run's ${nm}: outcome ${fd.outcome} → ${sum.outcome}; E ${pair(fd.recalledUsd, sum.recalledUsd, fmtUsd)}; X ${pair(fd.exposedUsd, sum.exposedUsd, fmtUsd)}; fees from collateral ${pair(fd.fees.fromCollateralUsd, sum.fees.fromCollateralUsd, fmtUsd)}; Transmuter fee ${pair(fd.fees.transmuterUsd, sum.fees.transmuterUsd, fmtUsd)}; landing LTV ${pair(fd.landingLtv, sum.landingLtv, fmtLtv)}; the owner's vault claim at the end ${pair(fd.final.claimUsd, sum.final.claimUsd, fmtUsd)} of P ${fmtUsd(r.P)}.`);
  }
  if (inc.morpho) {
    const m = inc.morpho;
    steps.push(m.events.length ? `Morpho Blue (LLTV ${r.incumbent.morpho.lltv}): first liquidation ${fmtT(m.events[0].ts, r.anchorTs)}, repaid ${fmtUsd(m.totals.repaidUsd)}, seized ${fmtUsd(m.totals.seizedValueOracleUsd)}, incentive (seized − repaid) ${fmtUsd(m.totals.bonusCostOracleUsd)}, bad debt ${fmtUsd(m.totals.badDebtUsd)}.` : `Morpho Blue (LLTV ${r.incumbent.morpho.lltv}): no liquidation.`);
  }
  if (inc.aave) {
    const a = inc.aave;
    steps.push(a.events.length ? `Aave v3 (LT ${r.incumbent.aave.lt}, bonus ${r.incumbent.aave.bonus}): ${a.events.length} call(s) from ${fmtT(a.events[0].ts, r.anchorTs)}, repaid ${fmtUsd(a.totals.repaidUsd)}, seized ${fmtUsd(a.totals.seizedValueOracleUsd)}, bonus (seized − repaid) ${fmtUsd(a.totals.bonusCostOracleUsd)}, bad debt ${fmtUsd(a.totals.badDebtUsd)}.` : `Aave v3 (LT ${r.incumbent.aave.lt}): no liquidation.`);
  }
  return steps;
}

/** The §14 claim constraints a reader of any estimate must keep (spec §14; data/RESULTS.md "Claim constraints"). */
export const CLAIM_CONSTRAINTS = Object.freeze([
  'Name the code base: a master line is master 32056e97; a carry line is master 32056e97 liquidation with the Carry 236cdf97 return leg, bonds and rates (not one system on any branch yet).',
  'Give the exposed slice X and the fees in dollars beside any headline; a cure still pays the keeper and protocol fee from collateral.',
  'Never say the spread cannot go negative; no bond pays a borrower\'s negative spread, on either code base.',
  'On today\'s code a mid-window partial recall is rolled back (TimerActive); a committed partial recall is not built (OQ-2).',
  'B = M − 3pp (93% at M = 96%) is the sale\'s restore target, not a borrow limit (OQ-16).',
  'There is no DEX return leg on either code base (spec §3.3).',
  'Events are scenarios, not probabilities.',
  'On master 32056e97 today recall de-levers rather than restores: it pulls up to the whole debt at the breach.',
  'askSizing to_B (ask only D − B·C) is the owner\'s direction of 2026-10-05 (OQ-18), not built, and to_cure is a counterfactual lower bound (spec §8.2), not built: never quote either as today\'s Membrane behaviour. The to-B ask is pre-fee with no dMin floor (OQ-18 (a), (b) open).',
  'The venue chain is CuratorVault → DeploymentVault → external venue.',
]);

/**
 * Estimate one position under one scenario. See the file header and estimator/README.md.
 * @param {EstimateInput} input
 * @param {{counterfactuals?: boolean}} [options]
 */
export function estimate(input, options = {}) {
  const r = resolveInput(input);
  const run = runMembrane(r);
  const inc = runIncumbents(r);
  const sum = summarize(r, run);
  const calls = run.calls.map((c) => ({ episode: c.episode, ...compactCall(c, r) }));
  const cf = {};
  if (options.counterfactuals !== false) {
    if (r.P > 0 && sum.nCalls > 0) {
      // P = 0 has no vault: its buffers go with it (a caller's dv / cvUsdcIdleUsd would otherwise exceed P = 0).
      cf.noRecall = counterfactual(input, () => ({ deployedUsd: 0, dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, cvUsdcIdleUsd: 0 }));
      cf.zeroVenue = counterfactual(input, (i) => ({ venue: { ...(i.venue ?? {}), liquidUsd: 0, series: undefined, atBreachUsd: undefined, atExpiryUsd: undefined, probeExcessUsd: 0 } }));
      cf.otherLeg = counterfactual(input, () => ({ returnLeg: r.returnLeg === 'master' ? 'carry' : 'master' }));
      // A sized ask (to_B, to_cure; not built) beside master's full-debt ask on the same run (spec §8.2: report beside baseline).
      if (r.askSizing !== 'full_debt') cf.fullDebtAsk = counterfactual(input, () => ({ askSizing: 'full_debt' }));
    }
    if (sum.monotoneLock) cf.feeFree = counterfactual(input, (i) => ({ params: { ...(i.params ?? {}), liqFee: 0, stipendUsd: 0, rampCap: 0, basefeeGwei: undefined } }));
  }
  const conclusions = buildConclusions(r, run, sum, calls, inc, cf);
  const why = buildWhy(r, run, sum, calls, inc, cf);
  const lockBandRef = r.instant ? r.cfg.M : r.T;
  return {
    estimatorVersion: ESTIMATOR_VERSION,
    codeBase: legText(r),
    input: {
      collateralUsd: r.C, debtUsd: r.D, ltv0: r.L0, deployedUsd: r.P, windowClass: r.windowClass, M: r.cfg.M, B: r.B, T: r.T, w: r.cfg.w,
      returnLeg: r.returnLeg, askSizing: r.askSizing, askSizingDetail: ASK_SIZING[r.askSizing], startsAboveB: r.L0 > r.B, startsAboveM: r.L0 > r.cfg.M,
      lockBandLtv: lockBandLtv(lockBandRef, r.cfg.liqFee, r.cfg.rampCap), dMinUsd: r.dMin,
      vault: { cvUsdcIdleUsd: r.dv.cvUsdcIdle, dvUsdcIdleUsd: r.dv.dvUsdcIdle, dvCdtBufferUsd: r.dv.dvCdtBuffer, externalUsd: r.dv.externalUsd },
      venue: r.venue.desc, shareOfVenue: r.venue.share, transmuter: typeof r.tmSpec === 'string' ? r.tmSpec : 'custom', sale: r.sale.desc,
      keeper: { kFirstS: r.cfg.kFirstS, kExpS: r.cfg.kExpS }, params: { liqFee: r.cfg.liqFee, stipendUsd: r.cfg.stipendUsd, liqDebtMinimum: r.cfg.liqDebtMinimum,
        rampCap: r.cfg.rampCap, gap: r.cfg.gap, delayS: r.cfg.delayS, chunkGasMult: r.cfg.chunkGasMult },
      clock: { tickS: r.tickS, horizonS: r.horizonS, ticks: r.ticks.length, anchorTs: r.anchorTs },
      incumbent: { morpho: r.incumbent.morpho ? { lltv: r.incumbent.morpho.lltv, lif: morphoLif(r.incumbent.morpho.lltv), fraction: r.incumbent.morpho.fraction } : null,
        aave: r.incumbent.aave ? { lt: r.incumbent.aave.lt, bonus: r.incumbent.aave.bonus, protocolFee: r.incumbent.aave.protocolFee, maxCallsPerTick: r.incumbent.aave.maxCallsPerTick } : null,
        borrowApr: r.incumbent.aprDesc },
    },
    defaultsUsed: r.defaultsUsed,
    membrane: { summary: sum, replay: run.replay, calls, episodes: run.episodes.map((e) => ({ ...e })) },
    incumbent: {
      morpho: inc.morpho ? { lif: inc.morpho.lif, liquidated: inc.morpho.events.length > 0, firstT: inc.morpho.firstLiquidation ? inc.morpho.firstLiquidation.ts : null,
        totals: inc.morpho.totals, end: inc.morpho.end, interestUsd: inc.morpho.interestUsd, events: inc.morpho.events } : null,
      aave: inc.aave ? { bonus: inc.aave.bonus, liquidated: inc.aave.events.length > 0, firstT: inc.aave.firstLiquidation ? inc.aave.firstLiquidation.ts : null,
        totals: inc.aave.totals, end: inc.aave.end, interestUsd: inc.aave.interestUsd, events: inc.aave.events } : null,
    },
    counterfactuals: Object.fromEntries(Object.entries(cf).map(([k, v]) => [k, v.summary])),
    why,
    conclusions,
    claimConstraints: CLAIM_CONSTRAINTS,
  };
}

/**
 * The page's sub-label for a cured run's landing LTV, read from what the curing call delivered (not from the ask alone).
 * A sized ask (to_B, to_cure; not built) "restores to about B" / "leaves at about M" only when the vault delivered the ask
 * (E = ask less the Transmuter fee on the converted USDC); when the DeploymentVault paid part of it in CDT the USDC vault
 * cannot credit (B7) or its venue withdraw over-asked and paid $0 (B1), the label names that shortfall. A cure that lands
 * above M is still liquidatable (the cure test is before the fees). Returns '' for a run that does not cure.
 * @param {ReturnType<typeof estimate>} res
 */
export function landingLabel(res) {
  const m = res.membrane.summary;
  if (!m.cured || m.landingLtv === null || m.landingLtv === undefined) return '';
  const ask = res.input.askSizing;
  const tag = ask === 'to_B' ? 'to-B ask, not built' : ask === 'to_cure' ? 'to-cure ask, not built' : 'full-debt ask, master today';
  const ep0 = res.membrane.calls.filter((c) => c.episode === 0 && !c.reverted);
  const c = ep0[ep0.length - 1] ?? null;
  const v = c ? c.vault : null;
  const tm = v ? v.transmuterFee : 0;
  const short = c && v ? c.askUsd - c.committedRecallUsd - tm : 0;
  const shortfall = c !== null && v !== null && short > Math.max(0.005, 1e-9 * c.askUsd) && (v.strandedDvCdt > 0 || v.venueOverAskReverted);
  const why = shortfall ? `${v.strandedDvCdt > 0 ? 'DV CDT stranded (B7)' : ''}${v.strandedDvCdt > 0 && v.venueOverAskReverted ? ', ' : ''}${v.venueOverAskReverted ? 'venue over-ask paid $0 (B1)' : ''}` : '';
  const fd = res.counterfactuals && res.counterfactuals.fullDebtAsk ? res.counterfactuals.fullDebtAsk.landingLtv : null;
  const sameAsFull = fd !== null && fd !== undefined && Math.abs(fd - m.landingLtv) < 1e-6;
  if (m.landingLtv > res.input.M * (1 + LTV_REL_EPS)) return `above M: still liquidatable at this price (${tag})`;
  const delivered = c ? `the vault delivered ${fmtUsd(c.committedRecallUsd)} of the ${fmtUsd(c.askUsd)} ${askName(ask)}` : `the vault delivered ${fmtUsd(m.recalledUsd)}`;
  if (ask === 'full_debt') {
    // de-levered only when the full-debt ask took the position below B; otherwise the vault fell short of it
    return m.landingLtv <= res.input.B * (1 + LTV_REL_EPS) ? 'de-levered, not restored' : `above B: ${delivered} (${why ? `${why}; ` : ''}${tag})`;
  }
  if (shortfall) {
    return `above ${ask === 'to_B' ? 'B' : 'the to-cure target'}: ${delivered} (${why}; ${tag})` + (sameAsFull ? '; the full-debt ask lands at the same LTV' : '');
  }
  if (ask === 'to_B') return `restored to about B (${tag})`;
  return `left at about M (${tag})`;
}

/**
 * Estimator release; bump when an output field or a rule changes. 1.2.0: the askSizing input (full_debt | to_B | to_cure,
 * spec OQ-18, §8.2), input.askSizing / askSizingDetail, summary.askSizing, calls[].recallTargetUsd,
 * counterfactuals.fullDebtAsk, the ask_sizing conclusion, the ask why-step.
 */
export const ESTIMATOR_VERSION = '1.2.0';

/**
 * Keys that give the same input in competing forms; resolveInput reads only the highest-priority form present
 * (venue: series > atBreachUsd/atExpiryUsd > liquidUsd; sale: curve > discountPct; price: path > dropPct/atS). When a
 * caller's override names any key of a group, withPreset drops the preset's keys of that group, so the caller's form
 * is the one that runs. A price override also drops the preset's incumbentPath, which belongs to the preset's path.
 */
export const PRESET_FORM_GROUPS = Object.freeze({
  venue: { trigger: ['liquidUsd', 'series', 'atBreachUsd', 'atExpiryUsd'], drop: ['liquidUsd', 'series', 'atBreachUsd', 'atExpiryUsd'] },
  sale: { trigger: ['discountPct', 'curve'], drop: ['discountPct', 'curve'] },
  price: { trigger: ['path', 'dropPct', 'atS'], drop: ['path', 'dropPct', 'atS', 'incumbentPath'] },
});

/**
 * Merge a preset's input with a caller's position and overrides. Nested objects merge one level deep, except that a
 * caller's venue, sale or price form replaces the preset's competing form (PRESET_FORM_GROUPS).
 * @param {{input: Object}} preset @param {Object} input
 */
export function withPreset(preset, input) {
  const base = preset && preset.input ? preset.input : {};
  const out = { ...base };
  for (const [k, v] of Object.entries(input ?? {})) {
    if (v !== null && typeof v === 'object' && !Array.isArray(v) && base[k] !== null && typeof base[k] === 'object' && !Array.isArray(base[k])) {
      const merged = { ...base[k] };
      const group = PRESET_FORM_GROUPS[k];
      if (group && group.trigger.some((g) => Object.prototype.hasOwnProperty.call(v, g))) for (const g of group.drop) delete merged[g];
      out[k] = Object.assign(merged, v);
    } else out[k] = v;
  }
  return out;
}

/**
 * Resolve a parsed presets.json: every {"$series": name} becomes the shared array it names. Returns the presets list.
 * Browser: `resolvePresets(await (await fetch('presets.json')).json())`. Node: `resolvePresets(JSON.parse(readFileSync(path, 'utf8')))`.
 * @param {{series: Object<string, Array>, presets: Array}} file
 */
export function resolvePresets(file) {
  if (!file || !Array.isArray(file.presets)) throw new Error('resolvePresets: not a presets file');
  const series = file.series ?? {};
  const walk = (v) => {
    if (Array.isArray(v)) return v.map(walk);
    if (v !== null && typeof v === 'object') {
      if (typeof v.$series === 'string' && Object.keys(v).length === 1) {
        const s = series[v.$series];
        if (!Array.isArray(s)) throw new Error(`resolvePresets: unknown series ${v.$series}`);
        return s.map(walk);
      }
      const o = {};
      for (const [k, x] of Object.entries(v)) o[k] = walk(x);
      return o;
    }
    return v;
  };
  return file.presets.map(walk);
}
