// Cooldown-asset exit (sUSDe) and the SaleModel factory (spec §6.2 "Cooldown asset" row, §3.5 "Sale", §5 cooldown note).
// Sources:
//   ETH = ethena-labs/bbp-public-assets@f3e56d5f06:contracts/contracts/StakedUSDeV2.sol (bug-bounty copy; spec §15 notes it
//         is not checked against deployed bytecode; the dynamic 1–7 day cooldown of March 2026 is a parameter here).
//   Membrane master 32056e97 contracts/vaults/DeploymentVaultUSDe.sol:143-148 (DV probe: 0 whenever the cooldown is on).

import type { SaleModel } from '../common/contracts.ts';
import type { DepthModel } from './curve.ts';

export const ETHENA_SOURCE = 'ethena-labs/bbp-public-assets@f3e56d5f06';

/** `MAX_COOLDOWN_DURATION = 90 days` (ETH:24). */
export const SUSDE_MAX_COOLDOWN_S = 90 * 86_400;

export interface CooldownLeg {
  /** Timestamp from which `unstake` pays the full amount; equal to requestTs when the cooldown is off. */
  availableAtTs: number;
  /** Assets deliverable by the horizon (0 or the full amount: the cooldown leg has no partial fill). */
  deliverableByHorizon: number;
  instant: boolean;
}

/**
 * sUSDe exit through the protocol at `requestTs`, evaluated at `horizonTs` (spec §6.2: 0 if cooldown_s exceeds the time to
 * the call; else full at t + cooldown).
 * - cooldownDuration = 0: ERC-4626 `withdraw`/`redeem` work at once (ensureCooldownOff, ETH:29-31, 54-75).
 * - cooldownDuration > 0: `cooldownShares` sets cooldownEnd = t + cooldownDuration (ETH:109-114) and `unstake` pays once
 *   block.timestamp ≥ cooldownEnd (ETH:80-85).
 */
export function susdeCooldownLeg(assets: number, cooldownS: number, requestTs: number, horizonTs: number): CooldownLeg {
  if (cooldownS < 0 || cooldownS > SUSDE_MAX_COOLDOWN_S) throw new Error(`susde: cooldown ${cooldownS}s outside [0, 90 days] (ETH:122-125)`);
  if (horizonTs < requestTs) throw new Error('susde: horizon before request');
  if (cooldownS === 0) return { availableAtTs: requestTs, deliverableByHorizon: assets, instant: true };
  const availableAtTs = requestTs + cooldownS;
  return { availableAtTs, deliverableByHorizon: horizonTs >= availableAtTs ? assets : 0, instant: false };
}

/**
 * What a Membrane `DeploymentVaultUSDe` reports liquid (DeploymentVaultUSDe.sol:143-148): 0 whenever the cooldown is
 * on, else min(maxWithdraw, previewRedeem(balance)). No such DV over real sUSDe can be created today (B3); this backs
 * the `susde_dv_fixed` counterfactual only.
 */
export function susdeDvVenueLiquid(cooldownS: number, maxWithdraw: number, stakedAssets: number): number {
  if (cooldownS > 0) return 0;
  return Math.max(0, Math.min(maxWithdraw, stakedAssets));
}

/** What to do when a sale is larger than the depth model can fill. The caller must choose; there is no default. */
export type UnfillablePolicy = { kind: 'throw' } | { kind: 'discount'; discount: number; label: string };

export interface DepthSaleModel extends SaleModel {
  ref: 'mid' | 'nav';
  /** Sales the model could not fill and that the policy priced, for reporting beside the proxy label. */
  unfillable(): { block: number; usd: number }[];
}

/**
 * Turn per-block depth models into the engine's SaleModel (contracts.ts): discount(block, usd) = the realized slippage
 * of selling `usd` on that block's model (spec §3.5: pre-launch all of X goes to the sell wall, fill_rule = back,
 * proxy = bound_worst). The discount is measured against the model's reference (`ref`): build the models with
 * ref = 'nav' when the engine values X at the oracle mark. A model whose DEX is drained between calls must be rebuilt
 * per block by `modelAt` (amm_recovery = full) or carry the earlier sales (amm_recovery = none); this factory does not
 * stack sales itself.
 */
export function saleModelFromDepth(
  modelAt: (block: number) => DepthModel,
  opts: { ref: 'mid' | 'nav'; onUnfillable: UnfillablePolicy },
): DepthSaleModel {
  const misses: { block: number; usd: number }[] = [];
  return {
    ref: opts.ref,
    discount(block: number, usd: number): number {
      const m = modelAt(block);
      if (m.ref !== opts.ref) throw new Error(`saleModelFromDepth: model ${m.id} has ref ${m.ref}, expected ${opts.ref}`);
      const s = m.slippageFor(usd);
      // A negative value is a premium (the market pays above the reference); it is returned as is, not clamped.
      if (s !== null) return s;
      if (opts.onUnfillable.kind === 'throw') throw new Error(`saleModelFromDepth: ${m.id} cannot fill $${usd} at block ${block}`);
      misses.push({ block, usd });
      return opts.onUnfillable.discount;
    },
    unfillable(): { block: number; usd: number }[] { return [...misses]; },
  };
}
