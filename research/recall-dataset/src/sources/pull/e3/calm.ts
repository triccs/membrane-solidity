// Calm history before EV-3 (spec §11 clean-story "Material" test: calm_gap_bps_yr needs pre-event net yields; §4.6
// a-track needs y₀; task: one block per UTC day for the 30 days before start, hourly for the 24 h before start).
// Per block: Core USDC and USDT supply / borrow APR and utilization; sUSDe → USDe exchange rate (sUSDe yield is its
// change); USDe/USDC on Curve (spot get_dy for 1 USDe and the pool's EMA price_oracle); sUSDS savings rate (ssr, chi);
// the largest MetaMorpho USDC vault's share price (convertToAssets of 1e12 shares; metamorpho.ts SHARE_PRICE_EXTRA_DECIMALS).
//
// Curve units (CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy:1313-1337,1427-1451):
// price_oracle(0) is coin 1 (USDC) in rate-adjusted coin-0 (USDe) units, 1e18; the USDe price in USDC is its inverse.
// sUSDS: ssr is the per-second savings rate in RAY; APY = (ssr / 1e27)^(365 d) − 1.

import { FN } from '../selectors.ts';
import { borrowUsageRatio, decodeReserveData, rayToApr, RESERVE_DATA_LEGACY } from '../aave.ts';
import type { RpcClient } from '../../rpc.ts';
import { blockAtOrBefore, callAt, mapLimit, mustAt, scaled, type PinnedCall } from './calls.ts';
import { CURVE_USDE_USDC, E3_CALM_DAYS, E3_CALM_HOURS, SUSDS } from './constants.ts';
import { SHARE_PRICE_EXTRA_DECIMALS } from './metamorpho.ts';
import { E3_FN } from './selectors.ts';

export interface CalmTarget { ts: number; grid: 'daily' | 'hourly' }

/** 00:00Z of each of the E3_CALM_DAYS UTC days before the start's UTC day; the top of each of the E3_CALM_HOURS hours before start. */
export function calmTargets(startTs: number, days = E3_CALM_DAYS, hours = E3_CALM_HOURS): CalmTarget[] {
  const day = Math.floor(startTs / 86_400) * 86_400;
  const out: CalmTarget[] = [];
  for (let k = days; k >= 1; k--) out.push({ ts: day - k * 86_400, grid: 'daily' });
  const hour = Math.floor(startTs / 3_600) * 3_600;
  const first = hour === startTs ? 1 : 0;
  for (let k = first + hours - 1; k >= first; k--) out.push({ ts: hour - k * 3_600, grid: 'hourly' });
  return out;
}

export interface CalmRefs {
  pool: string;
  usdc: { asset: string; variableDebtToken: string; decimals: number };
  usdt: { asset: string; variableDebtToken: string; decimals: number };
  susde: string; usdeDecimals: number;
  vault: string; vaultDecimals: number; vaultAssetDecimals: number;
}

export async function pullCalmHistory(c: RpcClient, start: { block: number; ts: number }, refs: CalmRefs): Promise<Record<string, unknown>[]> {
  const targets = calmTargets(start.ts);
  const found = await mapLimit(targets, 6, (t) => blockAtOrBefore(c, t.ts, start));
  const calls: PinnedCall[] = [];
  const per = (b: number): PinnedCall[] => [
    { to: refs.pool, sig: FN.getReserveData.sig, args: [refs.usdc.asset], returns: [RESERVE_DATA_LEGACY], block: b },
    { to: refs.pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [refs.usdc.asset], returns: ['uint128'], block: b },
    { to: refs.usdc.variableDebtToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: b },
    { to: refs.pool, sig: FN.getReserveData.sig, args: [refs.usdt.asset], returns: [RESERVE_DATA_LEGACY], block: b },
    { to: refs.pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [refs.usdt.asset], returns: ['uint128'], block: b },
    { to: refs.usdt.variableDebtToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: b },
    { to: refs.susde, sig: FN.convertToAssets.sig, args: [10n ** 18n], returns: ['uint256'], block: b },
    { to: CURVE_USDE_USDC, sig: FN.curveGetDy.sig, args: [0n, 1n, 10n ** BigInt(refs.usdeDecimals)], returns: ['uint256'], block: b },
    { to: CURVE_USDE_USDC, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'], block: b },
    { to: SUSDS, sig: E3_FN.ssr.sig, returns: ['uint256'], block: b },
    { to: SUSDS, sig: E3_FN.chi.sig, returns: ['uint256'], block: b },
    { to: refs.vault, sig: FN.convertToAssets.sig, args: [10n ** BigInt(refs.vaultDecimals + SHARE_PRICE_EXTRA_DECIMALS)], returns: ['uint256'], block: b },
  ];
  const N = per(0).length;
  for (const f of found) calls.push(...per(f.number));
  const r = await callAt(c, calls);
  return targets.map((t, i) => {
    const b = found[i]!.number;
    const at = (k: number, what: string) => mustAt(r[i * N + k]!, `${what} at ${b}`);
    const usdc = decodeReserveData(at(0, 'USDC getReserveData'));
    const usdcVub = at(1, 'USDC vub')[0] as bigint;
    const usdcDebt = at(2, 'USDC debt')[0] as bigint;
    const usdt = decodeReserveData(at(3, 'USDT getReserveData'));
    const usdtVub = at(4, 'USDT vub')[0] as bigint;
    const usdtDebt = at(5, 'USDT debt')[0] as bigint;
    const susdeRate = at(6, 'sUSDe convertToAssets')[0] as bigint;
    const dy = at(7, 'Curve get_dy')[0] as bigint;
    const po = at(8, 'Curve price_oracle')[0] as bigint;
    const ssr = at(9, 'sUSDS ssr')[0] as bigint;
    const chi = at(10, 'sUSDS chi')[0] as bigint;
    const mm = at(11, 'vault convertToAssets')[0] as bigint;
    return {
      grid: t.grid, target_ts: t.ts, block: b, ts: found[i]!.timestamp,
      usdc_supply_rate: rayToApr(usdc.currentLiquidityRate), usdc_borrow_rate: rayToApr(usdc.currentVariableBorrowRate),
      usdc_utilization: borrowUsageRatio(usdcDebt, usdcVub), usdc_vub_raw: usdcVub, usdc_debt_raw: usdcDebt, usdc_liquidity_index_ray: usdc.liquidityIndex,
      usdt_supply_rate: rayToApr(usdt.currentLiquidityRate), usdt_borrow_rate: rayToApr(usdt.currentVariableBorrowRate),
      usdt_utilization: borrowUsageRatio(usdtDebt, usdtVub), usdt_vub_raw: usdtVub, usdt_debt_raw: usdtDebt,
      susde_usde_per_share_raw: susdeRate, susde_usde_per_share: scaled(susdeRate, refs.usdeDecimals),
      usde_usdc_get_dy_raw: dy, usde_usdc_get_dy: scaled(dy, refs.usdc.decimals),
      curve_price_oracle0_raw: po, usde_usdc_ema: po === 0n ? null : 1 / scaled(po, 18),
      susds_ssr_ray: ssr, susds_apy: Math.expm1(Math.log1p(scaled(ssr - 10n ** 27n, 27)) * 365 * 86_400), susds_chi_ray: chi,
      mm_vault: refs.vault, mm_share_price_raw: mm, mm_share_price: scaled(mm, refs.vaultAssetDecimals + SHARE_PRICE_EXTRA_DECIMALS),
    };
  });
}
