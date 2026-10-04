// Fill-rule bounds (spec §6.3) on a hand-built block sequence. Every expected number below is derived by hand in the
// comment next to it from the spec formulas.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { createFill, fillRequests } from '../src/venues/fill.ts';
import type { BlockFlows } from '../src/venues/fill.ts';

const close = (a: number, b: number, tol = 1e-9) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

// Block 100: Λ_start 1000, no inflow, 600 withdrawn + 300 borrowed by others → Λ_end 100.
// Block 102: Λ_start 100 (observed), 1000 supplied → Λ_end 1100.
const flows: BlockFlows[] = [
  { block: 100, startLiquidity: 1000, inflows: 0, withdraws: 600, borrows: 300, endLiquidity: 100 },
  { block: 102, startLiquidity: 100, inflows: 1000, withdraws: 0, borrows: 0, endLiquidity: 1100 },
];

describe('fill bounds at one block equal the spec formulas', () => {
  it('front: m = min(r, Λ_start) = min(500, 1000) = 500', () => {
    const [r] = fillRequests('front', flows, [{ block: 100, usd: 500 }]);
    assert.equal(r.filled, 500);
  });
  it('back: m = min(r, Λ_end) = min(500, 100) = 100', () => {
    const [r] = fillRequests('back', flows, [{ block: 100, usd: 500 }]);
    assert.equal(r.filled, 100);
  });
  it('prorata: m = min(r, V·r/(r + Q)) = 1000·500/1400 = 357.142857…', () => {
    const [r] = fillRequests('prorata', flows, [{ block: 100, usd: 500 }]);
    close(r.filled, (1000 * 500) / 1400);
    assert.equal(r.q, 900);
    assert.equal(r.v, 1000);
  });
  it('a request no larger than what is left after everyone is served fills in full under every bound', () => {
    const big: BlockFlows[] = [{ block: 1, startLiquidity: 10_000, inflows: 0, withdraws: 100, borrows: 0 }];
    for (const rule of ['front', 'prorata', 'back'] as const) assert.equal(fillRequests(rule, big, [{ block: 1, usd: 50 }])[0].filled, 50);
  });
});

describe('displaced demand carries to b+1 and competes again', () => {
  it('front: others get 500 of 900 at block 100; 400 re-queues; a carry-only block 101 finds 0; block 102 serves it first', () => {
    const f = createFill('front', flows);
    assert.equal(f.request(100, 500).filled, 500);
    // Block 102: Λc_start = observed 100 + X(−100) = 0, so front gets 0 (front only draws the start liquidity).
    const r2 = f.request(102, 300);
    assert.equal(r2.lambdaStart, 0);
    assert.equal(r2.filled, 0);
    const rows = f.finish();
    const b100 = rows.find((r) => r.block === 100)!;
    assert.equal(b100.othersServed, 500);
    assert.equal(b100.displacedOut, 400);
    const b101 = rows.find((r) => r.block === 101)!;
    assert.equal(b101.carryOnly, true);
    assert.equal(b101.lambdaStart, 0);       // observed 100 − Membrane's 500 + the 400 that never left = 0
    assert.equal(b101.othersServed, 0);
    const b102 = rows.find((r) => r.block === 102)!;
    assert.equal(b102.carryIn, 400);
    assert.equal(b102.othersServed, 400);    // V = 0 + 1000; carry served before nothing else competes
    assert.equal(b102.lambdaEnd, 600);       // 0 + 1000 − 0 − 400
    assert.equal(f.offset(), -500);          // counterfactual 600 vs observed 1100
    assert.equal(f.displaced(), 0);
  });
  it('back: Membrane goes last, nobody is displaced, and block 102 serves 300 from the inflow', () => {
    const f = createFill('back', flows);
    assert.equal(f.request(100, 500).filled, 100);
    const r2 = f.request(102, 300);
    assert.equal(r2.lambdaStart, 0);         // observed 100 − Membrane's 100
    assert.equal(r2.filled, 300);            // V = 1000, Q = 0
    f.finish();
    assert.equal(f.offset(), -400);
  });
  it('prorata: 257.14 displaced at block 100 comes back at block 102 and shares V = 1000 with r = 300', () => {
    const f = createFill('prorata', flows);
    f.request(100, 500);
    const r2 = f.request(102, 300);
    close(r2.q, 900 - (1000 * 900) / 1400);  // carry = Q − V·Q/(r + Q)
    close(r2.filled, 300);                   // min(300, 1000·300/(300 + 257.14)) = 300
    const rows = f.finish();
    close(rows.find((r) => r.block === 102)!.othersServed, 900 - (1000 * 900) / 1400);
  });
});

describe('several Membrane requests in one block are first-come on the block aggregate', () => {
  it('front: 600 then 600 against Λ_start 1000 → 600, 400', () => {
    const f = createFill('front', flows);
    assert.equal(f.request(100, 600).filled, 600);
    assert.equal(f.request(100, 600).filled, 400);
  });
  it('prorata: 500 then 500 → A(500) = 357.14, then A(1000) − 357.14 = 526.32 − 357.14', () => {
    const f = createFill('prorata', flows);
    const a = f.request(100, 500).filled;
    const b = f.request(100, 500).filled;
    close(a, (1000 * 500) / 1400);
    close(a + b, (1000 * 1000) / 1900);
  });
});

describe('guards', () => {
  it('forward-fills a request block with no loader row from the last observed end', () => {
    const f = createFill('front', [{ block: 10, startLiquidity: 50, inflows: 0, withdraws: 0, borrows: 0 }]);
    const r = f.request(20, 80);
    assert.equal(r.forwardFilled, true);
    assert.equal(r.filled, 50);
  });
  it('refuses a request before the first loader row (no observed state)', () => {
    assert.throws(() => fillRequests('front', flows, [{ block: 99, usd: 1 }]), /no loader row/);
  });
  it('refuses inconsistent loader rows', () => {
    assert.throws(() => createFill('front', [{ block: 1, startLiquidity: 10, inflows: 0, withdraws: 1, borrows: 0, endLiquidity: 10 }]), /endLiquidity/);
  });
  it('a paused venue fills 0', () => {
    const p: BlockFlows[] = [{ block: 5, startLiquidity: 1000, inflows: 0, withdraws: 0, borrows: 0, paused: true }];
    assert.equal(fillRequests('front', p, [{ block: 5, usd: 10 }])[0].filled, 0);
  });
  it('refuses going back in time', () => {
    const f = createFill('front', flows);
    f.request(102, 1);
    assert.throws(() => f.request(100, 1), /after block|already closed/);
  });
});
