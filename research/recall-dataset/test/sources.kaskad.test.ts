// kaskad loaders (.cache/kaskad @ ae1a3e5): counts and sums behind spec §5 E1 (799 liquidations, $117.35M, 99.1% in
// 40 min, USDe-family 3 / $39.9K, ETH −13.81% to $3,456.70 at 21:20:59Z).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  debtToCoverUnits, ethUsdAtBlock, loadKaskadEthUsd, loadKaskadLiquidatedWethUsers, loadKaskadOct10Liquidations,
  loadKaskadTrough, loadKaskadUsdeBook, summarizeLiquidations, usdeFamilyLiquidations, usdeStablePools,
} from '../src/sources/kaskad.ts';
import { E1_ANCHORS, EVENTS } from '../src/sources/events.ts';

const liq = loadKaskadOct10Liquidations();

test('oct10 liquidations: 799 events, $117.35M, inside the EV-1 window', () => {
  assert.equal(liq.from, EVENTS['EV-1'].start_block);
  assert.equal(liq.to, EVENTS['EV-1'].end_block);
  const s = summarizeLiquidations(liq.liquidations);
  assert.equal(s.count, 799);
  assert.equal(s.debtUsd.toFixed(0), '117353248');
  assert.equal(s.users, 545);
  assert.equal(liq.liquidations[0]!.block, E1_ANCHORS.firstAaveLiquidation.block);
  assert.equal(liq.liquidations[0]!.ts, E1_ANCHORS.firstAaveLiquidation.ts);
  assert.ok(liq.liquidations.every((l) => l.event_id === 'EV-1'));
});

test('99.1% of repaid debt fell in 40 min, 20:53–21:33Z (spec §5 E1)', () => {
  const t = (iso: string) => Date.parse(iso) / 1000;
  const all = summarizeLiquidations(liq.liquidations).debtUsd;
  const crash = summarizeLiquidations(liq.liquidations, (l) => l.ts >= t('2025-10-10T20:53:00Z') && l.ts < t('2025-10-10T21:34:00Z')).debtUsd;
  assert.equal((crash / all).toFixed(3), '0.991');
});

test('USDe-family collateral: 3 liquidations, $39.9K', () => {
  const u = usdeFamilyLiquidations(liq.liquidations);
  assert.equal(u.length, 3);
  assert.equal(Math.round(u.reduce((a, l) => a + l.debtUsd, 0)), 39_863);
  assert.deepEqual(u.map((l) => l.collateral).sort(), ['USDe', 'sUSDe', 'sUSDe']);
  const usdcLeg = u.find((l) => l.debt === 'USDC')!;
  assert.ok(Math.abs(debtToCoverUnits(usdcLeg, 6) - usdcLeg.debtUsd) / usdcLeg.debtUsd < 0.001, 'USDC debt priced ~$1');
});

test('ETH/USD path: 99 rounds, low $3,456.70 at block 23,549,973, −13.81% from the book price', () => {
  const e = loadKaskadEthUsd();
  assert.equal(e.rounds.length, 99);
  assert.equal(e.bookBlock, E1_ANCHORS.lastBeforeEthFell.block);
  assert.deepEqual(e.low, { block: E1_ANCHORS.ethLow.block, ts: E1_ANCHORS.ethLow.ts, priceUsd: 3456.7046 });
  assert.equal(e.drawdownBps, 1381);
  assert.equal(((1 - e.low.priceUsd / e.bookPriceUsd) * 100).toFixed(2), '13.81');
  // in-force rule: a tx at the top of block N sees rounds from blocks < N
  const first = e.rounds[0]!;
  assert.equal(ethUsdAtBlock(e, first.block), e.bookPriceUsd);
  assert.equal(ethUsdAtBlock(e, first.block, true), first.priceUsd);
  assert.equal(ethUsdAtBlock(e, e.low.block + 1), 3456.7046);
  assert.equal(ethUsdAtBlock(e, e.bookBlock), null);
  // USDe / sUSDe pinned by capped feeds (spec §5 E1)
  const usde = e.pinned.find((p) => p.symbol === 'USDe')!;
  assert.equal(usde.description, 'Capped USDT/USD');
  assert.equal(usde.bookPriceUsd, usde.lowPriceUsd);
  const susde = e.pinned.find((p) => p.symbol === 'sUSDe')!;
  assert.ok(Math.abs(susde.lowPriceUsd - 1.2020) < 0.0001);
});

test('trough: getUserAccountData at the ETH low for 4,640 book positions', () => {
  const t = loadKaskadTrough();
  assert.equal(t.block, 23_549_973);
  assert.equal(t.ts, E1_ANCHORS.ethLow.ts);
  assert.equal(t.rows.length, 4_640);
  assert.equal(t.rows.filter((r) => r.hf !== null && r.hf < 1).length, 69);
  assert.equal(loadKaskadLiquidatedWethUsers().length, 157);
});

test('USDe book (2026-09-26, not an event block): depth is a TVL proxy over 20 pools', () => {
  const b = loadKaskadUsdeBook();
  assert.equal(b.block, 26_060_816);
  assert.equal(b.depthUsd, 47_756_103);
  assert.equal(b.pools.length, 20);
  assert.equal(b.pools.reduce((a, p) => a + p.reserveUsd, 0), b.depthUsd);
  assert.equal(b.positions.length, 186);
  assert.equal(b.totals.debtUsd, 515_562_525.05);
  assert.ok(b.labels.some((l) => l.includes('not an event block')));
  const stable = usdeStablePools(b);
  assert.ok(stable.some((p) => p.address === '0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72'), 'Curve USDe/USDC from the E1 kit is listed');
  assert.ok(!stable.some((p) => p.name.startsWith('MNT')));
});

test('kaskad (block, ts) anchors are consistent and make the oct10 clock exact at every liquidation block', async () => {
  const { kaskadBlockAnchors } = await import('../src/sources/kaskad.ts');
  const { BlockClock } = await import('../src/sources/util.ts');
  const a = kaskadBlockAnchors();
  assert.equal(a.length, 799 + 99);
  const clock = new BlockClock(a); // throws if any pair is non-monotone
  for (const l of liq.liquidations.slice(0, 50)) assert.deepEqual(clock.blockAt(l.ts), { block: l.block, estimated: false });
  // blocks in the window average ≥ 12 s apart (missed slots only lengthen the spacing)
  const first = clock.anchors[0]!;
  const last = clock.anchors[clock.anchors.length - 1]!;
  assert.ok((last.ts - first.ts) / (last.block - first.block) >= 12);
});
