// Recall Coverage page script (inlined into site/recall-coverage.html by site/build-site.ts).
// It draws the charts from #chart-data (built from site/data/*.json), runs the coverage estimator on the form
// (#estimator-js is estimator/estimator.js, byte for byte, and exposes globalThis.RecallEstimator), and runs the
// shared tooltip. All data-driven text goes in through textContent, never innerHTML.

const RE = globalThis.RecallEstimator;
const DATA = JSON.parse(document.getElementById('chart-data').textContent);
const PRESETS = RE.resolvePresets(JSON.parse(document.getElementById('presets-data').textContent));
const SVGNS = 'http://www.w3.org/2000/svg';
const MINUS = '−';

// ---------------------------------------------------------------------------------------------------------------
// the recall ask the charts show: master's full-debt ask (today) or the to-B ask (owner direction 2026-10-05, OQ-18;
// not built). The choice is a per-viewer convenience: remembered in localStorage when it is available, never required.
// ---------------------------------------------------------------------------------------------------------------

const ASK_KEY = 'recall-coverage:ask';
let ASK = 'full_debt';
try { const v = window.localStorage.getItem(ASK_KEY); if (v === 'full_debt' || v === 'to_B') ASK = v; } catch (e) { /* storage unavailable: default */ }
const askListeners = [];
function onAsk(f) { askListeners.push(f); }
function setAsk(a, remember) {
  if (a !== 'full_debt' && a !== 'to_B') return;
  ASK = a;
  for (const el of document.querySelectorAll('input[name="recall-ask"]')) el.checked = el.value === a;
  for (const el of document.querySelectorAll('[data-ask]')) el.hidden = el.getAttribute('data-ask') !== a;
  document.documentElement.setAttribute('data-recall-ask', a);
  if (remember) { try { window.localStorage.setItem(ASK_KEY, a); } catch (e) { /* storage unavailable */ } }
  for (const f of askListeners) { try { f(a); } catch (e) { console.error('recall-coverage: ask listener failed', e); } }
}
const askLabel = (a) => (a === 'to_B' ? 'to-B ask (owner direction, not built)' : 'full-debt ask (master today)');

// ---------------------------------------------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------------------------------------------

/** HTML element; string children become text nodes. */
function h(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs ?? {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k === 'class') e.className = v;
    else if (k === 'style') e.setAttribute('style', v);
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else e.setAttribute(k, v === true ? '' : String(v));
  }
  for (const c of kids.flat()) if (c !== null && c !== undefined && c !== false) e.append(c instanceof Node ? c : document.createTextNode(String(c)));
  return e;
}
/** SVG element appended to parent. Colors go in `style` so var() tokens resolve in both themes. */
function s(tag, attrs, parent) {
  const e = document.createElementNS(SVGNS, tag);
  for (const [k, v] of Object.entries(attrs ?? {})) {
    if (v === null || v === undefined) continue;
    if (k === 'text') e.textContent = v;
    else e.setAttribute(k, String(v));
  }
  if (parent) parent.append(e);
  return e;
}
const sep = (x, d) => Math.abs(x).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
/** Same rule as site/conclusions.ts fmtNum('usd'): $1.44B, $36.14M, $945.8K, $5,229. */
function usd(v) {
  if (v === null || v === undefined || Number.isNaN(v)) return 'n/a';
  if (v === Infinity) return 'unlimited';
  const sg = v < 0 ? MINUS : '';
  const a = Math.abs(v);
  if (a >= 1e9) return `${sg}$${(a / 1e9).toFixed(2)}B`;
  if (a >= 1e6) return `${sg}$${(a / 1e6).toFixed(2)}M`;
  if (a >= 1e5) return `${sg}$${(a / 1e3).toFixed(1)}K`;
  return `${sg}$${sep(a, 0)}`;
}
const usdc = (v) => (v === null || v === undefined ? 'n/a' : `${v < 0 ? MINUS : ''}$${sep(v, 2)}`);
const int = (v) => sep(v, 0);
const pct = (v, d = 1) => `${v < 0 ? MINUS : ''}${sep(v * 100, d)}%`;
const spct = (v, d = 2) => `${v >= 0 ? '+' : MINUS}${sep(v * 100, d)}%`;
const bps = (v) => `${v >= 0 ? '+' : MINUS}${sep(v, 0)} bps`;
const ltv = (v) => (v === null || v === undefined ? 'n/a' : v.toFixed(4));
const isoMin = (ts) => new Date(ts * 1000).toISOString().slice(0, 16).replace('T', ' ') + 'Z';

function niceTicks(min, max, n = 5) {
  const span = max - min;
  if (!(span > 0)) return [min];
  const raw = span / n;
  const mag = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 2.5, 5, 10].map((m) => m * mag).find((x) => x >= raw) ?? 10 * mag;
  const out = [];
  for (let v = Math.ceil(min / step - 1e-9) * step; v <= max + step * 1e-9; v += step) out.push(+v.toPrecision(12));
  return out;
}

/** Ticks that cover [min, max]: the domain is widened to the outer ticks so no mark leaves the plot. */
function niceDomain(min, max, n = 4) {
  const t = niceTicks(min, max, n);
  const step = t.length > 1 ? t[1] - t[0] : Math.abs(max - min) || 1;
  if (t[t.length - 1] < max - 1e-12) t.push(+(t[t.length - 1] + step).toPrecision(12));
  if (t[0] > min + 1e-12) t.unshift(+(t[0] - step).toPrecision(12));
  return { min: t[0], max: t[t.length - 1], ticks: t };
}
/** Compact USD for axis ticks: $0, $250K, $1.5M, $10M. */
function axisUsd(v) {
  const a = Math.abs(v);
  const sg = v < 0 ? MINUS : '';
  if (a === 0) return '$0';
  if (a >= 1e9) return `${sg}$${+(a / 1e9).toFixed(2)}B`;
  if (a >= 1e6) return `${sg}$${+(a / 1e6).toFixed(2)}M`;
  if (a >= 1e3) return `${sg}$${+(a / 1e3).toFixed(1)}K`;
  return `${sg}$${+a.toFixed(2)}`;
}

// ---------------------------------------------------------------------------------------------------------------
// tooltip (one for the page; enhances, never gates: every value is also in a table view)
// ---------------------------------------------------------------------------------------------------------------

const tipEl = h('div', { class: 'tip', role: 'status', 'aria-live': 'polite' });
tipEl.hidden = true;
document.body.append(tipEl);
/** rows: [{v, l, color, kind: 'rect'|'line'}] */
function showTip(x, y, title, rows) {
  tipAnchor = null;
  tipEl.replaceChildren();
  if (title) tipEl.append(h('div', { class: 'th' }, title));
  for (const r of rows) {
    const key = r.color ? h('span', { class: r.kind === 'line' ? 'key line lk' : 'key', style: `background:${r.color}` }) : h('span');
    tipEl.append(h('div', { class: 'tr' }, key, h('span', { class: 'v' }, r.v)), r.l ? h('div', { class: 'tr' }, h('span'), h('span', { class: 'l' }, r.l)) : '');
  }
  tipEl.hidden = false;
  const w = tipEl.offsetWidth;
  const hh = tipEl.offsetHeight;
  const vw = document.documentElement.clientWidth;
  let left = x + 14;
  if (left + w > vw - 8) left = Math.max(8, x - w - 14);
  let top = y + 14;
  if (top + hh > window.innerHeight - 8) top = Math.max(8, y - hh - 14);
  tipEl.style.left = `${left}px`;
  tipEl.style.top = `${top}px`;
}
let tipAnchor = null;
function hideTip() { tipEl.hidden = true; tipAnchor = null; }
/** Keyboard tips anchor to the focused element and follow it when the page scrolls; pointer tips hide on scroll. */
function tipAtElement(el, title, rows) {
  const r = el.getBoundingClientRect();
  showTip(r.left + Math.min(r.width, 40), r.top + r.height / 2, title, rows);
  tipAnchor = { el, title, rows };
}
document.addEventListener('scroll', () => {
  if (tipAnchor && document.activeElement && (document.activeElement === tipAnchor.el || document.activeElement.contains(tipAnchor.el))) {
    const a = tipAnchor;
    tipAtElement(a.el, a.title, a.rows);
  } else hideTip();
}, { passive: true });

// ---------------------------------------------------------------------------------------------------------------
// HTML bar rows: 100% stacked (outcomes, RC) and single bars (per $1M)
// ---------------------------------------------------------------------------------------------------------------

/**
 * groups: [{label, rows: [{label, n, empty, parts: [{key, count}], extra: [{l, v}]}]}]; classes: [{key, label, color, hatch}]
 */
function stackedRows(host, groups, classes, unit, valueText) {
  const byKey = Object.fromEntries(classes.map((c) => [c.key, c]));
  const vt = valueText ?? ((count, n) => `${int(count)} of ${int(n)} (${pct(count / n, 1)})`);
  const vs = valueText ?? ((count, n) => `${int(count)} (${pct(count / n, 1)})`);
  const wrap = h('div', { class: 'bars' });
  for (const g of groups) {
    const gEl = h('div', { class: 'bar-group' }, h('div', { class: 'gl' }, g.label));
    for (const r of g.rows) {
      const track = h('div', { class: 'track' });
      const parts = r.parts.filter((p) => p.count > 0);
      if (!(r.n > 0)) track.append(h('span', { class: 'empty' }, r.empty ?? 'none'));
      for (const p of parts) {
        const c = byKey[p.key];
        const seg = h('div', { class: c.hatch ? 'seg hatch' : 'seg', style: `flex:${p.count} 1 0px;min-width:3px;${c.hatch ? '' : `background:${c.color}`}` });
        const rows = [{ v: vt(p.count, r.n), l: c.label, color: c.color }];
        for (const e of r.extra ?? []) rows.push({ v: e.v, l: e.l });
        const show = (ev) => showTip(ev.clientX, ev.clientY, `${g.label} · ${r.label}`, rows);
        seg.addEventListener('pointermove', show);
        seg.addEventListener('pointerleave', hideTip);
        track.append(seg);
      }
      const summary = parts.map((p) => `${byKey[p.key].label} ${valueText ? vs(p.count, r.n) : int(p.count)}`).join(', ');
      const row = h('div', { class: 'bar-row', tabindex: '0', 'aria-label': `${g.label}, ${r.label}: ${r.n > 0 ? `${valueText ? usd(r.n) : int(r.n)} ${unit}; ${summary}` : (r.empty ?? 'none')}` },
        h('div', { class: 'bl' }, r.label), track, h('div', { class: 'bv' }, r.n > 0 ? (r.nText ?? `n = ${int(r.n)}`) : ''));
      row.addEventListener('focus', () => {
        if (!(r.n > 0)) return;
        tipAtElement(track, `${g.label} · ${r.label}`, [...parts.map((p) => ({ v: vs(p.count, r.n), l: byKey[p.key].label, color: byKey[p.key].color })), ...(r.extra ?? []).map((e) => ({ v: e.v, l: e.l }))]);
      });
      row.addEventListener('blur', hideTip);
      gEl.append(row);
    }
    wrap.append(gEl);
  }
  host.replaceChildren(wrap);
}

function legend(host, items) {
  host.replaceChildren(...items.map((c) => h('li', {}, h('span', { class: `key${c.kind === 'line' ? ' line' : ''}${c.hatch ? ' hatch' : ''}${c.lockband ? ' lockband' : ''}`, style: c.hatch || c.lockband ? '' : `background:${c.color}` }), c.label)));
}
let hatchSeq = 0;

// ---- outcomes ------------------------------------------------------------------------------------------------
function drawOutcomes() {
  const host = document.querySelector('[data-chart="outcomes"]');
  if (!host) return;
  const D = DATA.outcomes;
  const sel = document.getElementById('outcomes-oracle');
  const render = () => {
    const groups = D.groups[ASK][sel.value];
    stackedRows(host, groups.map((g) => ({
      label: g.label,
      rows: g.rows.map((r) => ({ label: r.label, n: r.calls, empty: `no call in ${int(r.replays)} replays`, parts: D.classes.map((c) => ({ key: c.key, count: r[c.key] })),
        extra: [{ v: usd(r.x_usd), l: 'collateral sold (X), summed' }, { v: usd(r.fees_usd), l: 'fees incl. Transmuter, summed' }] })),
    })), D.classes, 'call-replays');
    const tb = document.getElementById('outcomes-tbody');
    if (tb) tb.replaceChildren(...groups.flatMap((g) => g.rows.map((r) => h('tr', {}, h('td', {}, g.label), h('td', {}, r.label), h('td', { class: 'n' }, int(r.replays)), h('td', { class: 'n' }, int(r.calls)),
      ...D.classes.map((c) => h('td', { class: 'n' }, int(r[c.key]))), h('td', { class: 'n' }, usd(r.x_usd)), h('td', { class: 'n' }, usd(r.fees_usd))))));
    const cap = document.getElementById('outcomes-oracle-name');
    if (cap) cap.textContent = sel.options[sel.selectedIndex].text;
    const capA = document.getElementById('outcomes-ask-name');
    if (capA) capA.textContent = askLabel(ASK);
  };
  sel.addEventListener('change', render);
  onAsk(render);
  legend(document.querySelector('[data-legend="outcomes"]'), D.classes);
  render();
}

// ---- RC -----------------------------------------------------------------------------------------------------
function drawRc() {
  const host = document.querySelector('[data-chart="rc"]');
  if (!host) return;
  const D = DATA.rc;
  const render = () => stackedRows(host, D.groups[ASK].map((g) => ({ label: g.label, rows: g.rows.map((r) => ({ label: r.label, n: r.n, parts: D.classes.map((c) => ({ key: c.key, count: r[c.key] })) })) })), D.classes, 'call-replays');
  legend(document.querySelector('[data-legend="rc"]'), D.classes);
  render();
  onAsk(render);
}

// ---- sold and cost per $1M ----------------------------------------------------------------------------------------
function drawSold() {
  const host = document.querySelector('[data-chart="sold"]');
  if (!host) return;
  const D = DATA.sold;
  const panel = (key, title) => {
    const rowsNow = D.rows.filter((r) => r.ask === 'both' || r.ask === ASK);
    const max = Math.max(...rowsNow.map((r) => r[key]));
    const box = h('div', { class: 'bars' }, h('div', { class: 'panel-title' }, title));
    let lastEvent = null;
    let gEl = null;
    for (const r of rowsNow) {
      if (r.event !== lastEvent) { gEl = h('div', { class: 'bar-group' }, h('div', { class: 'gl' }, r.eventLabel)); box.append(gEl); lastEvent = r.event; }
      const color = r.kind === 'membrane' ? 'var(--c-recall)' : 'var(--c-incumbent)';
      const v = r[key];
      const track = h('div', { class: 'track' });
      if (v > 0) {
        const seg = h('div', { class: r.kind === 'reference' ? 'seg hatch' : 'seg', style: `width:${(v / max) * 100}%;min-width:3px;${r.kind === 'reference' ? '' : `background:${color}`}` });
        track.append(seg);
      } else track.append(h('span', { class: 'empty' }, '$0'));
      const tipRows = [{ v: usd(v), l: `${title} (per $1M of debt)`, color: r.kind === 'reference' ? 'var(--c-none)' : color }, { v: usd(r[`${key}Raw`]), l: 'total in the population' }, { v: usd(r.debt), l: `debt of ${r.population}` }];
      const row = h('div', { class: 'bar-row', tabindex: '0', 'aria-label': `${r.eventLabel}, ${r.who}: ${usd(v)} per $1M of debt` }, h('div', { class: 'bl' }, r.who), track, h('div', { class: 'bv' }, usd(v)));
      row.addEventListener('pointermove', (ev) => showTip(ev.clientX, ev.clientY, `${r.eventLabel} · ${r.who}`, tipRows));
      row.addEventListener('pointerleave', hideTip);
      row.addEventListener('focus', () => tipAtElement(track, `${r.eventLabel} · ${r.who}`, tipRows));
      row.addEventListener('blur', hideTip);
      gEl.append(row);
    }
    return box;
  };
  const render = () => {
    host.replaceChildren(h('div', { class: 'two' }, panel('sold', 'Collateral sold or seized'), panel('cost', 'Cost to the borrower')));
    legend(document.querySelector('[data-legend="sold"]'), [
      { color: 'var(--c-incumbent)', label: 'Incumbent (Aave or Morpho)' },
      { color: 'var(--c-recall)', label: ASK === 'to_B' ? 'Membrane counterpart, to-B ask (master 32056e97 liquidation; owner direction, not built)' : 'Membrane counterpart (master 32056e97, full-debt ask)' },
      { hatch: true, label: 'Census mechanism (reference)' },
    ]);
  };
  render();
  onAsk(render);
}

// ---------------------------------------------------------------------------------------------------------------
// SVG charts: measured to their container, redrawn on resize
// ---------------------------------------------------------------------------------------------------------------

function responsive(host, draw) {
  let lastW = 0;
  const run = () => {
    const w = Math.round(host.clientWidth);
    if (w > 0 && Math.abs(w - lastW) > 3) { lastW = w; draw(w); }
  };
  if ('ResizeObserver' in window) new ResizeObserver(run).observe(host);
  run();
  // redraw at the current width (a data change, such as the recall ask)
  return () => { const w = Math.round(host.clientWidth); if (w > 0) { lastW = w; draw(w); } };
}

/** ΔSALR: one panel per event; median dot, IQR bar, p10–p90 whisker; zero line. */
function drawDsalr() {
  const host = document.querySelector('[data-chart="dsalr"]');
  if (!host) return;
  const redraw = responsive(host, (W) => {
    const D = DATA.dsalr[ASK];
    host.replaceChildren();
    const narrow = W < 520;
    const labelW = narrow ? 0 : 220;
    const rowH = narrow ? 34 : 24;
    for (const p of D.panels) {
      const lo = Math.min(0, ...p.rows.map((r) => r.p10));
      const hi = Math.max(0, ...p.rows.map((r) => r.p90));
      const pad = (hi - lo) * 0.04;
      const ticks = niceTicks(lo - pad, hi + pad, narrow ? 3 : 5);
      const x0 = Math.min(ticks[0], lo), x1 = Math.max(ticks[ticks.length - 1], hi);
      const L = labelW + 10, R = W - 72;
      const X = (v) => L + ((v - x0) / (x1 - x0)) * (R - L);
      const top = 22, H = top + p.rows.length * rowH + 22;
      const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, width: W, height: H, role: 'img', 'aria-label': `${p.title}: median ΔSALR by scenario` });
      s('text', { x: 0, y: 12, class: 't-ink2', 'font-weight': '600', text: p.title }, svg);
      for (const t of ticks) {
        s('line', { x1: X(t), x2: X(t), y1: top - 4, y2: H - 18, class: 'grid' }, svg);
        s('text', { x: X(t), y: H - 4, 'text-anchor': 'middle', text: bps(t).replace(' bps', '') }, svg);
      }
      s('line', { x1: X(0), x2: X(0), y1: top - 6, y2: H - 18, class: 'axis' }, svg);
      p.rows.forEach((r, i) => {
        const yc = top + i * rowH + (narrow ? 22 : rowH / 2);
        if (narrow) s('text', { x: 0, y: yc - 10, class: 't-ink2', text: r.label }, svg);
        else s('text', { x: labelW, y: yc + 4, 'text-anchor': 'end', class: 't-ink2', text: r.label }, svg);
        s('line', { x1: X(r.p10), x2: X(r.p90), y1: yc, y2: yc, style: 'stroke:var(--c-context);stroke-width:1' }, svg);
        s('rect', { x: X(r.p25), y: yc - 4, width: Math.max(1, X(r.p75) - X(r.p25)), height: 8, rx: 2, style: 'fill:var(--c-context);fill-opacity:0.28' }, svg);
        s('circle', { cx: X(r.median), cy: yc, r: 4.5, style: 'fill:var(--c-context);stroke:var(--surface);stroke-width:2' }, svg);
        s('text', { x: X(r.p90) + 6, y: yc + 4, class: 't-ink', text: bps(r.median) }, svg);
        const hit = s('rect', { x: 0, y: yc - rowH / 2, width: W, height: rowH, style: 'fill:transparent', tabindex: '0', 'aria-label': `${p.title}, ${r.label}: median ${bps(r.median)}, IQR ${bps(r.p25)} to ${bps(r.p75)}` }, svg);
        const rows = [{ v: bps(r.median), l: 'median ΔSALR' }, { v: `${bps(r.p25)} to ${bps(r.p75)}`, l: 'p25 to p75' }, { v: `${bps(r.p10)} to ${bps(r.p90)}`, l: 'p10 to p90' },
          { v: int(r.n), l: 'replays' }, { v: bps(r.mem), l: 'counterpart SALR, median' }, { v: bps(r.inc), l: 'loop SALR, median' }];
        hit.addEventListener('pointermove', (ev) => showTip(ev.clientX, ev.clientY, `${p.title} · ${r.label}`, rows));
        hit.addEventListener('pointerleave', hideTip);
        hit.addEventListener('focus', () => tipAtElement(hit, `${p.title} · ${r.label}`, rows));
        hit.addEventListener('blur', hideTip);
      });
      host.append(svg);
    }
  });
  onAsk(redraw);
}

/**
 * Time series: panels stacked on one shared x; one y scale per panel (never two on one panel).
 * spec: {x: {min, max, ticks, fmt, tipFmt}, snap: [x], panels: [{title, h, y: {min, max, ticks, fmt}, layers: [...]}], tip: (x) => {title, rows}}
 */
function tsChart(host, spec) {
  return responsive(host, (W) => {
    host.replaceChildren();
    const L = 58, R = W - 14;
    const X = (v) => L + ((v - spec.x.min) / (spec.x.max - spec.x.min)) * (R - L);
    let y = 0;
    const geo = [];
    for (const p of spec.panels) { const t = y + 24; geo.push({ p, t, b: t + p.h }); y = t + p.h + 16; }
    const H = y + 18;
    const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, width: W, height: H, role: 'img', 'aria-label': spec.label, tabindex: '0' });
    for (const { p, t, b } of geo) {
      const Y = (v) => b - ((v - p.y.min) / (p.y.max - p.y.min)) * (b - t);
      s('text', { x: 0, y: t - 11, class: 't-ink2', 'font-weight': '600', text: W < 720 && p.short ? p.short : p.title }, svg);
      for (const l of p.layers.filter((q) => q.type === 'band')) {
        const bx0 = X(Math.max(l.x0, spec.x.min)); const bx1 = X(Math.min(l.x1, spec.x.max));
        if (l.hatch) {
          // a hatched band with dashed edges (--c-lockband, ≥ 3:1 on the surface in both themes): it cannot be
          // confused with the light area fill under a series
          const pid = `hatch-${(++hatchSeq).toString(36)}`;
          const defs = s('defs', {}, svg);
          const pat = s('pattern', { id: pid, width: 6, height: 6, patternUnits: 'userSpaceOnUse', patternTransform: 'rotate(45)' }, defs);
          s('line', { x1: 0, y1: 0, x2: 0, y2: 6, style: 'stroke:var(--c-lockband);stroke-width:1.2;stroke-opacity:0.55' }, pat);
          s('rect', { x: bx0, y: t, width: Math.max(1, bx1 - bx0), height: b - t, style: `fill:url(#${pid})` }, svg);
          s('line', { x1: bx0, x2: bx0, y1: t, y2: b, class: 'lockband-edge' }, svg);
          s('line', { x1: bx1, x2: bx1, y1: t, y2: b, class: 'lockband-edge' }, svg);
        } else {
          s('rect', { x: bx0, y: t, width: Math.max(1, bx1 - bx0), height: b - t, style: 'fill:var(--c-shade)' }, svg);
        }
        if (l.label) s('text', { x: bx0 + 4, y: t + 12, class: 't-ink2 halo', text: l.label }, svg);
      }
      const isLast = b === geo[geo.length - 1].b;
      for (const v of p.y.ticks) {
        s('line', { x1: L, x2: R, y1: Y(v), y2: Y(v), class: 'grid' }, svg);
        // the bottom label of the last panel would sit on the first x tick label: draw it just above its grid line
        const yy = isLast && Y(v) > b - 6 ? Y(v) - 3 : Y(v) + 4;
        s('text', { x: L - 6, y: yy, 'text-anchor': 'end', text: p.y.fmt(v) }, svg);
      }
      s('line', { x1: L, x2: R, y1: b, y2: b, class: 'axis' }, svg);
      for (const l of p.layers) {
        if (l.type === 'line' || l.type === 'step' || l.type === 'area') {
          let d = '';
          l.pts.forEach(([px, py], i) => {
            if (py === null || px < spec.x.min || px > spec.x.max) return;
            const xx = X(px).toFixed(1), yy = Y(py).toFixed(1);
            if (!d) d = `M${xx},${yy}`;
            else if (l.type === 'step') d += `H${xx}V${yy}`;
            else d += `L${xx},${yy}`;
          });
          if (!d) continue;
          if (l.fill) {
            const first = l.pts.find(([px, py]) => py !== null && px >= spec.x.min);
            s('path', { d: `${d}V${b}H${X(first[0]).toFixed(1)}Z`, style: `fill:${l.fill};fill-opacity:0.1;stroke:none` }, svg);
          }
          s('path', { d, style: `fill:none;stroke:${l.color};stroke-width:${l.width ?? 2};stroke-linejoin:round;stroke-linecap:round` }, svg);
        } else if (l.type === 'cols') {
          for (const [px, py] of l.pts) {
            if (px < spec.x.min || px > spec.x.max) continue;
            const w = l.w ?? 2;
            s('rect', { x: X(px) - w / 2, y: Y(py), width: w, height: Math.max(0.5, b - Y(py)), style: `fill:${l.color}` }, svg);
          }
        } else if (l.type === 'rug') {
          for (const px of l.xs) s('line', { x1: X(px), x2: X(px), y1: b - 10, y2: b, style: `stroke:${l.color};stroke-width:2` }, svg);
        } else if (l.type === 'hline') {
          s('line', { x1: L, x2: R, y1: Y(l.y), y2: Y(l.y), style: `stroke:${l.color};stroke-width:${l.dashed ? 1.5 : 1}${l.dashed ? ';stroke-dasharray:5 3' : ''}` }, svg);
          if (l.label) s('text', { x: W < 520 ? L + 4 : R, y: Y(l.y) - 5, 'text-anchor': W < 520 ? 'start' : 'end', class: 't-ink2 halo', text: l.label }, svg);
        } else if (l.type === 'vline') {
          s('line', { x1: X(l.x), x2: X(l.x), y1: t, y2: b, style: `stroke:${l.color};stroke-width:1` }, svg);
          if (l.label) s('text', { x: X(l.x) + (l.anchor === 'end' ? -4 : 4), y: t + (l.dy ?? 24), 'text-anchor': l.anchor ?? 'start', class: 't-ink2 halo', text: l.label }, svg);
        } else if (l.type === 'dot') {
          s('circle', { cx: X(l.x), cy: Y(l.y), r: 4.5, style: `fill:${l.color};stroke:var(--surface);stroke-width:2` }, svg);
          if (l.label) s('text', { x: X(l.x) + (l.anchor === 'end' ? -8 : 8), y: Y(l.y) + (l.dy ?? 4), 'text-anchor': l.anchor ?? 'start', class: 't-ink halo', text: l.label }, svg);
        }
      }
    }
    // x axis under the last panel
    const last = geo[geo.length - 1];
    const ticks = W < 520 ? spec.x.ticks.filter((_, i) => i % 2 === 0) : spec.x.ticks;
    for (const v of ticks) {
      s('line', { x1: X(v), x2: X(v), y1: last.b, y2: last.b + 4, class: 'axis' }, svg);
      s('text', { x: X(v), y: last.b + 18, 'text-anchor': 'middle', text: spec.x.fmt(v) }, svg);
    }
    // crosshair
    const xh = s('line', { x1: 0, x2: 0, y1: geo[0].t, y2: last.b, class: 'xhair', visibility: 'hidden' }, svg);
    const snap = spec.snap;
    let idx = -1;
    const nearest = (xv) => {
      let lo = 0, hi = snap.length - 1;
      while (lo < hi) { const m = (lo + hi) >> 1; if (snap[m] < xv) lo = m + 1; else hi = m; }
      if (lo > 0 && Math.abs(snap[lo - 1] - xv) <= Math.abs(snap[lo] - xv)) lo -= 1;
      return lo;
    };
    const place = (i, cx, cy) => {
      idx = Math.max(0, Math.min(snap.length - 1, i));
      const xv = snap[idx];
      xh.setAttribute('x1', X(xv)); xh.setAttribute('x2', X(xv)); xh.setAttribute('visibility', 'visible');
      const tp = spec.tip(xv);
      if (cx === undefined) { const r = svg.getBoundingClientRect(); cx = r.left + (X(xv) / W) * r.width; cy = r.top + 30; }
      showTip(cx, cy, tp.title, tp.rows);
    };
    svg.addEventListener('pointermove', (ev) => {
      const r = svg.getBoundingClientRect();
      const px = ((ev.clientX - r.left) / r.width) * W;
      if (px < L || px > R) { xh.setAttribute('visibility', 'hidden'); hideTip(); return; }
      const xv = spec.x.min + ((px - L) / (R - L)) * (spec.x.max - spec.x.min);
      place(nearest(xv), ev.clientX, ev.clientY);
    });
    svg.addEventListener('pointerleave', () => { xh.setAttribute('visibility', 'hidden'); hideTip(); });
    svg.addEventListener('keydown', (ev) => {
      const step = ev.shiftKey ? 10 : 1;
      if (ev.key === 'ArrowRight') { place(idx < 0 ? 0 : idx + step); ev.preventDefault(); }
      else if (ev.key === 'ArrowLeft') { place(idx < 0 ? 0 : idx - step); ev.preventDefault(); }
      else if (ev.key === 'Escape') { xh.setAttribute('visibility', 'hidden'); hideTip(); }
    });
    svg.addEventListener('blur', () => { xh.setAttribute('visibility', 'hidden'); hideTip(); });
    host.append(svg);
  });
}

/** Value of a step series [[x, y]] at x (last point at or before x). */
function stepAt(pts, x) {
  let lo = 0, hi = pts.length - 1, ans = null;
  while (lo <= hi) { const m = (lo + hi) >> 1; if (pts[m][0] <= x) { ans = pts[m][1]; lo = m + 1; } else hi = m - 1; }
  return ans;
}

function drawE4() {
  const host = document.querySelector('[data-chart="e4ts"]');
  if (!host) return;
  const D = DATA.e4;
  const oracle = D.rows.map((r) => [r[0], r[1]]);
  const walk = D.rows.filter((r) => r[2] !== null).map((r) => [r[0], r[2]]);
  // the asks of the recall ask the switch selects (read at each draw)
  let asks = []; let askAt = new Map();
  const pickAsks = () => { asks = D.asks[ASK].map((r) => [r[0], r[3]]); askAt = new Map(D.asks[ASK].map((r) => [r[0], r])); };
  pickAsks();
  const liqX = D.liquidations.map((r) => r[1]);
  const fmtT = (v) => `${Math.round(v / 60)}m`;
  const pxLo = Math.min(...oracle.map((p) => p[1])), pxHi = Math.max(...oracle.map((p) => p[1]));
  const pyD = niceDomain(pxLo - 0.3 * (pxHi - pxLo), pxHi, 4);
  const xTicks = [];
  for (let t = 0; t <= D.xmax; t += 600) xTicks.push(t);
  const low = oracle.reduce((a, p) => (p[1] < a[1] ? p : a), oracle[0]);
  const spec = {
    label: 'E4: the PT market oracle and bbqUSDC withdraw-queue liquidity against the summed recall committed (E + Transmuter fee), first hour after t0',
    x: { min: 0, max: D.xmax, ticks: xTicks, fmt: (v) => (v === 0 ? 't0' : `+${fmtT(v)}`) },
    snap: oracle.map((p) => p[0]),
    panels: [
      { title: 'Morpho PT-reUSD market oracle (USD per PT); orange ticks: Morpho Liquidate logs', short: 'Market oracle, USD per PT', h: 150,
        y: { ...pyD, fmt: (v) => v.toFixed(3) },
        layers: [
          { type: 'line', pts: oracle, color: 'var(--c-context)', width: 2 },
          { type: 'rug', xs: liqX, color: 'var(--c-sale)' },
          { type: 'dot', x: low[0], y: low[1], color: 'var(--c-context)', label: `low ${spct(low[1] / oracle[0][1] - 1)} at +${fmtT(low[0])}`, dy: 18 },
        ] },
      { title: 'USD: bbqUSDC withdraw-queue liquidity (line) and the 1x recall committed in each tick, E + Transmuter fee, summed (blue columns; a rolled-back recall counts $0)', short: 'bbqUSDC liquidity and recall committed, USD', h: 170,
        y: { ...niceDomain(0, D.ymax, 4), fmt: axisUsd },
        layers: [
          { type: 'step', pts: walk, color: 'var(--c-context)', width: 2 },
          { type: 'cols', pts: asks, color: 'var(--c-recall)', w: 3 },
        ] },
    ],
    tip: (x) => {
      const rows = [{ v: stepAt(oracle, x).toFixed(6), l: 'market oracle, USD per PT', color: 'var(--c-context)', kind: 'line' }];
      const w = stepAt(walk, x);
      if (w !== null) rows.push({ v: usd(w), l: 'bbqUSDC queue liquidity', color: 'var(--c-context)', kind: 'line' });
      const a = askAt.get(x);
      if (a) rows.push({ v: usd(a[3]), l: `recall committed in this tick (E + Transmuter fee), ${askLabel(ASK)} (${a[1]} call-replays, largest ${usd(a[2])})`, color: 'var(--c-recall)' });
      const lq = D.liquidations.filter((r) => r[1] === x);
      if (lq.length) rows.push({ v: usd(lq.reduce((q, r) => q + r[3], 0)), l: `Morpho repaid in ${lq.length} Liquidate log${lq.length > 1 ? 's' : ''}`, color: 'var(--c-sale)' });
      return { title: `t0 + ${int(x)} s (block ${int(D.block0 + Math.round(x / 12))})`, rows };
    },
  };
  const askPanel = spec.panels[1];
  const lg = () => legend(document.querySelector('[data-legend="e4ts"]'), [
    { color: 'var(--c-context)', kind: 'line', label: 'Oracle price; bbqUSDC queue liquidity' },
    { color: 'var(--c-recall)', label: `Summed recall committed per tick (E + Transmuter fee), ${askLabel(ASK)}` },
    { color: 'var(--c-sale)', label: 'Morpho Liquidate log' },
  ]);
  const redraw = tsChart(host, spec);
  lg();
  onAsk(() => { pickAsks(); askPanel.layers[1].pts = asks; lg(); redraw(); });
}

function drawE3() {
  const host = document.querySelector('[data-chart="e3ts"]');
  if (!host) return;
  const D = DATA.e3;
  const avail = D.rows.map((r) => [r[0], r[1]]);
  const apr = D.rows.map((r) => [r[0], r[3]]);
  const usde = D.rows.filter((r) => r[4] !== null).map((r) => [r[0], r[4]]);
  const day = 86400;
  const t0 = Math.ceil(D.rows[0][0] / day) * day;
  const xt = [];
  for (let t = t0; t <= D.rows[D.rows.length - 1][0]; t += 4 * day) xt.push(t);
  const fmtD = (v) => new Date(v * 1000).toISOString().slice(5, 10).replace('-', '/');
  const aMax = Math.max(...avail.map((p) => p[1]));
  const uLo = Math.min(...usde.map((p) => p[1])), uHi = Math.max(...usde.map((p) => p[1]));
  const band = { type: 'band', x0: D.lock.first_ts, x1: D.lock.last_ts, hatch: true };
  const bandL = { ...band, label: 'lock: ≥ 99.9% utilization' };
  const calls = D.calls.map((c) => ({ type: 'vline', x: c.ts, color: 'var(--c-recall)', label: c.label, anchor: c.anchor, dy: c.dy }));
  tsChart(host, {
    label: 'E3: Aave Core USDC available liquidity, borrow rate and the USDe price the Membrane oracle reads, with the lock and the two Membrane calls',
    x: { min: D.rows[0][0], max: D.rows[D.rows.length - 1][0], ticks: xt, fmt: fmtD },
    snap: D.rows.map((r) => r[0]),
    panels: [
      { title: 'Core USDC available liquidity, lowest in each hour (USD); blue rules: the two Membrane calls', short: 'Core USDC available, USD', h: 150, y: { ...niceDomain(0, aMax, 4), fmt: axisUsd },
        layers: [bandL, { type: 'step', pts: avail, color: 'var(--c-context)', width: 1.5, fill: 'var(--c-context)' }, ...calls] },
      { title: 'Core USDC borrow APR', short: 'Borrow APR', h: 90, y: { min: 0, max: 0.15, ticks: [0, 0.05, 0.1, 0.15], fmt: (v) => pct(v, 0) },
        layers: [band, { type: 'step', pts: apr, color: 'var(--c-context)', width: 1.5 }] },
      { title: 'USDe 3,600 s Curve TWAP, the leg of the Membrane P0 oracle (USD)', short: 'USDe TWAP, USD (P0 oracle leg)', h: 90, y: { ...niceDomain(uLo, uHi, 3), fmt: (v) => v.toFixed(4) },
        layers: [band, { type: 'line', pts: usde, color: 'var(--c-context)', width: 1.5 }] },
    ],
    tip: (x) => {
      const r = D.rows.find((q) => q[0] === x);
      const rows = [{ v: usd(r[1]), l: 'lowest available liquidity in the hour', color: 'var(--c-context)', kind: 'line' }, { v: pct(r[2], 2), l: 'highest utilization in the hour' },
        { v: pct(r[3], 2), l: 'borrow APR at the hour\'s last change' }];
      if (r[4] !== null) rows.push({ v: `$${r[4].toFixed(6)}`, l: 'USDe TWAP' });
      for (const c of D.calls) if (c.ts >= x && c.ts < x + 3600) rows.push({ v: `R_cure ${usdc(c.r_cure)}`, l: `Membrane call, counterpart ${c.member}; ${askLabel(ASK)} asked ${usdc(c.ask[ASK])}, delivered ${usdc(c.delivered[ASK])}; cured`, color: 'var(--c-recall)' });
      return { title: `${isoMin(x)} (hour start)`, rows };
    },
  });
  legend(document.querySelector('[data-legend="e3ts"]'), [
    { color: 'var(--c-context)', kind: 'line', label: 'Observed on chain' },
    { color: 'var(--c-lockband)', lockband: true, label: 'Lock (Core USDC at ≥ 99.9% utilization), hatched' },
    { color: 'var(--c-recall)', kind: 'line', label: 'Membrane call (cured)' },
  ]);
}

/** The recall ask, paired: where the deployed principal goes under each ask, per slice (always both asks). */
function drawRecallAsk() {
  const host = document.querySelector('[data-chart="recall-ask"]');
  if (!host) return;
  const D = DATA.recallAsk;
  stackedRows(host, D.groups.map((g) => ({
    label: g.label,
    rows: g.rows.map((r) => ({
      label: r.label, n: r.p, nText: `P ${usd(r.p)}`,
      parts: D.parts.map((c) => ({ key: c.key, count: r.parts[c.key] })),
      extra: [{ v: `${int(r.cured)} of ${int(r.n)}`, l: 'call-replays cured' }, { v: usd(r.x), l: 'collateral sold (X)' }, { v: usd(r.fees), l: 'fees from collateral' },
        { v: r.landing === null ? 'n/a' : r.landing.toFixed(4), l: 'landing LTV, median' }, { v: int(r.calls), l: 'keeper calls' }],
    })),
  })), D.parts, 'of deployed principal', (count, n) => `${usd(count)} (${pct(count / n, 1)} of P)`);
  legend(document.querySelector('[data-legend="recall-ask"]'), D.parts);
}

function drawE3Block() {
  const host = document.querySelector('[data-chart="e3block"]');
  if (!host) return;
  const D = DATA.e3block;
  const pts = D.path.map((r) => [r.dt, r.vub]);
  const max = Math.max(...pts.map((p) => p[1]), D.request, D.requestToB);
  tsChart(host, {
    label: 'Aave Core USDC available liquidity at the end of each block around the in-lock Membrane call',
    x: { min: pts[0][0], max: pts[pts.length - 1][0], ticks: niceTicks(pts[0][0], pts[pts.length - 1][0], 6), fmt: (v) => (v === 0 ? 'call' : `${v > 0 ? '+' : MINUS}${Math.abs(v)}s`) },
    snap: pts.map((p) => p[0]),
    panels: [{ title: 'Core USDC available at the block end (USD)', short: 'Available at block end, USD', h: 170, y: { ...niceDomain(0, max, 4), fmt: axisUsd },
      layers: [
        { type: 'hline', y: D.request, color: 'var(--c-recall)', label: `full-debt venue request ${usdc(D.request)}` },
        { type: 'hline', y: D.requestToB, color: 'var(--c-both)', label: `to-B venue request (not built) ${usdc(D.requestToB)}`, dashed: true },
        { type: 'step', pts, color: 'var(--c-context)', width: 2, fill: 'var(--c-context)' },
        { type: 'vline', x: 0, color: 'var(--c-recall)', label: 'call block', dy: 14 },
      ] }],
    tip: (x) => {
      const r = D.path.find((q) => q.dt === x);
      return { title: `block ${int(r.block)} · ${r.iso.slice(11, 19)}Z`, rows: [{ v: usdc(r.vub), l: 'available at the block end', color: 'var(--c-context)', kind: 'line' }, ...r.events.map((e) => ({ v: usdc(e.amount), l: e.kind }))] };
    },
  });
}

// ---------------------------------------------------------------------------------------------------------------
// coverage estimator
// ---------------------------------------------------------------------------------------------------------------

const OUTCOME = {
  cured: { label: 'Cured by recall', color: 'var(--ok)', shape: 'check' },
  no_breach: { label: 'No breach', color: 'var(--c-none)', shape: 'dot' },
  sold: { label: 'Collateral sold', color: 'var(--serious)', shape: 'bang' },
  full_close: { label: 'Closed in full', color: 'var(--crit)', shape: 'cross' },
  locked: { label: 'Monotone lock: no sale could commit', color: 'var(--crit)', shape: 'cross' },
  armed_open: { label: 'Timer armed, still open at the end', color: 'var(--warn)', shape: 'bang' },
  open: { label: 'Breached, still open at the end', color: 'var(--warn)', shape: 'bang' },
  no_call: { label: 'Breached, no keeper call (recovered or the clock ended)', color: 'var(--warn)', shape: 'bang' },
  locked_recovered: { label: 'Monotone lock, then the price recovered', color: 'var(--warn)', shape: 'bang' },
};
function pill(outcome) {
  const o = OUTCOME[outcome] ?? { label: outcome, color: 'var(--c-none)', shape: 'dot' };
  const svg = s('svg', { viewBox: '0 0 14 14', 'aria-hidden': 'true' });
  s('circle', { cx: 7, cy: 7, r: 7, style: `fill:${o.color}` }, svg);
  const ink = 'stroke:var(--surface);stroke-width:2;fill:none;stroke-linecap:round;stroke-linejoin:round';
  if (o.shape === 'check') s('path', { d: 'M3.8 7.2l2.2 2.2 4.2-4.6', style: ink }, svg);
  else if (o.shape === 'cross') s('path', { d: 'M4.5 4.5l5 5M9.5 4.5l-5 5', style: ink }, svg);
  else if (o.shape === 'bang') s('path', { d: 'M7 3.6v4.2M7 10.2v.2', style: ink }, svg);
  return h('span', { class: 'pill' }, svg, o.label);
}

const F = {};
for (const id of ['preset', 'collateral', 'ltv', 'class', 'm', 'leg', 'venue', 'kfirst', 'tm', 'deployed', 'ask']) F[id] = document.getElementById(`est-${id}`);
let exact = {};

function fillFromPreset(p) {
  const ex = p.example ?? {};
  exact = { collateralUsd: ex.collateralUsd, ltv: ex.ltv };
  F.collateral.value = String(ex.collateralUsd ?? '');
  F.ltv.value = String(ex.ltv ?? '');
  F.class.value = ex.windowClass ?? 'no_delay';
  F.m.value = String(ex.M ?? RE.WINDOW_CLASSES[F.class.value].defaultM);
  F.deployed.value = ex.deployedUsd !== undefined ? String(ex.deployedUsd) : '';
  F.leg.value = 'master';
  F.venue.value = 'preset';
  F.kfirst.value = String(p.input?.keeper?.kFirstS ?? 12);
  F.tm.value = 'TM-unbound';
  const note = document.getElementById('est-preset-note');
  note.replaceChildren(
    // the full scenario name: a closed select may cut a long option at phone width
    h('div', { class: 'preset-name' }, p.label),
    h('div', {}, p.hypothetical ? h('span', { class: 'hyp' }, 'HYPOTHETICAL') : '', p.hypothetical ? ' ' : '', p.summary ?? ''),
    ex.note ? h('div', { class: 'muted' }, `Example position (not a real wallet): ${ex.note}`) : '',
    h('div', { class: 'muted' }, `Anchor: ${p.anchor?.iso ?? 'n/a'} (${p.anchor?.what ?? ''}).`),
  );
}

function readInput(p) {
  const num = (el, name) => {
    const v = Number(el.value);
    if (el.value.trim() === '' || !Number.isFinite(v)) throw new Error(`${name} must be a number.`);
    return v;
  };
  const C = num(F.collateral, 'Collateral');
  const L = num(F.ltv, 'Starting LTV');
  const input = {
    collateralUsd: String(exact.collateralUsd) === F.collateral.value ? exact.collateralUsd : C,
    ltv: String(exact.ltv) === F.ltv.value ? exact.ltv : L,
    windowClass: F.class.value,
    M: num(F.m, 'M'),
    returnLeg: F.leg.value,
    transmuter: F.tm.value,
    keeper: { kFirstS: num(F.kfirst, 'First keeper call delay') },
    askSizing: F.ask ? F.ask.value : 'full_debt',
  };
  if (F.deployed.value.trim() !== '') input.deployedUsd = num(F.deployed, 'Deployed principal');
  if (F.venue.value === 'frozen') input.venue = { liquidUsd: 0, series: undefined, atBreachUsd: undefined, atExpiryUsd: undefined, probeExcessUsd: 0 };
  else if (F.venue.value === 'unlimited') input.venue = { liquidUsd: Infinity, series: undefined, atBreachUsd: undefined, atExpiryUsd: undefined, probeExcessUsd: 0 };
  return RE.withPreset(p, input);
}

function stat(label, value, sub) { return h('div', { class: 'stat' }, h('dt', {}, label), h('dd', {}, value, sub ? h('small', {}, sub) : '')); }

function costBars(out) {
  const m = out.membrane.summary;
  const costM = m.fees.totalUsd + (m.saleDiscountCostUsd ?? 0);
  const rows = [{ who: `Membrane (${out.codeBase})`, bad: m.badDebtUsd, segs: [
    { v: m.recalledUsd, color: 'var(--c-recall)', l: 'E: debt written off by recall' },
    { v: m.exposedUsd, color: 'var(--c-sale)', l: 'X: debt repaid by selling collateral' },
    { v: costM, color: 'var(--c-cost)', l: `cost: fees from collateral ${usd(m.fees.fromCollateralUsd)}, Transmuter fee ${usd(m.fees.transmuterUsd)}, sale discount ${usd(m.saleDiscountCostUsd ?? 0)}` },
  ] }];
  for (const [k, name] of [['morpho', 'Morpho Blue'], ['aave', 'Aave v3']]) {
    const inc = out.incumbent[k];
    if (!inc) continue;
    const lineName = k === 'morpho' ? `${name} (LLTV ${out.input.incumbent.morpho.lltv})` : `${name} (LT ${out.input.incumbent.aave.lt})`;
    // Same basis as Membrane: the cost paid out of collateral (seized − repaid), gross of bad debt; bad debt is its own leg.
    rows.push({ who: `${lineName}, rule liquidator`, segs: [
      { v: inc.totals.repaidUsd, color: 'var(--c-sale)', l: 'debt repaid by seizing collateral' },
      { v: inc.totals.bonusCostOracleUsd, color: 'var(--c-cost)', l: k === 'morpho' ? 'cost: liquidation incentive (seized − repaid)' : 'cost: liquidation bonus (seized − repaid)' },
    ], bad: inc.totals.badDebtUsd });
  }
  const max = Math.max(1, ...rows.map((r) => r.segs.reduce((a, q) => a + q.v, 0)));
  const box = h('div', { class: 'bars' });
  for (const r of rows) {
    const track = h('div', { class: 'track' });
    const total = r.segs.reduce((a, q) => a + q.v, 0);
    for (const q of r.segs) if (q.v > 0) {
      const seg = h('div', { class: 'seg', style: `width:${(q.v / max) * 100}%;min-width:3px;background:${q.color}` });
      seg.addEventListener('pointermove', (ev) => showTip(ev.clientX, ev.clientY, r.who, [{ v: usd(q.v), l: q.l, color: q.color }]));
      seg.addEventListener('pointerleave', hideTip);
      track.append(seg);
    }
    if (!(total > 0)) track.append(h('span', { class: 'empty' }, 'no liquidation, no cost'));
    const badText = r.bad > 0 ? `; bad debt ${usd(r.bad)} (debt the collateral did not cover)` : '';
    box.append(h('div', { class: 'bar-row', tabindex: '0', 'aria-label': `${r.who}: ${r.segs.map((q) => `${q.l} ${usd(q.v)}`).join('; ')}${badText}` }, h('div', { class: 'bl' }, r.who, r.bad > 0 ? h('small', { class: 'muted' }, ` · bad debt ${usd(r.bad)}`) : ''), track, h('div', { class: 'bv' }, usd(total))));
  }
  const lg = h('ul', { class: 'legend' });
  legend(lg, [{ color: 'var(--c-recall)', label: 'E, recalled' }, { color: 'var(--c-sale)', label: 'X, collateral sold or seized' }, { color: 'var(--c-cost)', label: 'Cost paid out of collateral (fees and sale discount; incentive or bonus = seized − repaid), gross of bad debt' }]);
  return h('div', { class: 'bars' }, lg, box);
}

function incTable(out) {
  const rows = [];
  for (const [k, name] of [['morpho', 'Morpho Blue'], ['aave', 'Aave v3']]) {
    const inc = out.incumbent[k];
    if (!inc) continue;
    rows.push(h('tr', {}, h('td', {}, name), h('td', {}, inc.liquidated ? 'yes' : 'no'), h('td', {}, inc.firstT === null ? 'n/a' : RE.fmtT(inc.firstT, out.input.clock.anchorTs)),
      h('td', { class: 'n' }, usd(inc.totals.repaidUsd)), h('td', { class: 'n' }, usd(inc.totals.seizedValueOracleUsd)), h('td', { class: 'n' }, usd(inc.totals.bonusCostOracleUsd)), h('td', { class: 'n' }, usd(inc.totals.badDebtUsd))));
  }
  if (!rows.length) return h('p', { class: 'small muted' }, 'This preset runs no incumbent.');
  return h('div', { class: 'scroll' }, h('table', {}, h('caption', {}, 'Incumbent rule liquidators on the same position and price path (they see the same collateral and debt). Incentive or bonus = seized − repaid at the oracle price, gross of bad debt; bad debt is the debt the seized collateral did not cover.'),
    h('thead', {}, h('tr', {}, ...['Protocol', 'Liquidated', 'First liquidation', 'Repaid', 'Seized', 'Incentive or bonus', 'Bad debt'].map((t, i) => h('th', { class: i >= 3 ? 'n' : '' }, t)))), h('tbody', {}, ...rows)));
}

function cfTable(out) {
  const names = { noRecall: 'No recall (P = 0)', zeroVenue: 'External venue pays $0', otherLeg: out.input.returnLeg === 'master' ? 'Carry return leg instead' : 'Master return leg instead', feeFree: 'Fee legs at 0 (after a lock)', fullDebtAsk: 'Master\'s full-debt ask instead (today)' };
  const ent = Object.entries(out.counterfactuals ?? {});
  if (!ent.length) return h('p', { class: 'small muted' }, 'No counterfactuals: the position never called, or it had no recall to remove.');
  return h('div', { class: 'scroll' }, h('table', {}, h('caption', {}, 'The same run with one input changed.'),
    h('thead', {}, h('tr', {}, ...['Scenario', 'Outcome', 'E recalled', 'X sold', 'Fees', 'Landing LTV'].map((t, i) => h('th', { class: i >= 2 ? 'n' : '' }, t)))),
    h('tbody', {}, ...ent.map(([k, v]) => h('tr', {}, h('td', {}, names[k] ?? k), h('td', {}, OUTCOME[v.outcome]?.label ?? v.outcome), h('td', { class: 'n' }, usd(v.recalledUsd)), h('td', { class: 'n' }, usd(v.exposedUsd)),
      h('td', { class: 'n' }, usd(v.fees.totalUsd + (v.saleDiscountCostUsd ?? 0))), h('td', { class: 'n' }, ltv(v.landingLtv)))))));
}

function conclusionList(out) {
  return h('div', { class: 'claims' }, ...out.conclusions.map((c) => h('article', { class: 'claim' }, h('div', { class: 'claim-id' }, c.id.replace(/_/g, ' ')),
    h('div', { class: 'claim-body' }, h('p', {}, c.claim),
      h('details', { class: 'more' }, h('summary', {}, 'How it works, evidence, what would refute it, scope'),
        h('dl', { class: 'parts' }, h('dt', {}, 'How and why'), h('dd', {}, c.how), h('dt', {}, 'Evidence'), h('dd', {}, c.evidence), h('dt', {}, 'What would refute it'), h('dd', {}, c.refute), h('dt', {}, 'Scope: what it does not show'), h('dd', {}, c.scope)))))));
}

function runEstimate() {
  const out = document.getElementById('est-out');
  const p = PRESETS.find((q) => q.id === F.preset.value);
  let res;
  try { res = RE.estimate(readInput(p)); }
  catch (e) {
    out.replaceChildren(h('div', { class: 'err', role: 'alert' }, `The estimator refused this input: ${String(e.message ?? e).replace(/^estimator: /, '').replace(/\.$/, '')}. Change the field and it runs again.`));
    return;
  }
  // One short line for screen readers; the full output below is not a live region (it would be re-read on every keystroke).
  const live = document.getElementById('est-live');
  if (live) {
    const sm = res.membrane.summary;
    live.textContent = `${OUTCOME[sm.outcome]?.label ?? sm.outcome}. E recalled ${usd(sm.recalledUsd)}, X sold ${usd(sm.exposedUsd)}, fees from collateral ${usd(sm.fees.fromCollateralUsd)}; recall ask ${res.input.askSizing}; code base ${res.codeBase}.`;
  }
  const m = res.membrane.summary;
  const anchor = res.input.clock.anchorTs;
  const askTag = res.input.askSizing === 'full_debt' ? '' : h('span', { class: 'hyp' }, res.input.askSizing === 'to_B' ? 'TO-B ASK · OWNER DIRECTION, NOT BUILT' : 'TO-CURE ASK · COUNTERFACTUAL, NOT BUILT');
  const head = h('div', { class: 'est-head' }, pill(m.outcome), h('span', { class: 'base' }, `Code base: ${res.codeBase}`), askTag, p.hypothetical ? h('span', { class: 'hyp' }, 'HYPOTHETICAL PRESET') : '');
  const stats = h('dl', { class: 'stats' },
    stat('Start', `L0 ${ltv(res.input.ltv0)}`, `C ${usd(res.input.collateralUsd)}, D ${usd(res.input.debtUsd)}; M ${ltv(res.input.M)}, B ${ltv(res.input.B)}`),
    (() => {
      // breachT is the first episode's breach (null with no call); firstBreachT is the first tick with L > M on the path
      const bt = m.breachT ?? m.firstBreachT ?? null;
      if (bt === null) return stat('Breach', 'none', 'L stayed at or below M');
      const when = anchor ? new Date((anchor + bt) * 1000).toISOString().replace('.000Z', 'Z') : '';
      return stat('Breach', RE.fmtT(bt).replace('t = ', '+'), m.outcome === 'no_call' ? `L > M, but no keeper call followed (see the breach conclusion)${when ? `; ${when}` : ''}` : when);
    })(),
    stat('Keeper calls', int(m.nCalls), `${int(m.nEpisodes)} episode${m.nEpisodes === 1 ? '' : 's'}`),
    stat('E, recalled', usd(m.recalledUsd), m.rolledBackUsd > 0 ? `${usd(m.rolledBackUsd)} rolled back` : 'written off from the vault'),
    stat('X, collateral sold', usd(m.exposedUsd), m.saleT === null ? 'no sale' : `sale at ${RE.fmtT(m.saleT).replace('t = ', '+')}`),
    stat('RC = E/(E + X)', m.rc === null ? 'n/a' : m.rc.toFixed(4), m.rc === null ? 'no recall or sale committed' : ''),
    stat('Fees from collateral', usd(m.fees.fromCollateralUsd), `keeper ${usd(m.fees.keeperRampUsd)}, stipend ${usd(m.fees.stipendUsd)}, protocol ${usd(m.fees.protocolUsd)}`),
    stat('Transmuter fee', usd(m.fees.transmuterUsd), res.input.returnLeg === 'carry' ? 'carry: 0 on the recall conversion' : 'master: 1–5% on the recall conversion'),
    // the sub-label reads what the curing call delivered (RecallEstimator.landingLabel), not the ask alone
    stat('Landing LTV', ltv(m.landingLtv), RE.landingLabel(res)),
    stat('Bad debt', usd(m.badDebtUsd), m.cdtStrandedUsd > 0 ? `DV CDT stranded ${usd(m.cdtStrandedUsd)}` : ''),
  );
  const why = h('ol', { class: 'whysteps' }, ...res.why.map((w) => h('li', {}, w)));
  const defaults = h('details', { class: 'more' }, h('summary', {}, `Defaults this run used (${res.defaultsUsed.length})`),
    h('ul', { class: 'filters' }, ...res.defaultsUsed.map((d) => h('li', {}, `${d.key} = ${typeof d.value === 'object' ? JSON.stringify(d.value) : d.value}: ${d.source}`))));
  const rules = h('details', { class: 'more' }, h('summary', {}, 'Rules for quoting any number from this run (spec §14)'), h('ul', { class: 'plain small' }, ...res.claimConstraints.map((c) => h('li', {}, c))));
  out.replaceChildren(head, stats,
    h('div', { class: 'sub-block' }, h('h4', {}, 'E, X and the borrower\'s cost, beside the incumbent'), costBars(res)),
    incTable(res),
    h('div', {}, h('h4', {}, 'Why, step by step'), why),
    h('div', {}, h('h4', {}, 'Conclusions for this run'), h('p', { class: 'small muted' }, 'Each states the claim; open it for the mechanism with its contract lines, the call that shows it, what would refute it and what it does not show.'), conclusionList(res)),
    h('div', {}, h('h4', {}, 'Counterfactuals'), cfTable(res)),
    defaults, rules);
}

function initEstimator() {
  if (!F.preset) return;
  const byEvent = new Map();
  for (const p of PRESETS) { if (!byEvent.has(p.event)) byEvent.set(p.event, []); byEvent.get(p.event).push(p); }
  F.preset.replaceChildren(...[...byEvent].map(([ev, ps]) => h('optgroup', { label: ev }, ...ps.map((p) => h('option', { value: p.id }, `${p.hypothetical && !/HYPOTHETICAL/.test(p.label) ? 'HYPOTHETICAL · ' : ''}${p.label}`)))));
  F.preset.value = DATA.estimatorDefault;
  fillFromPreset(PRESETS.find((p) => p.id === F.preset.value));
  let timer = 0;
  const rerun = () => { clearTimeout(timer); timer = setTimeout(runEstimate, 120); };
  F.preset.addEventListener('change', () => { fillFromPreset(PRESETS.find((p) => p.id === F.preset.value)); runEstimate(); });
  for (const id of ['collateral', 'ltv', 'class', 'm', 'leg', 'venue', 'kfirst', 'tm', 'deployed', 'ask']) if (F[id]) F[id].addEventListener(F[id].tagName === 'SELECT' ? 'change' : 'input', rerun);
  // the page's Recall ask switch sets the estimator's ask too (the estimator alone also offers to_cure)
  if (F.ask) { F.ask.value = ASK; onAsk((a) => { F.ask.value = a; runEstimate(); }); }
  F.class.addEventListener('change', () => { F.m.value = String(RE.WINDOW_CLASSES[F.class.value].defaultM); });
  document.getElementById('est-reset').addEventListener('click', () => { fillFromPreset(PRESETS.find((p) => p.id === F.preset.value)); runEstimate(); });
  document.getElementById('est-form').addEventListener('submit', (ev) => { ev.preventDefault(); runEstimate(); });
  runEstimate();
}

// ---------------------------------------------------------------------------------------------------------------
// page controls
// ---------------------------------------------------------------------------------------------------------------

function initAsk() {
  for (const el of document.querySelectorAll('input[name="recall-ask"]')) el.addEventListener('change', () => { if (el.checked) setAsk(el.value, true); });
  // apply the remembered (or default) ask to every [data-ask] element and chart
  setAsk(ASK, false);
}

function initToggles() {
  for (const b of document.querySelectorAll('[data-toggle-details]')) {
    b.addEventListener('click', () => {
      const scope = document.querySelector(b.getAttribute('data-toggle-details'));
      const all = [...scope.querySelectorAll('details.more')];
      const open = !all.every((d) => d.open);
      for (const d of all) d.open = open;
      b.textContent = open ? 'Close all details' : 'Open all details';
    });
  }
}

for (const f of [drawOutcomes, drawRc, drawSold, drawDsalr, drawRecallAsk, drawE4, drawE3, drawE3Block, initEstimator, initToggles, initAsk]) {
  try { f(); } catch (e) { console.error(`recall-coverage: ${f.name} failed`, e); }
}
