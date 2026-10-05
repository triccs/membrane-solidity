// The replay grid: which Membrane cells the build runs (spec §4.4, §4.6, §4.7, §6.1, §6.3, §11 steps 3–5, MQ-5).
//
// The full factorial of the requested dimensions (events × oracles × class/M points × LTV maps × return legs × policies ×
// size lines × fill rules × Transmuter scenarios × rate scenarios × keeper latencies) over every cluster member is
// millions of replays. The RELEASE grid is a factorial core plus one-at-a-time blocks around a reference point (spec §12:
// "change one thing at a time"). Every cell it writes holds ALL of its replays (each cluster member × the block's
// keeper-latency grid); what the release omits is whole cells, listed in MANIFEST.json `grid`. `--grid=full` runs the
// factorial.
//
// Reference point (every block holds it unless the block varies that dimension): oracle `incumbent`, return_leg `master`,
// policy `baseline`, size line 1x, fill_rule `back` (spec §4.7: headlines use back), TM-unbound, synthetic vault b0,
// k_exp = 3,600 s; headline numbers quote the leg's base rate scenario (MR-CODE / MR-CARRY ov0).
//
// Rate scenarios do not enter the engine (rates.ts RATE_NOT_IN_ENGINE): one engine run per cell spec writes one row
// family per rate scenario. Every release block has `rates: 'all'` (every scenario the leg allows, rates.ts
// RATE_VARIANTS), so every cell has the MR-DESIGN siblings the clean-story Material test needs (spec §11); the extra rows
// cost no engine runs.

import type { FillBound } from '../common/contracts.ts';
import type { LtvMap, OracleId, PolicyScenario, ServeRank, TmScenario, WindowClass } from '../schema.ts';
import { E4_ORACLES } from './paths.ts';
import type { E4Event } from './paths.ts';
import { ONE_BLOCK_S, K_EXP_GRID_S, K_FIRST_GRID_S, WINDOW_PRESETS, BORROW_LTV_GAP } from '../membrane/params.ts';
import { BASE_VARIANT, FULL_RATE_VARIANTS, RATE_VARIANTS, variantKey } from './rates.ts';
import type { RateVariant } from './rates.ts';

/** One (window class, M) point of spec §3.1 / MQ-5, with how M was set. */
export interface ClassPoint {
  windowClass: Exclude<WindowClass, 'n/a' | 'delayed_optin_instant'>;
  M: number;
  mUsed: 'temp_ltv' | 'cap';
}

/**
 * MQ-5 points for an undetermined collateral (PT-reUSD, sUSDe, USDe and the PTs have no listing, spec §3.1 table):
 *  - no-delay: bootstrap temp_ltv 0.88 (sUSDS's, DeployFullSystem.s.sol:256-271) and the 0.96 cap (Constants.sol:32);
 *  - delayed owner path: 0.86 (temp) and the 0.90 cap (Constants.sol:23);
 *  - delayed autonomous: M ≤ 0.40 for the 90-day onboarding window (MAX_STARTING_LTV, Constants.sol:189).
 */
export const CLASS_POINTS: readonly ClassPoint[] = [
  { windowClass: 'no_delay', M: 0.88, mUsed: 'temp_ltv' },
  { windowClass: 'no_delay', M: 0.96, mUsed: 'cap' },
  { windowClass: 'delayed_w04', M: 0.86, mUsed: 'temp_ltv' },
  { windowClass: 'delayed_w04', M: 0.90, mUsed: 'cap' },
  { windowClass: 'delayed_w95', M: 0.40, mUsed: 'temp_ltv' },
];
/** Kept name: the E4 grid uses the MQ-5 points above. */
export const E4_CLASS_POINTS = CLASS_POINTS;

export type SizePoint = { size: '1x'; rank: 'only' } | { size: '10x'; rank: Exclude<ServeRank, 'only'> };
export const SIZE_1X: SizePoint = { size: '1x', rank: 'only' };
export const SIZE_10X: readonly SizePoint[] = [
  { size: '10x', rank: 'first' }, { size: '10x', rank: 'median' }, { size: '10x', rank: 'last' },
];

export type RateSet = 'base' | 'all' | 'full';

export interface GridBlock {
  id: string;
  description: string;
  events: readonly E4Event[];
  oracles: readonly OracleId[];
  classes: readonly ClassPoint[];
  ltvMaps: readonly LtvMap[];
  legs: readonly ('master' | 'carry')[];
  /** Requested policies; each is run only where it can act (applicablePolicies). */
  policies: readonly PolicyScenario[];
  sizes: readonly SizePoint[];
  fills: readonly FillBound[];
  tms: readonly TmScenario[];
  rates: RateSet;
  kFirst: readonly number[];
  kExp: readonly number[];
}

/** Release k_exp: one value (3,600 s, the grid's slow keeper). The full grid runs both (K_EXP_GRID_S). */
export const RELEASE_K_EXP_S: readonly number[] = [3600];
/** The k_first grid of spec §4.1: 1 block (12 s), 60 s, 600 s. */
export const RELEASE_K_FIRST_S: readonly number[] = K_FIRST_GRID_S;

const BOTH: readonly E4Event[] = ['EV-4', 'EV-4s'];
const LTV_MAPS: readonly LtvMap[] = ['same_ltv', 'same_buffer'];
/**
 * The counterfactual policies the E4 grid runs beside baseline (each only where it can act, applicablePolicies):
 * OQ-15 F1 / F2, the two OQ-2 committed-partial-recall variants (spec §4.1, §8.2), and the carry_ban_12h sensitivity.
 */
export const E4_POLICIES: readonly PolicyScenario[] = [
  'restore_to_M_nodelay', 'restore_gap_scaled', 'commit_partial_recall_unpaid', 'commit_partial_recall_paid', 'carry_ban_12h',
];
const REF = { kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S } as const;

/**
 * The recall-ask scenarios (spec §8.2 "Recall sizing", OQ-18). `recall_to_B` is the owner's direction of 2026-10-05
 * (ask only D − B·C, the amount from the current LTV down to B; engine.ts RECALL_TO_B_SIZING), NOT BUILT: it runs beside
 * `baseline` in every release block that has baseline, so every baseline cell has its recall_to_B twin. `recall_to_cure`
 * (the ask sized to land at M after the cure-lane fees) is the lower bound; it runs in the policies block only (the
 * reference cells: incumbent oracle, 1x, back, TM-unbound, both legs).
 */
export const RECALL_TO_B: PolicyScenario = 'recall_to_B';
export const RECALL_TO_CURE: PolicyScenario = 'recall_to_cure';
/** baseline and its recall_to_B twin: the policies of every block that has baseline. */
export const WITH_RECALL_TO_B: readonly PolicyScenario[] = ['baseline', RECALL_TO_B];
/**
 * Policies whose (spec, cluster) groups share ONE bound pairing (spec §7.2): when any run of the family reads a paired
 * input (the venue past its pull end, or the sale model), every member of the family is written on both sides. A baseline
 * row and its recall_to_B / recall_to_cure twin then have cell keys that differ only in policy_scenario. A baseline group
 * paired by a sibling only has a worst twin equal to its best side (it read neither input; checked by the build).
 */
export const RECALL_ASK_FAMILY: ReadonlySet<PolicyScenario> = new Set<PolicyScenario>(['baseline', RECALL_TO_B, RECALL_TO_CURE]);

export const RELEASE_GRID: readonly GridBlock[] = [
  {
    id: 'core', description: 'every oracle × every class/M point × both LTV maps; master baseline and recall_to_B (owner direction 2026-10-05, not built) 1x back TM-unbound; every master rate scenario (MR-CODE and its MR-DESIGN siblings)',
    events: BOTH, oracles: E4_ORACLES, classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: WITH_RECALL_TO_B,
    sizes: [SIZE_1X], fills: ['back'], tms: ['TM-unbound'], rates: 'all', ...REF,
  },
  {
    id: 'carry', description: 'carry return leg: incumbent oracle, baseline and recall_to_B 1x back TM-unbound; every carry rate scenario (MR-CARRY ov0/ova and the MR-DESIGN siblings)',
    events: BOTH, oracles: ['incumbent'], classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['carry'], policies: WITH_RECALL_TO_B,
    sizes: [SIZE_1X], fills: ['back'], tms: ['TM-unbound'], rates: 'all', ...REF,
  },
  {
    id: 'policies', description: 'F1 restore_to_M_nodelay, F2 restore_gap_scaled, commit_partial_recall_unpaid / _paid (master), carry_ban_12h (carry), recall_to_cure (both legs, the recall-ask lower bound), incumbent oracle, 1x back',
    events: BOTH, oracles: ['incumbent'], classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master', 'carry'], policies: [...E4_POLICIES, RECALL_TO_CURE],
    sizes: [SIZE_1X], fills: ['back'], tms: ['TM-unbound'], rates: 'all', ...REF,
  },
  {
    id: 'transmuter', description: 'TM-launch-1 and TM-launch-10 (spec §6.1), master and carry, incumbent oracle, baseline and recall_to_B 1x back',
    events: BOTH, oracles: ['incumbent'], classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master', 'carry'], policies: WITH_RECALL_TO_B,
    sizes: [SIZE_1X], fills: ['back'], tms: ['TM-launch-1', 'TM-launch-10'], rates: 'all', ...REF,
  },
  {
    id: 'fill_bounds', description: 'the other §6.3 fill bounds (front, prorata), master baseline and recall_to_B 1x, incumbent oracle',
    events: BOTH, oracles: ['incumbent'], classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: WITH_RECALL_TO_B,
    sizes: [SIZE_1X], fills: ['front', 'prorata'], tms: ['TM-unbound'], rates: 'all', ...REF,
  },
  {
    id: 'size_10x', description: '10x line (subject + 9 cluster-median clones) at serve rank first/median/last, master baseline and recall_to_B back, incumbent oracle',
    events: BOTH, oracles: ['incumbent'], classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: WITH_RECALL_TO_B,
    sizes: SIZE_10X, fills: ['back'], tms: ['TM-unbound'], rates: 'all', ...REF,
  },
];

/** The full factorial (opt-in, `--grid=full`). */
export const FULL_GRID: readonly GridBlock[] = [
  {
    id: 'full_factorial', description: 'every requested dimension crossed',
    events: BOTH, oracles: E4_ORACLES, classes: CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master', 'carry'],
    policies: [...WITH_RECALL_TO_B, ...E4_POLICIES, RECALL_TO_CURE], sizes: [SIZE_1X, ...SIZE_10X], fills: ['back', 'front', 'prorata'],
    tms: ['TM-unbound', 'TM-launch-1', 'TM-launch-10'], rates: 'full', kFirst: K_FIRST_GRID_S, kExp: K_EXP_GRID_S,
  },
];

/** A small grid for tests and quick checks: two oracles, the 0.96 and 0.90 points, 1x and 10x-first. */
export const SMOKE_GRID: readonly GridBlock[] = [
  {
    id: 'smoke', description: 'test grid',
    events: BOTH, oracles: ['incumbent', 'fixed_curve'], classes: [CLASS_POINTS[1]!, CLASS_POINTS[3]!], ltvMaps: LTV_MAPS,
    legs: ['master', 'carry'], policies: [...WITH_RECALL_TO_B, ...E4_POLICIES, RECALL_TO_CURE], sizes: [SIZE_1X, SIZE_10X[0]!], fills: ['back'],
    tms: ['TM-unbound'], rates: 'all', kFirst: [ONE_BLOCK_S, 600], kExp: RELEASE_K_EXP_S,
  },
];

export const GRIDS: Readonly<Record<'release' | 'full' | 'smoke', readonly GridBlock[]>> = {
  release: RELEASE_GRID, full: FULL_GRID, smoke: SMOKE_GRID,
};

/**
 * Policies that can act in a (class, leg) cell (others would reproduce baseline exactly, or are not defined there):
 *  - restore_to_M_nodelay (OQ-15 F1) changes only a no-delay sale (engine.ts restoreToMTarget);
 *  - commit_partial_recall_unpaid / _paid (OQ-2) change only a delayed-class §4.1 mid-window call;
 *  - restore_gap_scaled (OQ-15 F2) changes B only where (1 − M)/4 < BORROW_LTV_GAP, i.e. M > 0.88;
 *  - carry_ban_12h (spec §3.3, §3.4) is a carry-line sensitivity: every class, carry legs only;
 *  - recall_to_B and recall_to_cure (spec §8.2 recall sizing, OQ-18) change the Step 1.5 ask: every class, both legs.
 * F1 / F2 / commit_partial_recall run on master only in the release (the policies block); carry_ban_12h on carry only;
 * recall_to_cure on both legs.
 */
export function applicablePolicies(cls: ClassPoint, leg: 'master' | 'carry', requested: readonly PolicyScenario[]): PolicyScenario[] {
  const instant = WINDOW_PRESETS[cls.windowClass].instant;
  return requested.filter((p) => {
    if (p === 'baseline') return true;
    if (p === 'restore_to_M_nodelay') return cls.windowClass === 'no_delay';
    if (p === 'commit_partial_recall_unpaid' || p === 'commit_partial_recall_paid') return !instant;
    if (p === 'restore_gap_scaled') return (1 - cls.M) / 4 < BORROW_LTV_GAP;
    if (p === 'carry_ban_12h') return leg === 'carry';
    if (p === RECALL_TO_B || p === RECALL_TO_CURE) return true;
    throw new Error(`applicablePolicies: policy ${p} is not part of the grid`);
  });
}

/** The rate variants a block writes for a leg. */
export function ratesFor(set: RateSet, leg: 'master' | 'carry'): readonly RateVariant[] {
  if (set === 'base') return [BASE_VARIANT[leg]];
  if (set === 'all') return RATE_VARIANTS[leg];
  return FULL_RATE_VARIANTS[leg];
}

/** One engine run family: everything but the cluster member, the keeper latencies and the rate scenarios. */
export interface CellSpec {
  block: string;
  event: E4Event;
  oracle: OracleId;
  cls: ClassPoint;
  ltvMap: LtvMap;
  leg: 'master' | 'carry';
  policy: PolicyScenario;
  size: SizePoint;
  fill: FillBound;
  tm: TmScenario;
  rates: readonly RateVariant[];
  kFirst: readonly number[];
  kExp: readonly number[];
}

export function cellSpecKey(c: Pick<CellSpec, 'event' | 'oracle' | 'cls' | 'ltvMap' | 'leg' | 'policy' | 'size' | 'fill' | 'tm'>): string {
  return [c.event, c.oracle, c.cls.windowClass, c.cls.M, c.ltvMap, c.leg, c.policy, c.size.size, c.size.rank, c.fill, c.tm].join('|');
}

/** The bound-pairing family of a spec: its cellSpecKey with the policy folded to 'recall_ask' for RECALL_ASK_FAMILY. */
export function pairingFamilyKey(c: Pick<CellSpec, 'event' | 'oracle' | 'cls' | 'ltvMap' | 'leg' | 'policy' | 'size' | 'fill' | 'tm'>): string {
  return cellSpecKey({ ...c, policy: (RECALL_ASK_FAMILY.has(c.policy) ? 'recall_ask' : c.policy) as PolicyScenario });
}

/**
 * Expand a grid into unique run specs. A spec named by two blocks holds the union of their latency grids and rate
 * variants (the first block that names it owns its `block` id). Non-baseline policies, Transmuter launch scenarios,
 * other fill bounds and 10x lines write base rates only unless their block asks for more.
 */
export function expandGrid(blocks: readonly GridBlock[]): CellSpec[] {
  const seen = new Map<string, CellSpec>();
  for (const b of blocks) {
    for (const event of b.events) for (const oracle of b.oracles) for (const cls of b.classes) for (const ltvMap of b.ltvMaps)
      for (const leg of b.legs) for (const policy of applicablePolicies(cls, leg, b.policies)) for (const size of b.sizes)
        for (const fill of b.fills) for (const tm of b.tms) {
          if (b.id === 'policies' && leg === 'carry' && policy !== 'carry_ban_12h' && policy !== RECALL_TO_CURE && policy !== 'baseline') continue;
          if (b.id === 'policies' && policy === 'baseline') continue;
          const c: CellSpec = { block: b.id, event, oracle, cls, ltvMap, leg, policy, size, fill, tm, rates: [...ratesFor(b.rates, leg)],
            kFirst: b.kFirst, kExp: b.kExp };
          const k = cellSpecKey(c);
          const prev = seen.get(k);
          if (!prev) seen.set(k, c);
          else {
            prev.kFirst = [...new Set([...prev.kFirst, ...c.kFirst])].sort((x, y) => x - y);
            prev.kExp = [...new Set([...prev.kExp, ...c.kExp])].sort((x, y) => x - y);
            const have = new Set(prev.rates.map(variantKey));
            prev.rates = [...prev.rates, ...c.rates.filter((v) => !have.has(variantKey(v)))];
          }
        }
  }
  return [...seen.values()];
}
