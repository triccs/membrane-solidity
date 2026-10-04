// Synthetic CuratorVault — the recall venue (spec §4.2, §6.1; §3.3 bounds; B7, B15, B16).
//
// Implements RecallVenue for one USDC CuratorVault whose withdraw queue holds DeploymentVaults (DV) or direct
// ERC-4626 entries over external venues. Every rule cites master @ 32056e97 (contracts/vaults/CuratorVault.sol,
// contracts/vaults/DeploymentVaultBase.sol, contracts/Transmuter.sol) or carry @ 236cdf97.
//
// What the code does, and this model does too:
//   probe  retrievableCdt(owner) = min(depositPrincipal[owner], liquid)                     (CuratorVault.sol:1398-1404)
//          liquid = cdtBuffer + min(0.95·min(Ĝ, LProom), TM CDT − escrow)                  (_liquidCdtBounded :1525-1556)
//          Ĝ = idle + Σ queue maxWithdraw; a DV's maxWithdraw counts its CDT buffer         (DeploymentVaultBase.sol:452-457)
//          carry also deducts fee liabilities (carry CuratorVault.sol:1642-1650)
//   pull   repayUserDebt(owner, ask)                                                         (:1568-1700)
//          target = min(ask, owner's pooled claim) (:1590-1601); buffer first (:1609); gather idle, then
//          drain the queue head→tail (:1614-1625, _drainQueueInto :733-740); convert gathered USDC (:1641)
//          shares burned for the PRE-FEE value spent, rounded up, capped (:1667-1668);
//          depositPrincipal debited pro rata to shares burned (:1687, _debitPrincipalProRata :1749-1760).
//   DV     withdraw(amt): idle first, then the external venue, then the CDT buffer 1:1 (_payout :729-756).
//          The CuratorVault credits only the USDC balance delta (_withdrawFromVenue :1873-1884), so the CDT
//          part is STRANDED outside totalAssets (B7).
//
// Simplifications (each is a modeling choice, not a protocol fact):
//   - USD floats, CDT = $1, USDC = $1, no ERC-4626 virtual-share offset, no rounding, except that a USDC amount below
//     one token unit (params.ts USDC_UNIT_USD) is 0: a sub-unit float residue never gathers, converts, drains or strands.
//   - Gas is not metered; the two §3.3 gas bounds are a named option (ProbeGasBound).
//   - The DV's post-withdraw `_refillBuffer` (DeploymentVaultBase.sol:675-695) moves venue liquidity into DV
//     idle; it leaves dvIdle + venueLiquid unchanged, so it is not modeled.
//   - The synthetic vault is the DV's only depositor, so the DV claim never binds maxWithdraw.

import type { RecallPull, RecallVenue } from '../common/contracts.ts';
import type { PolicyScenario, TmScenario } from '../schema.ts';
import { DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, PROBE_HAIRCUT, subUnitZero } from './params.ts';
import {
  convertForRecall, instantCdt, makeTransmuter, probeLpRoom, executionLpRoom, publicFeeRate, undoTransmuterDelta,
} from './transmuter.ts';
import type { TransmuterDelta, TransmuterState } from './transmuter.ts';

// ---------------------------------------------------------------------------------------------------------
// External-venue seam (supplied by the venue layer)
// ---------------------------------------------------------------------------------------------------------

export interface ExternalPullContext {
  entryId: string;
  /** USD this entry already withdrew from its external venue in this block (Membrane's earlier pulls). */
  takenInBlockUsd: number;
  /** USD this entry withdrew from its external venue over the whole replay so far. */
  takenTotalUsd: number;
  /** The entry's remaining external position, USD at par. */
  positionUsd: number;
}

/**
 * venueLiquid seam, CUMULATIVE within a block and PARTIAL-FILL: return how much of a cumulative in-block request
 * of `cumulativeRequestUsd` the external venue could pay this entry in `block` (the fill-rule bound m(b) of spec
 * §6.3: front/back = min(r, Λ); pro-rata = min(r, V·r/(r + Q))). Monotone in r and ≤ r. The vault subtracts
 * what it already took in the block, so first-come draws see a shrinking venue; asking for the whole position
 * gives the venue's instant liquidity. Whether an over-sized withdraw pays partially or reverts is the entry's
 * `overAsk` rule, not this function's. Cross-block depletion is the venue layer's (ctx.takenTotalUsd).
 */
export type ExternalLiquidityFn = (block: number, cumulativeRequestUsd: number, ctx: ExternalPullContext) => number;

/**
 * What the DV's `_venueLiquid()` VIEW reports at the block's start state (the code probe: Aave
 * `USDC.balanceOf(aToken)` B1; ERC-4626 `maxWithdraw`, 0 for Morpho Vault V2 B2). The vault subtracts its
 * in-block pulls. Omit to probe with the execution function (a correct probe).
 */
export type ProbeLiquidityFn = (block: number, ctx: ExternalPullContext) => number;

/**
 * What a withdraw larger than the venue can pay does. Every DV variant caps the amount at its own
 * `_venueLiquid()` view and then calls a fixed-amount withdraw inside try/catch, so an over-ask pays 0
 * (DeploymentVaultAaveV3.sol:43-50, DeploymentVault4626.sol:42-49); the CuratorVault does the same for a direct
 * ERC-4626 entry (CuratorVault._withdrawFromVenue :1873-1884). 'partial' is for a venue model that fills part.
 */
export type OverAskRule = 'revert' | 'partial';
export const DV_OVER_ASK: OverAskRule = 'revert';

export interface QueueEntryInit {
  id: string;
  /** 'dv' = DeploymentVault (USDC idle + CDT buffer + external position); 'direct' = an ERC-4626 venue queued directly. */
  kind: 'dv' | 'direct';
  usdcIdle: number;
  cdtBuffer: number;
  externalPositionUsd: number;
  externalLiquidity: ExternalLiquidityFn;
  probeLiquidity?: ProbeLiquidityFn;
  overAsk: OverAskRule;
  /**
   * Called once per external withdrawal that COMMITTED (after the engine's call succeeded), never for probes,
   * dry runs or rolled-back pulls. Use it to advance a stateful venue model (e.g. a fill that tracks
   * Membrane's pulls across blocks); `externalLiquidity` itself must stay a pure query.
   */
  onExternalCommit?: (block: number, usd: number) => void;
}

/**
 * §3.3 gas bounds on the probe: 'all_entries' counts every queue entry; 'buffer_only_multi' returns the CDT
 * buffer alone whenever more than one entry is queued (the gas-cut walk, CuratorVault.sol:220-240,1530-1537).
 */
export type ProbeGasBound = 'all_entries' | 'buffer_only_multi';

/** Default probe gas bound for builders: count every entry. Spec §3.3 asks for both bounds as separate runs;
 *  with the synthetic vault's single queue entry the two coincide. */
export const DEFAULT_PROBE_GAS_BOUND: ProbeGasBound = 'all_entries';

/** Synthetic rule vaults owe no curator fee (curatorFeeWad = 0, spec §4.6) and no protocol leg is declared at
 *  deploy (spec §4.6 MR-CODE), so the carry probe's fee-liability deduction is 0. Modeling assumption. */
export const SYNTHETIC_CARRY_FEE_LIABILITIES_USD = 0;

export interface CuratorVaultInit {
  id: string;
  returnLeg: 'master' | 'carry';
  /** 'probe_fixed' switches to the corrected probe; every other policy runs the code probe. */
  policy: PolicyScenario;
  transmuter: TransmuterState;
  owners: ReadonlyArray<{ owner: string; principalUsd: number }>;
  cvUsdcIdle: number;
  cvCdtBuffer: number;
  queue: ReadonlyArray<QueueEntryInit>;
  probeGasBound: ProbeGasBound;
  /** carry only: `_feeLiabilities()` (owedProtocol + unfunded curator fees) the probe deducts. */
  carryFeeLiabilitiesUsd?: number;
  /** Extra assumption labels (e.g. from the synthetic builder) reported by assumptionLabels(). */
  labels?: readonly string[];
}

interface OwnerAcct { shares: number; principal: number }

interface EntryState {
  id: string;
  kind: 'dv' | 'direct';
  usdcIdle: number;
  cdtBuffer: number;
  positionUsd: number;
  takenBlock: number;
  takenInBlockUsd: number;
  takenTotalUsd: number;
  strandedTotalUsd: number;
}

interface VaultState {
  owners: Map<string, OwnerAcct>;
  totalSupply: number;
  cvIdle: number;
  cvCdtBuffer: number;
  entries: EntryState[];
  strandedTotalUsd: number;
  transmuterFeeTotalUsd: number;
  deliveredTotalUsd: number;
}

interface TmCounters { lpSwappedIn: number; cdtInventory: number; recallFeesTaken: number }
/** Everything one pull can change: one owner account, the scalars and the (≤ 10) queue entries. */
interface Snapshot {
  owner: string;
  acct: OwnerAcct | null;
  totalSupply: number;
  cvIdle: number;
  cvCdtBuffer: number;
  entries: EntryState[];
  strandedTotalUsd: number;
  transmuterFeeTotalUsd: number;
  deliveredTotalUsd: number;
}
interface ExternalTake { entryId: string; block: number; usd: number }
interface JournalEntry {
  before: Snapshot; tmDelta: TransmuterDelta | null; tmBefore: TmCounters; tmAfter: TmCounters | null; external: ExternalTake[];
}

/** Read-only view of one owner's account. */
export interface OwnerView { shares: number; principalUsd: number; claimUsd: number }

/** Detailed record of the last pull (for logs and tests). */
export interface PullDetail extends RecallPull {
  ask: number;
  claimUsd: number;
  target: number;
  gathered: number;
  conversionFailure: string | null;
  sharesBurned: number;
  principalDebited: number;
}

function snapshot(s: VaultState, owner: string): Snapshot {
  const a = s.owners.get(owner);
  return {
    owner,
    acct: a ? { shares: a.shares, principal: a.principal } : null,
    totalSupply: s.totalSupply,
    cvIdle: s.cvIdle,
    cvCdtBuffer: s.cvCdtBuffer,
    entries: s.entries.map((e) => ({ ...e })),
    strandedTotalUsd: s.strandedTotalUsd,
    transmuterFeeTotalUsd: s.transmuterFeeTotalUsd,
    deliveredTotalUsd: s.deliveredTotalUsd,
  };
}

function restore(s: VaultState, b: Snapshot): void {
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

const ZERO_PULL: RecallPull = { delivered: 0, fromBuffer: 0, converted: 0, transmuterFee: 0, strandedCdt: 0, reverted: false };

export class CuratorVault implements RecallVenue {
  readonly id: string;
  readonly returnLeg: 'master' | 'carry';
  readonly policy: PolicyScenario;
  readonly transmuter: TransmuterState;
  readonly probeGasBound: ProbeGasBound;
  readonly carryFeeLiabilitiesUsd: number;
  readonly externalFns: ReadonlyMap<string, { exec: ExternalLiquidityFn; probe: ProbeLiquidityFn | null; overAsk: OverAskRule;
    onCommit: ((block: number, usd: number) => void) | null }>;
  pullExternal: ExternalTake[];
  readonly extraLabels: readonly string[];
  readonly overAskRules: readonly OverAskRule[];
  state: VaultState;
  journal: JournalEntry[];
  lastPull: PullDetail | null;

  constructor(init: CuratorVaultInit) {
    if (init.returnLeg !== 'master' && init.returnLeg !== 'carry') {
      throw new Error(`CuratorVault ${init.id}: return leg ${String(init.returnLeg)} has no code path`);
    }
    this.id = init.id;
    this.returnLeg = init.returnLeg;
    this.policy = init.policy;
    this.transmuter = init.transmuter;
    this.probeGasBound = init.probeGasBound;
    if (init.returnLeg === 'carry' && init.carryFeeLiabilitiesUsd === undefined) {
      throw new Error(`CuratorVault ${init.id}: carry needs carryFeeLiabilitiesUsd (use SYNTHETIC_CARRY_FEE_LIABILITIES_USD)`);
    }
    this.carryFeeLiabilitiesUsd = init.carryFeeLiabilitiesUsd ?? 0;
    const fns = new Map<string, { exec: ExternalLiquidityFn; probe: ProbeLiquidityFn | null; overAsk: OverAskRule;
      onCommit: ((block: number, usd: number) => void) | null }>();
    const owners = new Map<string, OwnerAcct>();
    let supply = 0;
    for (const o of init.owners) {
      if (!(o.principalUsd >= 0)) throw new Error(`CuratorVault ${init.id}: bad principal for ${o.owner}`);
      if (owners.has(o.owner)) throw new Error(`CuratorVault ${init.id}: duplicate owner ${o.owner}`);
      // Deposit at a 1:1 share price (ERC-4626 virtual offset ignored).
      owners.set(o.owner, { shares: o.principalUsd, principal: o.principalUsd });
      supply += o.principalUsd;
    }
    const entries: EntryState[] = init.queue.map((q) => {
      if (fns.has(q.id)) throw new Error(`CuratorVault ${init.id}: duplicate queue entry ${q.id}`);
      if (q.overAsk !== 'revert' && q.overAsk !== 'partial') throw new Error(`CuratorVault ${init.id}: entry ${q.id} needs overAsk`);
      fns.set(q.id, { exec: q.externalLiquidity, probe: q.probeLiquidity ?? null, overAsk: q.overAsk,
        onCommit: q.onExternalCommit ?? null });
      if (q.kind === 'direct' && (q.usdcIdle !== 0 || q.cdtBuffer !== 0)) {
        throw new Error(`CuratorVault ${init.id}: direct entry ${q.id} cannot hold idle or a CDT buffer`);
      }
      return { id: q.id, kind: q.kind, usdcIdle: q.usdcIdle, cdtBuffer: q.cdtBuffer, positionUsd: q.externalPositionUsd,
        takenBlock: -1, takenInBlockUsd: 0, takenTotalUsd: 0, strandedTotalUsd: 0 };
    });
    this.externalFns = fns;
    this.extraLabels = init.labels ?? [];
    this.overAskRules = init.queue.map((q) => q.overAsk);
    this.state = {
      owners, totalSupply: supply, cvIdle: init.cvUsdcIdle, cvCdtBuffer: init.cvCdtBuffer, entries,
      strandedTotalUsd: 0, transmuterFeeTotalUsd: 0, deliveredTotalUsd: 0,
    };
    this.journal = [];
    this.lastPull = null;
    this.pullExternal = [];
  }

  // ------------------------------------------------------------------------------------------------------
  // Views
  // ------------------------------------------------------------------------------------------------------

  /** totalAssets = idle + CDT buffer + Σ venue value (CuratorVault.sol:644-646); a DV's value is its whole
   *  totalAssets (sole depositor). Stranded DV CDT is outside it (B7). */
  totalAssets(): number {
    const s = this.state;
    let sum = s.cvIdle + s.cvCdtBuffer;
    for (const e of s.entries) sum += e.usdcIdle + e.cdtBuffer + e.positionUsd;
    return sum;
  }

  totalSupply(): number { return this.state.totalSupply; }

  owner(owner: string): OwnerView {
    const a = this.state.owners.get(owner);
    if (!a) return { shares: 0, principalUsd: 0, claimUsd: 0 };
    const sup = this.state.totalSupply;
    return { shares: a.shares, principalUsd: a.principal, claimUsd: sup > 0 ? (a.shares * this.totalAssets()) / sup : 0 };
  }

  entry(id: string): Readonly<EntryState> {
    const e = this.state.entries.find((x) => x.id === id);
    if (!e) throw new Error(`CuratorVault ${this.id}: no queue entry ${id}`);
    return e;
  }

  /** Modeling assumptions this vault's outputs rest on (proxy labels for the replay row). */
  assumptionLabels(): string[] {
    const l = [`vault_probe_gas_bound:${this.probeGasBound}`, `tm:${this.transmuter.scenario}`, ...this.extraLabels];
    if (this.transmuter.scenario === 'TM-launch-1' || this.transmuter.scenario === 'TM-launch-10') l.push('tm_launch_placeholder:OQ-8');
    if (this.returnLeg === 'carry') l.push(`carry_fee_liabilities_usd:${this.carryFeeLiabilitiesUsd}`);
    for (const r of new Set(this.overAskRules)) l.push(`venue_over_ask:${r}`);
    if (this.policy === 'probe_fixed') l.push('counterfactual:probe_fixed');
    return l;
  }

  strandedTotalUsd(): number { return this.state.strandedTotalUsd; }
  transmuterFeeTotalUsd(): number { return this.state.transmuterFeeTotalUsd; }
  pendingPulls(): number { return this.journal.length; }

  ctxOf(e: EntryState, block: number): ExternalPullContext {
    return { entryId: e.id, takenInBlockUsd: e.takenBlock === block ? e.takenInBlockUsd : 0,
      takenTotalUsd: e.takenTotalUsd, positionUsd: e.positionUsd };
  }

  /** What the external venue would pay this entry for its whole remaining position now (execution view). */
  execVenueLiquid(e: EntryState, block: number): number {
    if (!(e.positionUsd > 0)) return 0;
    const ctx = this.ctxOf(e, block);
    const fns = this.externalFns.get(e.id)!;
    const cum = fns.exec(block, ctx.takenInBlockUsd + e.positionUsd, ctx);
    return clamp(cum - ctx.takenInBlockUsd, 0, e.positionUsd);
  }

  /** `_venueLiquidSafe()` as the DV's view reports it (code probe). */
  probeVenueLiquid(e: EntryState, block: number): number {
    const fns = this.externalFns.get(e.id)!;
    if (fns.probe === null) return this.execVenueLiquid(e, block);
    const ctx = this.ctxOf(e, block);
    return clamp(fns.probe(block, ctx) - ctx.takenInBlockUsd, 0, e.positionUsd);
  }

  /** DV.maxWithdraw(vault) = min(claim, idle + cdtBuffer + venueLiquidSafe) (DeploymentVaultBase.sol:452-457);
   *  a direct entry: its maxWithdraw. `fixedProbe` drops the uncreditable CDT buffer (B7) and the code-probe
   *  liquidity (B1/B2). */
  maxWithdraw(e: EntryState, block: number, fixedProbe: boolean): number {
    const venueLiquid = fixedProbe ? this.execVenueLiquid(e, block) : this.probeVenueLiquid(e, block);
    if (e.kind === 'direct') return Math.min(e.positionUsd, venueLiquid);
    const claim = e.usdcIdle + e.cdtBuffer + e.positionUsd;
    const liquid = e.usdcIdle + (fixedProbe ? 0 : e.cdtBuffer) + venueLiquid;
    return Math.min(claim, liquid);
  }

  // ------------------------------------------------------------------------------------------------------
  // RecallVenue
  // ------------------------------------------------------------------------------------------------------

  /**
   * retrievableCdt(owner) (CuratorVault.sol:1398-1404 → _liquidCdtBounded :1525-1556; carry :1642-1650 →
   * CuratorIncentiveFacet.liquidCdtBounded :465-497). Under policy `probe_fixed` the corrected probe is used:
   * haircut = the live fee (master f(u), carry 0) instead of 5%; carry ignores the public LP room it is exempt
   * from; the DV CDT buffer and the code venue probe are replaced by what execution can deliver.
   */
  probe(block: number, owner: string): number {
    const s = this.state;
    const acct = s.owners.get(owner);
    const principal = acct ? acct.principal : 0;
    if (!(principal > 0)) return 0;
    const fixed = this.policy === 'probe_fixed';
    let liquid: number;
    if (!fixed && this.probeGasBound === 'buffer_only_multi' && s.entries.length > 1) {
      liquid = s.cvCdtBuffer;
    } else {
      let depositLiquid = s.cvIdle;
      for (const e of s.entries) depositLiquid += this.maxWithdraw(e, block, fixed);
      const tm = this.transmuter;
      let room: number;
      let haircut: number;
      if (this.returnLeg === 'master') {
        room = fixed ? executionLpRoom(tm) : probeLpRoom(tm);
        haircut = fixed ? publicFeeRate(tm) : PROBE_HAIRCUT;
      } else {
        room = fixed ? Infinity : probeLpRoom(tm);
        haircut = fixed ? 0 : PROBE_HAIRCUT;
      }
      const convertible = Math.min(depositLiquid, room);
      const net = Math.min(convertible * (1 - haircut), instantCdt(tm));
      liquid = s.cvCdtBuffer + net;
      if (this.returnLeg === 'carry') liquid = Math.max(0, liquid - this.carryFeeLiabilitiesUsd);
    }
    return Math.min(principal, liquid);
  }

  /** repayUserDebt(owner, ask). See the file header for the code path. */
  pull(block: number, owner: string, ask: number): RecallPull {
    const before = snapshot(this.state, owner);
    const tmBefore = tmCounters(this.transmuter);
    this.pullExternal = [];
    const s = this.state;
    const acct = s.owners.get(owner);
    const detail: PullDetail = { ...ZERO_PULL, ask, claimUsd: 0, target: 0, gathered: 0, conversionFailure: null,
      sharesBurned: 0, principalDebited: 0 };
    this.lastPull = detail;
    if (!acct || !(ask > 0)) return { ...ZERO_PULL };

    // STEP 0: cap at the owner's own pooled claim (CuratorVault.sol:1590-1601).
    const taPre = this.totalAssets();
    const supply = s.totalSupply;
    const sharesBefore = acct.shares;
    const claim = supply > 0 ? (sharesBefore * taPre) / supply : 0;
    const target = Math.min(ask, claim);
    detail.claimUsd = claim;
    detail.target = target;
    if (!(target > 0) || !(taPre > 0)) return { ...ZERO_PULL };

    // STEP 1: CDT buffer first (:1609-1610).
    const fromBuffer = Math.min(target, s.cvCdtBuffer);
    let valueSpent = fromBuffer;

    // STEP 2: gather idle, drain the queue if short, convert (:1612-1653). Whole USDC units only (subUnitZero).
    const stillNeeded = subUnitZero(target - fromBuffer);
    let cdtFromConversion = 0;
    let fee = 0;
    let converted = 0;
    let stranded = 0;
    let tmDelta: TransmuterDelta | null = null;
    if (stillNeeded > 0) {
      if (s.cvIdle < stillNeeded) stranded = this.drainQueue(block, stillNeeded - s.cvIdle);
      const gathered = subUnitZero(Math.min(stillNeeded, s.cvIdle));
      detail.gathered = gathered;
      if (gathered > 0) {
        const res = convertForRecall(this.transmuter, this.returnLeg, block, gathered);
        if (res.ok) {
          s.cvIdle -= gathered;
          cdtFromConversion = res.received;
          valueSpent += gathered;
          fee = res.fee;
          converted = gathered;
          tmDelta = res.delta;
        } else if (this.returnLeg === 'master') {
          // master: transmute in try/catch → idle restored, serve buffer only (:1641-1653).
          detail.conversionFailure = res.failure;
        } else {
          // carry: uncaught (carry CuratorVault.sol:1783-1792) → the whole repayUserDebt reverts (B16).
          restore(this.state, before);
          detail.conversionFailure = res.failure;
          const reverted: RecallPull = { ...ZERO_PULL, reverted: true };
          Object.assign(detail, reverted);
          return reverted;
        }
      }
    }

    const sent = fromBuffer + cdtFromConversion;
    if (!(sent > 0)) {
      // `if (sent == 0) return 0;` (:1655): the queue drain and any stranding persist.
      this.journal.push({ before, tmDelta, tmBefore, tmAfter: tmDelta ? tmCounters(this.transmuter) : null,
        external: this.pullExternal });
      s.strandedTotalUsd += stranded;
      const out: RecallPull = { ...ZERO_PULL, strandedCdt: stranded };
      Object.assign(detail, out);
      return out;
    }

    // STEP 3: burn shares for the PRE-FEE value spent, ceil, capped (:1659-1668); principal pro rata (:1687).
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
    this.journal.push({ before, tmDelta, tmBefore, tmAfter: tmDelta ? tmCounters(this.transmuter) : null,
      external: this.pullExternal });

    const out: RecallPull = { delivered: sent, fromBuffer, converted, transmuterFee: fee, strandedCdt: stranded, reverted: false };
    Object.assign(detail, out, { sharesBurned: burn, principalDebited: principalBefore - acct.principal });
    return out;
  }

  /**
   * Undo every pull since the last commit, newest first. Vault state is restored from its snapshot. The
   * Transmuter (possibly shared with other vaults) is restored exactly when nothing touched it since this pull,
   * else by the inverse delta (order-independent).
   */
  rollback(): void {
    const tm = this.transmuter;
    for (let i = this.journal.length - 1; i >= 0; i--) {
      const j = this.journal[i];
      restore(this.state, j.before);
      if (j.tmDelta === null) continue;
      const now = tmCounters(tm);
      if (j.tmAfter !== null && now.lpSwappedIn === j.tmAfter.lpSwappedIn && now.cdtInventory === j.tmAfter.cdtInventory
        && now.recallFeesTaken === j.tmAfter.recallFeesTaken) {
        tm.lpSwappedIn = j.tmBefore.lpSwappedIn;
        tm.cdtInventory = j.tmBefore.cdtInventory;
        tm.recallFeesTaken = j.tmBefore.recallFeesTaken;
      } else {
        undoTransmuterDelta(tm, j.tmDelta);
      }
    }
    this.journal = [];
  }

  /** Make every pull since the last commit permanent, then report its external withdrawals (onExternalCommit). */
  commit(): void {
    const j = this.journal;
    this.journal = [];
    for (const e of j) {
      for (const t of e.external) {
        const f = this.externalFns.get(t.entryId)!.onCommit;
        if (f !== null) f(t.block, t.usd);
      }
    }
  }

  // ------------------------------------------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------------------------------------------

  /**
   * _pullForWithdraw → _drainQueueInto(need) (CuratorVault.sol:733-740, :1820-1823): per entry,
   * amt = min(need, maxWithdraw) (_withdrawFromVenue :1873-1884); a DV pays idle, then its venue, then its CDT
   * buffer (DeploymentVaultBase._payout :729-756). Only USDC is credited; returns the stranded CDT (B7).
   */
  drainQueue(block: number, need: number): number {
    const s = this.state;
    let stranded = 0;
    for (const e of s.entries) {
      if (!(need > 0)) break;
      const maxW = this.maxWithdraw(e, block, false);
      const amt = subUnitZero(Math.min(need, maxW));
      if (!(amt > 0)) continue;
      let usdc = 0;
      let rem = amt;
      if (e.kind === 'dv') {
        const fromIdle = Math.min(rem, e.usdcIdle);
        e.usdcIdle -= fromIdle;
        usdc += fromIdle;
        rem -= fromIdle;
      }
      rem = subUnitZero(rem);
      if (rem > 0) {
        const got = this.externalPay(e, block, rem);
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

  /**
   * The DV's `_venueWithdraw(rem)`: cap the amount at its own `_venueLiquid()` view (the code probe), then a
   * fixed-amount withdraw that either pays in full or, under overAsk 'revert', pays 0
   * (DeploymentVaultAaveV3.sol:43-50; DeploymentVault4626.sol:42-49).
   */
  externalPay(e: EntryState, block: number, rem: number): number {
    if (!(e.positionUsd > 0) || !(rem > 0)) return 0;
    const fns = this.externalFns.get(e.id)!;
    const req = subUnitZero(Math.min(rem, e.positionUsd, this.probeVenueLiquid(e, block)));
    if (!(req > 0)) return 0;
    const ctx = this.ctxOf(e, block);
    const cum = fns.exec(block, ctx.takenInBlockUsd + req, ctx);
    let got = subUnitZero(clamp(cum - ctx.takenInBlockUsd, 0, req));
    if (fns.overAsk === 'revert' && got < req * (1 - 1e-12)) got = 0;
    if (got > 0) {
      this.pullExternal.push({ entryId: e.id, block, usd: got });
      e.positionUsd -= got;
      if (e.takenBlock !== block) { e.takenBlock = block; e.takenInBlockUsd = 0; }
      e.takenInBlockUsd += got;
      e.takenTotalUsd += got;
    }
    return got;
  }
}

function tmCounters(tm: TransmuterState): TmCounters {
  return { lpSwappedIn: tm.lpSwappedIn, cdtInventory: tm.cdtInventory, recallFeesTaken: tm.recallFeesTaken };
}

function clamp(x: number, lo: number, hi: number): number {
  if (!(x > lo)) return lo;
  return x > hi ? hi : x;
}

// ---------------------------------------------------------------------------------------------------------
// The synthetic vault of spec §6.1
// ---------------------------------------------------------------------------------------------------------

/** CuratorVault buffer variants (spec §6.1): b0 = bufferTargetWad 0 (CDT buffer = idle = 0); b5 = 5%. */
export type SyntheticBufferVariant = 'b0' | 'b5';
export const SYN_CV_BUFFER_FRACTION: Readonly<Record<SyntheticBufferVariant, number>> = { b0: 0, b5: 0.05 };
/**
 * Where the b5 buffer sits: USDC idle. `_refillBuffer` drains the queue into `idleLedger`
 * (CuratorVault.sol:722-727); the CDT buffer grows only from lender redemptions (:1073-1086), and the
 * synthetic vault has no lenders. Modeling assumption.
 */
export const SYN_B5_BUFFER_ASSET = 'usdc_idle' as const;

/**
 * Tracked AUM of a §6.1 synthetic vault: the principal its allocator credits (CuratorRegistry.creditAum, "allocator-
 * measured principal", carry CuratorRegistry.sol:787-800 @ 236cdf97), i.e. what the vault places in its queue entry: Σ less the
 * vault's own idle buffer (b0: Σ; b5: 0.95·Σ). Feeds the carry bond / bridge requirement (carryCoverage.ts, spec §4.4).
 */
export function syntheticTrackedAumUsd(depositors: ReadonlyArray<{ principalUsd: number }>, variant: SyntheticBufferVariant): number {
  const sigma = depositors.reduce((a, d) => a + d.principalUsd, 0);
  return sigma * (1 - SYN_CV_BUFFER_FRACTION[variant]);
}

export function syntheticVaultId(clusterId: string, venueId: string, variant: SyntheticBufferVariant): string {
  return `cv-syn-${clusterId}-${venueId}-${variant}`;
}

export interface SyntheticVaultParams {
  clusterId: string;
  /** External venue id; the DV entry id is `dv-<venueId>`. */
  venueId: string;
  variant: SyntheticBufferVariant;
  /** Subject first, then the N − 1 clones (each with its own owner and claim P_med), spec §4.4. */
  depositors: ReadonlyArray<{ owner: string; principalUsd: number }>;
  returnLeg: 'master' | 'carry';
  policy: PolicyScenario;
  /** Either a ready Transmuter (shared or on-chain) or a scenario to build with Σ. */
  transmuter?: TransmuterState;
  tm?: TmScenario;
  externalLiquidity: ExternalLiquidityFn;
  probeLiquidity?: ProbeLiquidityFn;
  /** Passed to the queue entry: called once per COMMITTED external withdrawal (a stateful fill advances on it). */
  onExternalCommit?: (block: number, usd: number) => void;
  /** 'direct' queues the external venue without a DV (counterfactual); default per spec §6.1 is a DV. */
  entryKind: 'dv' | 'direct';
}

/**
 * Build the §6.1 synthetic vault: depositors are only the cell's size-line positions (Σ = P + (N − 1)·P_med);
 * one queue entry with venueCap = Σ; a DV holds bufferBps = 500 with half pre-converted to CDT
 * (DeploymentVaultBase.sol:254-255): USDC idle = CDT buffer = 2.5% and the external position 95% of what it holds.
 */
export function buildSyntheticCuratorVault(p: SyntheticVaultParams): CuratorVault {
  const sigma = p.depositors.reduce((a, d) => a + d.principalUsd, 0);
  if (!(sigma > 0)) throw new Error('buildSyntheticCuratorVault: Σ must be > 0');
  const tm = p.transmuter ?? (p.tm !== undefined ? makeTransmuter(p.tm, sigma) : undefined);
  if (!tm) throw new Error('buildSyntheticCuratorVault: pass transmuter or tm');
  const cvIdle = sigma * SYN_CV_BUFFER_FRACTION[p.variant];
  const held = sigma - cvIdle;
  const dvBuf = p.entryKind === 'dv' ? held * (DV_BUFFER_BPS / 10_000) : 0;
  const entry: QueueEntryInit = {
    id: `dv-${p.venueId}`,
    kind: p.entryKind,
    usdcIdle: dvBuf * (1 - DV_BUFFER_CDT_SHARE),
    cdtBuffer: dvBuf * DV_BUFFER_CDT_SHARE,
    externalPositionUsd: held - dvBuf,
    externalLiquidity: p.externalLiquidity,
    probeLiquidity: p.probeLiquidity,
    overAsk: DV_OVER_ASK,
    onExternalCommit: p.onExternalCommit,
  };
  return new CuratorVault({
    id: syntheticVaultId(p.clusterId, p.venueId, p.variant),
    returnLeg: p.returnLeg,
    policy: p.policy,
    transmuter: tm,
    owners: p.depositors,
    cvUsdcIdle: cvIdle,
    cvCdtBuffer: 0,
    queue: [entry],
    probeGasBound: DEFAULT_PROBE_GAS_BOUND,
    carryFeeLiabilitiesUsd: p.returnLeg === 'carry' ? SYNTHETIC_CARRY_FEE_LIABILITIES_USD : undefined,
    labels: ['synthetic_curator_vault', `synthetic_cv_buffer:${p.variant}`,
      ...(p.variant === 'b5' ? [`b5_buffer_asset:${SYN_B5_BUFFER_ASSET}`] : []),
      ...(p.entryKind === 'direct' ? ['counterfactual:direct_queue_entry'] : [])],
  });
}
