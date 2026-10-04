// E4 Curve reUSD/USDC (StableSwap-NG 0xf74c91…; spec §5 E4 address kit; §11 step 4 (0): the ESA's underlying leg is reUSD
// SY.exchangeRate × the 3,600 s TWAP of this pool's price_oracle(0)). curve_state: balances, A, fee, offpeg multiplier,
// stored_rates, the EMA / spot / last prices and two get_dy probes, at the Curve grid (blocks.ts curveGrid).
//
// reUSD NAV and price (documented here; CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy):
//   NAV: stored_rates()[0] = rate_multiplier (1e18 for 18 dp) × the pool's rate oracle answer / 1e18 (:431-468). The rate oracle's
//        address and method sit in the immutable `rate_oracles` (:194), which has no getter. SY-reUSD.exchangeRate() (asset =
//        USDC, 6 dp; SY.assetInfo()) reads the same NAV: 1,096,798 vs 1.096798580680906e18 at t0. reUSD itself (a 133-byte proxy,
//        "Re Protocol Deposit Token") answers no ERC-4626 / rate getter (convertToAssets, totalAssets, getRate, price,
//        pricePerShare, exchangeRate all revert at t0), so the NAV source on chain is the oracle behind those two readers.
//   Market price: price_oracle(0) is the EMA price of coin 1 (USDC) in rate-adjusted coin-0 units (:1313-1337,1445-1451), so
//        reUSD in USDC = (stored_rates[0] / 1e18) / (price_oracle(0) / 1e18); the spot twin uses get_p(0). Written as
//        reusd_px_usdc_ema / _spot; reusd_market_over_nav = 1e18 / price_oracle(0).

import type { ChainRow } from '../../chainStore.ts';
import type { RpcClient } from '../../rpc.ts';
import { units } from '../common.ts';
import { decodeCurvePoolState, CURVE_EXTRA_FN, type CurvePoolState } from '../curve.ts';
import { FN } from '../selectors.ts';
import type { TypedCall } from '../common.ts';
import { callPerBlock } from './calls.ts';
import { E4_VENUE_IDS } from './config.ts';
import type { E4Context } from './context.ts';
import type { GridPoint } from './blocks.ts';

function coinsOf(ctx: E4Context): [{ decimals: number }, { decimals: number }] {
  const [c0, c1] = ctx.curve.coins;
  if (!c0 || !c1) throw new Error('pull e4: the Curve pool needs two coins');
  return [c0, c1];
}

export function curveCalls(ctx: E4Context): TypedCall[] {
  const P = ctx.curve.pool;
  const [c0, c1] = coinsOf(ctx);
  return [
    { to: P, sig: FN.curveGetBalances.sig, returns: ['uint256[]'] },
    { to: P, sig: CURVE_EXTRA_FN.storedRates.sig, returns: ['uint256[]'] },
    { to: P, sig: CURVE_EXTRA_FN.A.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.APrecise.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.fee.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.offpegFeeMultiplier.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.maExpTime.sig, returns: ['uint256'] },
    { to: P, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.getP.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.lastPrice.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.emaPrice.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.virtualPrice.sig, returns: ['uint256'] },
    { to: P, sig: FN.totalSupply.sig, returns: ['uint256'] },
    { to: P, sig: FN.curveGetDy.sig, args: [0n, 1n, 10n ** BigInt(c0.decimals)], returns: ['uint256'] },
    { to: P, sig: FN.curveGetDy.sig, args: [1n, 0n, 10n ** BigInt(c1.decimals)], returns: ['uint256'] },
  ];
}

export async function pullCurveSeries(c: RpcClient, ctx: E4Context, blocks: readonly number[], log?: (m: string) => void): Promise<CurvePoolState[]> {
  return callPerBlock(c, blocks, () => curveCalls(ctx), decodeCurvePoolState, (d, t) => log?.(`e4 curve_state: ${d}/${t} calls`));
}

/** reUSD price in USDC from the pool's rate and a price (EMA or spot) of USDC in rate-adjusted reUSD (1e18 each). */
export function reusdPxUsdc(rate0: bigint, px: bigint | null): number | null {
  return px === null || px === 0n ? null : Number(rate0) / Number(px);
}

export const CURVE_STATE_COLUMNS = [
  'venue_id', 'block', 'ts', 'cadence', 'hour', 'balance_reusd_raw', 'balance_usdc_raw', 'balance_reusd', 'balance_usdc', 'stored_rate_reusd_raw',
  'stored_rate_usdc_raw', 'reusd_nav_usdc', 'A', 'A_precise', 'fee_1e10', 'offpeg_fee_multiplier_1e10', 'ma_exp_time', 'price_oracle_raw',
  'get_p_raw', 'last_price_raw', 'ema_price_raw', 'virtual_price_raw', 'lp_supply_raw', 'dy_1_reusd_to_usdc_raw', 'dy_1_usdc_to_reusd_raw',
  'reusd_px_usdc_ema', 'reusd_px_usdc_spot', 'reusd_market_over_nav', 'tvl_usdc',
] as const;

export function curveStateRows(ctx: E4Context, s: readonly CurvePoolState[], ts: ReadonlyMap<number, number>, grid: ReadonlyMap<number, GridPoint>): ChainRow[] {
  const [c0, c1] = coinsOf(ctx);
  return s.map((x) => {
    const [b0, b1] = x.balances as [bigint, bigint];
    const [r0, r1] = x.storedRates as [bigint, bigint];
    const nav = Number(r0) / 1e18;
    const ema = reusdPxUsdc(r0, x.priceOracle);
    return {
      venue_id: E4_VENUE_IDS.curve, block: x.block, ts: ts.get(x.block)!, cadence: grid.get(x.block)?.cadence ?? null, hour: grid.get(x.block)?.hour ?? null,
      balance_reusd_raw: b0, balance_usdc_raw: b1, balance_reusd: units(b0, c0.decimals), balance_usdc: units(b1, c1.decimals),
      stored_rate_reusd_raw: r0, stored_rate_usdc_raw: r1, reusd_nav_usdc: nav, A: x.A, A_precise: x.APrecise, fee_1e10: x.fee,
      offpeg_fee_multiplier_1e10: x.offpegFeeMultiplier, ma_exp_time: x.maExpTime, price_oracle_raw: x.priceOracle, get_p_raw: x.getP,
      last_price_raw: x.lastPrice, ema_price_raw: x.emaPrice, virtual_price_raw: x.virtualPrice, lp_supply_raw: x.lpSupply,
      dy_1_reusd_to_usdc_raw: x.dy01, dy_1_usdc_to_reusd_raw: x.dy10, reusd_px_usdc_ema: ema, reusd_px_usdc_spot: reusdPxUsdc(r0, x.getP),
      reusd_market_over_nav: x.priceOracle === 0n ? null : 1e18 / Number(x.priceOracle),
      tvl_usdc: units(b0, c0.decimals) * (ema ?? nav) + units(b1, c1.decimals),
    };
  });
}
