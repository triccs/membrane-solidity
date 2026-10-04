// E4 calm history (spec §4.5 SALR components, §4.6 MR-DESIGN a-track y(t), §11 clean-story "Material" calm gap): at one block
// per UTC day for the 30 days before t0 (and t0's day) and one block per hour for the 24 h before t0 (blocks.ts calmTargets):
// both Morpho markets' borrow / supply rates (IRM borrowRateView, APR), the Pendle implied yield (spot and TWAPs) and
// SY.exchangeRate, each market's largest MetaMorpho vault share price (its supply APY between consecutive points), the reUSD/USDC
// price (Curve EMA and spot, and the NAV), and the Morpho oracle's PT price. The spec's calm window is 90 days; 30 are pulled
// (bound labeled on the table).

import type { ChainRow } from '../../chainStore.ts';
import type { RpcClient } from '../../rpc.ts';
import type { TypedCall, TypedResult } from '../common.ts';
import { CURVE_EXTRA_FN } from '../curve.ts';
import { MM_FN } from '../metamorpho.ts';
import { expectedMarketBalances, MORPHO_EXTRA_FN } from '../morpho.ts';
import { decodePendleFullState, impliedApy, PENDLE_TWAP_WINDOWS_S, ptPriceFromLnRate } from '../pendle.ts';
import { FN } from '../selectors.ts';
import { callAt, callPerBlock, type BlockCall } from './calls.ts';
import { E4_MARKETS, SECONDS_PER_YEAR } from './config.ts';
import type { E4Context } from './context.ts';
import { marketFromValues, oraclePx, perSecondToApr } from './morphoE4.ts';
import { pendleCalls } from './pendleE4.ts';
import { reusdPxUsdc } from './curveE4.ts';
import type { VaultsT0 } from './vaultsE4.ts';

const MARKET_RETURNS = ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'];

export interface CalmPoint { kind: 'daily' | 'hourly'; label: string; target_ts: number; block: number; ts: number }

export const CALM_COLUMNS = [
  'block', 'ts', 'kind', 'label', 'target_ts',
  'usdc_borrow_rate', 'usdc_supply_rate', 'usdc_utilization', 'usdc_rate_at_target_apr', 'usdc_total_supply_raw', 'usdc_total_borrow_raw',
  'usdt_borrow_rate', 'usdt_supply_rate', 'usdt_utilization', 'usdt_rate_at_target_apr', 'usdt_total_supply_raw', 'usdt_total_borrow_raw',
  'pendle_ln_implied_rate_raw', 'pendle_implied_apy', 'pendle_implied_apy_twap900', 'pendle_implied_apy_twap3600', 'pendle_pt_px_spot',
  'sy_exchange_rate_raw', 'pendle_total_pt_raw', 'pendle_total_sy_raw',
  'usdc_vault', 'usdc_vault_total_assets_raw', 'usdc_vault_total_supply_raw', 'usdc_vault_share_price', 'usdc_vault_apy_since_prev',
  'usdt_vault', 'usdt_vault_total_assets_raw', 'usdt_vault_total_supply_raw', 'usdt_vault_share_price', 'usdt_vault_apy_since_prev',
  'curve_price_oracle_raw', 'curve_get_p_raw', 'curve_stored_rate_reusd_raw', 'reusd_nav_usdc', 'reusd_px_usdc_ema', 'reusd_px_usdc_spot',
  'oracle_price_raw', 'oracle_px',
] as const;

/** Share price = (totalAssets / 10^assetDec) / (totalSupply / 10^vaultDec); null when either read failed or supply is 0. */
function sharePrice(ta: bigint | null, ts: bigint | null, assetDec: number, vaultDec: number): number | null {
  if (ta === null || ts === null || ts === 0n) return null;
  return (Number(ta) / 10 ** assetDec) / (Number(ts) / 10 ** vaultDec);
}

export async function pullCalmHistory(c: RpcClient, ctx: E4Context, points: readonly CalmPoint[], v: VaultsT0, log?: (m: string) => void): Promise<ChainRow[]> {
  const vaults = E4_MARKETS.map((m) => v.largest[m.key]);
  const blocks = points.map((p) => p.block);
  const opt = (r: TypedResult | undefined): bigint | null => (r && r.ok ? (r.values[0] as bigint) : null);
  const per = await callPerBlock(c, blocks, () => {
    const calls: TypedCall[] = [
      ...E4_MARKETS.map((m) => ({ to: ctx.morpho, sig: FN.morphoMarket.sig, args: [m.id], returns: MARKET_RETURNS })),
      ...pendleCalls(ctx),
      { to: ctx.curve.pool, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'] },
      { to: ctx.curve.pool, sig: CURVE_EXTRA_FN.getP.sig, args: [0n], returns: ['uint256'] },
      { to: ctx.curve.pool, sig: CURVE_EXTRA_FN.storedRates.sig, returns: ['uint256[]'] },
      { to: ctx.oracle.address, sig: FN.oraclePrice.sig, returns: ['uint256'] },
    ];
    for (const vault of vaults) {
      if (!vault) continue;
      calls.push({ to: vault, sig: MM_FN.totalAssets.sig, returns: ['uint256'] }, { to: vault, sig: FN.totalSupply.sig, returns: ['uint256'] });
    }
    return calls;
  }, (block, res) => ({ block, res }), (d, t) => log?.(`e4 calm: ${d}/${t} calls`));
  const nM = E4_MARKETS.length;
  const nP = pendleCalls(ctx).length;
  // round 2: IRM at each block for each market
  const markets = per.map((x) => E4_MARKETS.map((m, i) => {
    const r = x.res[i]!;
    if (!r.ok) throw new Error(`pull e4 calm: market(${m.key}) at ${x.block} failed`);
    return marketFromValues(r.values);
  }));
  const irmCalls: BlockCall[] = [];
  per.forEach((x, j) => E4_MARKETS.forEach((m, i) => {
    const s = markets[j]![i]!;
    irmCalls.push({
      block: x.block, to: ctx.markets[m.key].irm, sig: MORPHO_EXTRA_FN.irmBorrowRateView.sig, returns: ['uint256'],
      args: [[m.params.loanToken.toLowerCase(), m.params.collateralToken.toLowerCase(), m.params.oracle.toLowerCase(), m.params.irm.toLowerCase(), m.params.lltvWad],
        [s.totalSupplyAssets, s.totalSupplyShares, s.totalBorrowAssets, s.totalBorrowShares, s.lastUpdate, s.fee]],
    });
    irmCalls.push({ block: x.block, to: ctx.markets[m.key].irm, sig: MORPHO_EXTRA_FN.irmRateAtTarget.sig, args: [m.id], returns: ['int256'] });
  }));
  const irm = await callAt(c, irmCalls);
  const rows: ChainRow[] = [];
  const prevSp: Record<string, { sp: number; ts: number; kind: string } | null> = { usdc: null, usdt: null };
  per.forEach((x, j) => {
    const p = points[j]!;
    const row: Record<string, unknown> = { block: p.block, ts: p.ts, kind: p.kind, label: p.label, target_ts: p.target_ts };
    E4_MARKETS.forEach((m, i) => {
      const s = markets[j]![i]!;
      const brv = opt(irm[j * nM * 2 + i * 2]);
      const rat = opt(irm[j * nM * 2 + i * 2 + 1]);
      const util = s.totalSupplyAssets === 0n ? null : Number((s.totalBorrowAssets * 10n ** 18n) / s.totalSupplyAssets) / 1e18;
      const apr = perSecondToApr(brv);
      row[`${m.key}_borrow_rate`] = apr;
      row[`${m.key}_supply_rate`] = apr === null || util === null ? null : apr * util * (1 - Number(s.fee) / 1e18);
      row[`${m.key}_utilization`] = util;
      row[`${m.key}_rate_at_target_apr`] = perSecondToApr(rat);
      const acc = brv === null ? s : expectedMarketBalances(s, brv, BigInt(p.ts));
      row[`${m.key}_total_supply_raw`] = acc.totalSupplyAssets;
      row[`${m.key}_total_borrow_raw`] = acc.totalBorrowAssets;
    });
    const pres = x.res.slice(nM, nM + nP);
    let pst: ReturnType<typeof decodePendleFullState> | null = null;
    try { pst = decodePendleFullState(p.block, pres, PENDLE_TWAP_WINDOWS_S); } catch { pst = null; }
    const expiry = Number(ctx.pendle.expiry);
    row.pendle_ln_implied_rate_raw = pst?.storage.lastLnImpliedRate ?? null;
    row.pendle_implied_apy = pst ? impliedApy(pst.storage.lastLnImpliedRate) : null;
    const tw9 = pst?.lnRateTwap['900'] ?? null;
    const tw36 = pst?.lnRateTwap['3600'] ?? null;
    row.pendle_implied_apy_twap900 = tw9 === null ? null : impliedApy(tw9);
    row.pendle_implied_apy_twap3600 = tw36 === null ? null : impliedApy(tw36);
    row.pendle_pt_px_spot = pst ? ptPriceFromLnRate(pst.storage.lastLnImpliedRate, p.ts, expiry) : null;
    row.sy_exchange_rate_raw = pst?.syExchangeRate ?? null;
    row.pendle_total_pt_raw = pst?.state.totalPt ?? null;
    row.pendle_total_sy_raw = pst?.state.totalSy ?? null;
    let k = nM + nP;
    const po = opt(x.res[k++]);
    const gp = opt(x.res[k++]);
    const srr = x.res[k++]!;
    const rate0 = srr.ok ? ((srr.values[0] as bigint[])[0] ?? null) : null;
    const orc = opt(x.res[k++]);
    row.curve_price_oracle_raw = po;
    row.curve_get_p_raw = gp;
    row.curve_stored_rate_reusd_raw = rate0;
    row.reusd_nav_usdc = rate0 === null ? null : Number(rate0) / 1e18;
    row.reusd_px_usdc_ema = rate0 === null ? null : reusdPxUsdc(rate0, po);
    row.reusd_px_usdc_spot = rate0 === null ? null : reusdPxUsdc(rate0, gp);
    row.oracle_price_raw = orc;
    row.oracle_px = orc === null ? null : oraclePx(orc, ctx.markets.usdc.loanToken.decimals, ctx.markets.usdc.collateralToken.decimals);
    E4_MARKETS.forEach((m) => {
      const vault = v.largest[m.key];
      const st = vault ? v.states.get(vault) : undefined;
      const ta = vault ? opt(x.res[k++]) : null;
      const tsup = vault ? opt(x.res[k++]) : null;
      const sp = st ? sharePrice(ta, tsup, st.assetDecimals, st.vaultDecimals) : null;
      row[`${m.key}_vault`] = vault;
      row[`${m.key}_vault_total_assets_raw`] = ta;
      row[`${m.key}_vault_total_supply_raw`] = tsup;
      row[`${m.key}_vault_share_price`] = sp;
      const prev = prevSp[m.key];
      // supply APY between consecutive points of the same cadence (share price growth, annualized over 365 d)
      row[`${m.key}_vault_apy_since_prev`] = sp !== null && prev && prev.kind === p.kind && p.ts > prev.ts
        ? Math.pow(sp / prev.sp, SECONDS_PER_YEAR / (p.ts - prev.ts)) - 1 : null;
      prevSp[m.key] = sp === null ? null : { sp, ts: p.ts, kind: p.kind };
    });
    rows.push(row as ChainRow);
  });
  return rows;
}
