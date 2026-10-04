// The E4 replay grid: which Membrane cells the build runs (spec §4.4, §4.7, §11 steps 3–4, MQ-5).
//
// The full factorial of the requested dimensions (2 events × 7 oracles × 5 class/M points × 2 LTV maps × 2 return legs ×
// up to 3 policies × 4 size lines × 3 keeper latencies × 2 venue-liquidity sides) over 149 cluster members is ~4 M
// replays, far past what a committed data release can hold. The RELEASE grid is a factorial core plus one-at-a-time
// blocks around a reference point (the spec's own rule for search: "change one thing at a time", §12). Every cell it
// writes holds ALL of its replays (each cluster member × the keeper-latency grid), so medians and ranges are complete
// per cell; what the release omits is whole cells, listed in MANIFEST.json `grid`. `--grid=full` runs the factorial.
//
// Reference point (every block holds it unless the block varies that dimension): oracle `incumbent` (the market's own
// oracle, the one that liquidated), return_leg `master`, policy `baseline`, size line 1x, fill_rule `back`,
// TM-unbound, synthetic vault b0, k_exp = 3,600 s, venue liquidity `worst` (see e4.ts VENUE_LIQUIDITY_PROXY).

import type { LtvMap, OracleId, PolicyScenario, ServeRank, WindowClass } from '../schema.ts';
import { E4_ORACLES } from './paths.ts';
import type { E4Event } from './paths.ts';
import { ONE_BLOCK_S, K_EXP_GRID_S, K_FIRST_GRID_S, WINDOW_PRESETS, BORROW_LTV_GAP } from '../membrane/params.ts';

/** One (window class, M) point of spec §3.1 / MQ-5, with how M was set. */
export interface ClassPoint {
  windowClass: Exclude<WindowClass, 'n/a' | 'delayed_optin_instant'>;
  M: number;
  mUsed: 'temp_ltv' | 'cap';
}

/**
 * MQ-5 points for an undetermined collateral (PT-reUSD has no listing, spec §3.1 table):
 *  - no-delay: bootstrap temp_ltv 0.88 (sUSDS's, DeployFullSystem.s.sol:256-271) and the 0.96 cap (Constants.sol:32);
 *  - delayed owner path: 0.86 (temp) and the 0.90 cap (Constants.sol:23);
 *  - delayed autonomous: M ≤ 0.40 for the 90-day onboarding window (MAX_STARTING_LTV, Constants.sol:189) — the most
 *    the autonomous path allows at an event inside that window, so 0.40.
 */
export const E4_CLASS_POINTS: readonly ClassPoint[] = [
  { windowClass: 'no_delay', M: 0.88, mUsed: 'temp_ltv' },
  { windowClass: 'no_delay', M: 0.96, mUsed: 'cap' },
  { windowClass: 'delayed_w04', M: 0.86, mUsed: 'temp_ltv' },
  { windowClass: 'delayed_w04', M: 0.90, mUsed: 'cap' },
  { windowClass: 'delayed_w95', M: 0.40, mUsed: 'temp_ltv' },
];

export type VenueBound = 'best' | 'worst';
export type SizePoint = { size: '1x'; rank: 'only' } | { size: '10x'; rank: Exclude<ServeRank, 'only'> };
export const SIZE_1X: SizePoint = { size: '1x', rank: 'only' };
export const SIZE_10X: readonly SizePoint[] = [
  { size: '10x', rank: 'first' }, { size: '10x', rank: 'median' }, { size: '10x', rank: 'last' },
];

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
  kFirst: readonly number[];
  kExp: readonly number[];
  bounds: readonly VenueBound[];
}

/** Release k_exp: one value (3,600 s, the grid's slow keeper). The full grid runs both (K_EXP_GRID_S). */
export const RELEASE_K_EXP_S: readonly number[] = [3600];
/** The k_first grid of spec §4.1 / the task: 1 block (12 s), 60 s, 600 s. */
export const RELEASE_K_FIRST_S: readonly number[] = K_FIRST_GRID_S;

const BOTH: readonly E4Event[] = ['EV-4', 'EV-4s'];
const LTV_MAPS: readonly LtvMap[] = ['same_ltv', 'same_buffer'];
const NON_BASELINE: readonly PolicyScenario[] = ['restore_to_M_nodelay', 'restore_gap_scaled', 'commit_partial_recall'];

export const RELEASE_GRID: readonly GridBlock[] = [
  {
    id: 'core_oracle_x_class', description: 'every oracle × every class/M point, both LTV maps, master baseline 1x, venue liquidity worst',
    events: BOTH, oracles: E4_ORACLES, classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: ['baseline'],
    sizes: [SIZE_1X], kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S, bounds: ['worst'],
  },
  {
    id: 'liquidity_best', description: 'venue liquidity best side (every Membrane request fills), master and carry, incumbent oracle',
    events: BOTH, oracles: ['incumbent'], classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master', 'carry'],
    policies: ['baseline'], sizes: [SIZE_1X], kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S, bounds: ['best'],
  },
  {
    id: 'policies', description: 'F1 restore_to_M_nodelay, F2 restore_gap_scaled, commit_partial_recall (master), incumbent oracle, worst',
    events: BOTH, oracles: ['incumbent'], classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: NON_BASELINE,
    sizes: [SIZE_1X], kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S, bounds: ['worst'],
  },
  {
    id: 'carry_worst', description: 'carry return leg, baseline and every applicable policy, incumbent oracle, worst',
    events: BOTH, oracles: ['incumbent'], classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['carry'],
    policies: ['baseline', ...NON_BASELINE], sizes: [SIZE_1X], kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S, bounds: ['worst'],
  },
  {
    id: 'size_10x', description: '10x line (subject + 9 cluster-median clones) at serve rank first/median/last, master baseline, incumbent oracle, worst',
    events: BOTH, oracles: ['incumbent'], classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master'], policies: ['baseline'],
    sizes: SIZE_10X, kFirst: RELEASE_K_FIRST_S, kExp: RELEASE_K_EXP_S, bounds: ['worst'],
  },
];

/** The full factorial (opt-in, `--grid=full`). */
export const FULL_GRID: readonly GridBlock[] = [
  {
    id: 'full_factorial', description: 'every requested dimension crossed',
    events: BOTH, oracles: E4_ORACLES, classes: E4_CLASS_POINTS, ltvMaps: LTV_MAPS, legs: ['master', 'carry'],
    policies: ['baseline', ...NON_BASELINE], sizes: [SIZE_1X, ...SIZE_10X], kFirst: K_FIRST_GRID_S, kExp: K_EXP_GRID_S,
    bounds: ['worst', 'best'],
  },
];

/** A small grid for tests and quick checks: two oracles, the 0.96 and 0.90 points, 1x and 10x-first. */
export const SMOKE_GRID: readonly GridBlock[] = [
  {
    id: 'smoke', description: 'test grid',
    events: BOTH, oracles: ['incumbent', 'fixed_curve'], classes: [E4_CLASS_POINTS[1], E4_CLASS_POINTS[3]], ltvMaps: LTV_MAPS,
    legs: ['master', 'carry'], policies: ['baseline', ...NON_BASELINE], sizes: [SIZE_1X, SIZE_10X[0]], kFirst: [ONE_BLOCK_S, 600],
    kExp: RELEASE_K_EXP_S, bounds: ['worst', 'best'],
  },
];

export const GRIDS: Readonly<Record<'release' | 'full' | 'smoke', readonly GridBlock[]>> = {
  release: RELEASE_GRID, full: FULL_GRID, smoke: SMOKE_GRID,
};

/**
 * Policies that can act in a class (others would reproduce baseline exactly, so they are not run):
 *  - restore_to_M_nodelay (OQ-15 F1) changes only a no-delay sale (engine.ts restoreToMTarget);
 *  - commit_partial_recall (OQ-2) changes only a delayed-class mid-window call (engine.ts TimerActive lane);
 *  - restore_gap_scaled (OQ-15 F2) changes B only where (1 − M)/4 < BORROW_LTV_GAP, i.e. M > 0.88 (params.ts effectiveGap).
 */
export function applicablePolicies(cls: ClassPoint, requested: readonly PolicyScenario[]): PolicyScenario[] {
  const instant = WINDOW_PRESETS[cls.windowClass].instant;
  return requested.filter((p) => {
    if (p === 'baseline') return true;
    if (p === 'restore_to_M_nodelay') return cls.windowClass === 'no_delay';
    if (p === 'commit_partial_recall') return !instant;
    if (p === 'restore_gap_scaled') return (1 - cls.M) / 4 < BORROW_LTV_GAP;
    throw new Error(`applicablePolicies: policy ${p} is not part of the E4 grid`);
  });
}

/** One Membrane run family: everything but the cluster member and the keeper latencies. */
export interface CellSpec {
  block: string;
  event: E4Event;
  oracle: OracleId;
  cls: ClassPoint;
  ltvMap: LtvMap;
  leg: 'master' | 'carry';
  policy: PolicyScenario;
  size: SizePoint;
  bound: VenueBound;
  kFirst: readonly number[];
  kExp: readonly number[];
}

export function cellSpecKey(c: CellSpec): string {
  return [c.event, c.oracle, c.cls.windowClass, c.cls.M, c.ltvMap, c.leg, c.policy, c.size.size, c.size.rank, c.bound].join('|');
}

/** Expand a grid into unique cell specs (the first block that names a spec owns it; later duplicates are dropped). */
export function expandGrid(blocks: readonly GridBlock[]): CellSpec[] {
  const seen = new Map<string, CellSpec>();
  for (const b of blocks) {
    for (const event of b.events) for (const oracle of b.oracles) for (const cls of b.classes) for (const ltvMap of b.ltvMaps)
      for (const leg of b.legs) for (const policy of applicablePolicies(cls, b.policies)) for (const size of b.sizes)
        for (const bound of b.bounds) {
          const c: CellSpec = { block: b.id, event, oracle, cls, ltvMap, leg, policy, size, bound, kFirst: b.kFirst, kExp: b.kExp };
          const k = cellSpecKey(c);
          const prev = seen.get(k);
          if (!prev) seen.set(k, c);
          else {
            // Merge latency grids so a cell named twice holds the union of its replays.
            prev.kFirst = [...new Set([...prev.kFirst, ...c.kFirst])].sort((a, b2) => a - b2);
            prev.kExp = [...new Set([...prev.kExp, ...c.kExp])].sort((a, b2) => a - b2);
          }
        }
  }
  return [...seen.values()];
}
